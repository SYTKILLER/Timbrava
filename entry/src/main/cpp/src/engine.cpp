#include "engine.h"

#define LOG_TAG "[TimbravaNative][Engine]"
#include <hilog/log.h>

#include <algorithm>
#include <cmath>
#include <chrono>
#include <cstring>
#include "flac_decoder.h"
#include "wav_decoder.h"
#include "dsd_decoder.h"
#include "viz.h"

namespace timbrava {

Engine &Engine::instance()
{
    static Engine inst;
    return inst;
}

void Engine::pushEvent(const std::string &json)
{
    std::lock_guard<std::mutex> lk(evM_);
    if (events_.size() > 64) {
        events_.pop_front(); // 防积压
    }
    events_.push_back(json);
}

void Engine::pushRtEvent(RtEvent ev) noexcept
{
    const size_t t = rtEventTail_.load(std::memory_order_relaxed);
    const size_t h = rtEventHead_.load(std::memory_order_acquire);
    if (t - h >= kRtEventCap) {
        return; // 防积压:实时路径绝不阻塞
    }
    rtEventRing_[t & (kRtEventCap - 1)] = ev;
    rtEventTail_.store(t + 1, std::memory_order_release);
}

void Engine::pollEvents(std::vector<std::string> &out)
{
    // 先无锁排空实时回调事件环(并将日志输出转移到非 RT 线程)
    size_t h = rtEventHead_.load(std::memory_order_relaxed);
    const size_t t = rtEventTail_.load(std::memory_order_acquire);
    while (h != t) {
        const RtEvent ev = rtEventRing_[h & (kRtEventCap - 1)];
        ++h;
        switch (ev) {
            case RtEvent::GAPLESS_NEXT:
                out.push_back("{\"ev\":\"gaplessNext\"}");
                OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "gapless reached, notified");
                break;
            case RtEvent::UNDERRUN:
                out.push_back("{\"ev\":\"underrun\"}");
                break;
            case RtEvent::XF_FADE_START:
                out.push_back("{\"ev\":\"gaplessNext\"}");
                OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "crossfade fade start");
                break;
            case RtEvent::XF_PROMOTED:
                OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "crossfade promoted (zero-copy handoff)");
                break;
            default:
                break;
        }
    }
    rtEventHead_.store(h, std::memory_order_release);

    std::lock_guard<std::mutex> lk(evM_);
    while (!events_.empty()) {
        out.push_back(events_.front());
        events_.pop_front();
    }
}

// gapless 预排:探测下一曲并与当前曲做格式一致性校验(不一致返回 false,ArkTS 走普通切曲)。
// 探测的 openFile 内部 dup fd,调用方可在返回后立即关 fd(与 openTrack 契约一致)。
// 探测(重活)在锁外做,最终锁内复核当前曲仍在播放且格式一致。
bool Engine::openNextTrack(int fd)
{
    if (fd < 0) {
        return false;
    }
    // 探测链与 openTrack 一致(DSD→FLAC→WAV)
    auto probe = [](int fdIn) -> std::unique_ptr<IDecoder> {
        auto dsd = std::make_unique<DsdDecoder>();
        if (dsd->openFile(fdIn, TrackInfo{})) {
            return dsd;
        }
        auto flac = std::make_unique<FlacDecoder>();
        if (flac->openFile(fdIn, TrackInfo{})) {
            return flac;
        }
        auto wav = std::make_unique<WavDecoder>();
        if (wav->openFile(fdIn, TrackInfo{})) {
            return wav;
        }
        return nullptr;
    };
    std::unique_ptr<IDecoder> dec = probe(fd);
    if (dec == nullptr) {
        return false;
    }
    std::lock_guard<std::mutex> lk(stateM_);
    if (mode_.load() == EngineMode::IDLE || decoder_ == nullptr) {
        return false;
    }
    const TrackInfo ni = dec->info();
    // 格式一致才可共用当前 renderer(采样率/通道/位深/DSD 率;codec 允许不同——同为 PCM 流)
    if (ni.sampleRate != info_.sampleRate || ni.channels != info_.channels ||
        ni.bitsPerSample != info_.bitsPerSample || ni.dsdRate != info_.dsdRate) {
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG,
                     "gapless prefetch rejected: %{public}d/%{public}d/%{public}d/%{public}lld vs "
                     "%{public}d/%{public}d/%{public}d/%{public}lld",
                     ni.sampleRate, ni.channels, ni.bitsPerSample, static_cast<long long>(ni.dsdRate),
                     info_.sampleRate, info_.channels, info_.bitsPerSample, static_cast<long long>(info_.dsdRate));
        return false;
    }
    nextDecoder_ = std::move(dec);
    nextInfo_ = nextDecoder_->info();
    hasNext_ = true;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "gapless prefetch ok frames=%{public}lld",
                 static_cast<long long>(nextInfo_.totalFrames));
    return true;
}

void Engine::clearNextTrack()
{
    std::lock_guard<std::mutex> lk(stateM_);
    nextDecoder_.reset();
    hasNext_ = false;
}

// ---------------- crossfade(0.23.0) ----------------

void Engine::setCrossfade(bool on, int ms)
{
    xfEnabled_ = on && ms > 0;
    xfMs_ = xfEnabled_ ? std::min(12000, std::max(500, ms)) : 0;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "crossfade %{public}d ms", xfMs_.load());
}

// 发起过渡:xf 线程解码新曲 → ring2_;渲染消费 xfStartIn_ 帧旧流后进入混音窗口。
// 必须持 stateM_ 调用(decoder 转移 + 账本清空均在其保护下)。
namespace {

// 将交错 F32 量化打包为目标整型 PCM(供倍速重采样与整型直通播放中启用 DSP 共用)
void packF32ToInt(const float *src, size_t frames, int channels, OutputFormat dstFmt, uint8_t *dst)
{
    const size_t total = frames * static_cast<size_t>(channels);
    if (dstFmt == OutputFormat::S16LE) {
        for (size_t i = 0; i < total; ++i) {
            int s = static_cast<int>(src[i] * 32768.0f);
            s = std::max(-32768, std::min(32767, s));
            const uint16_t u = static_cast<uint16_t>(s);
            dst[i * 2] = static_cast<uint8_t>(u & 0xFF);
            dst[i * 2 + 1] = static_cast<uint8_t>((u >> 8) & 0xFF);
        }
    } else if (dstFmt == OutputFormat::U8) {
        for (size_t i = 0; i < total; ++i) {
            int s = static_cast<int>(src[i] * 128.0f) + 128;
            s = std::max(0, std::min(255, s));
            dst[i] = static_cast<uint8_t>(s);
        }
    } else {
        for (size_t i = 0; i < total; ++i) {
            double d = static_cast<double>(src[i]) * 2147483648.0;
            if (d > 2147483647.0) d = 2147483647.0;
            if (d < -2147483648.0) d = -2147483648.0;
            const int64_t clamped = std::llround(d);
            const int32_t s32 = static_cast<int32_t>(
                std::max<int64_t>(-2147483648LL, std::min<int64_t>(2147483647LL, clamped)));
            const uint32_t u = static_cast<uint32_t>(s32);
            dst[i * 4] = static_cast<uint8_t>(u & 0xFF);
            dst[i * 4 + 1] = static_cast<uint8_t>((u >> 8) & 0xFF);
            dst[i * 4 + 2] = static_cast<uint8_t>((u >> 16) & 0xFF);
            dst[i * 4 + 3] = static_cast<uint8_t>((u >> 24) & 0xFF);
        }
    }
}

} // namespace

void Engine::notifyWake()
{
    {
        std::lock_guard<std::mutex> lk(wakeM_);
    }
    wakeCv_.notify_all();
}

void Engine::syncInfoAtomicsLocked()
{
    curSampleRate_.store(info_.sampleRate, std::memory_order_release);
    curTotalFrames_.store(info_.totalFrames, std::memory_order_release);
    curChannels_.store(info_.channels, std::memory_order_release);
}

void Engine::requestResamplerReset(int64_t startFrame)
{
    resResetFrame_.store(startFrame, std::memory_order_relaxed);
    resDrained_.store(false, std::memory_order_relaxed);
    resResetGen_.fetch_add(1, std::memory_order_release);
}

void Engine::waitRenderCbIdle() const
{
    for (int i = 0; i < 500 && inRenderCb_.load(std::memory_order_seq_cst); ++i) {
        std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
}

void Engine::clearGaplessBounds()
{
    gaplessGen_.fetch_add(1, std::memory_order_release);
}

void Engine::pushGaplessBound(int64_t frames)
{
    const size_t t = gaplessTail_.load(std::memory_order_relaxed);
    const size_t h = gaplessHead_.load(std::memory_order_acquire);
    if (t - h >= kGaplessCap) {
        return;
    }
    gaplessRing_[t & (kGaplessCap - 1)] = GaplessBound{frames, gaplessGen_.load(std::memory_order_relaxed)};
    gaplessTail_.store(t + 1, std::memory_order_release);
}

void Engine::cleanupDrainedSession()
{
    if (xfDrainingRing2_.load(std::memory_order_acquire)) {
        return;
    }
    std::shared_ptr<CrossfadeSession> stale;
    {
        std::lock_guard<std::mutex> lk(xfM_);
        if (xfDrainingSession_ == nullptr) {
            return;
        }
        if (xfSession_ == nullptr) {
            xfSessionPtr_.store(nullptr, std::memory_order_seq_cst);
        }
        stale = std::move(xfDrainingSession_);
    }
    if (stale != nullptr) {
        waitRenderCbIdle();
        stale.reset();
    }
}

void Engine::engageCrossfadeLocked(std::unique_ptr<IDecoder> inc, int64_t fadeFrames)
{
    if (xfThread_.joinable()) {
        xfThread_.join(); // 上一轮 xf 线程必已退出(promote/abort 后),先收句柄防 terminate
    }
    auto sess = std::make_shared<CrossfadeSession>();
    sess->fadeFrames = fadeFrames;
    sess->totalFrames = inc->info().totalFrames;
    xfConsumed_ = 0;
    // 注意:xfStartIn_ 由调用方在 engage 前算好(旧流余量-fade 窗口),此处不得重置
    // (0.23.0 实测:重置导致倒计=0、fade 起点提前到播放起点)
    xfPromoted_.store(false, std::memory_order_release);
    xfDrainingRing2_.store(false, std::memory_order_release);
    xfRingReady_.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(xfM_);
        xfSession_ = sess;
        xfDrainingSession_.reset();
        xfSessionPtr_.store(sess.get(), std::memory_order_seq_cst);
    }
    // 时间轴即刻切新曲(Spotify 语义:fade 开始=切曲;positionMs 由渲染线程在新曲流上累计)
    info_ = inc->info();
    syncInfoAtomicsLocked();
    framesConsumed_ = 0;
    curWrittenFrames_ = 0;
    clearGaplessBounds(); // 旧账本作废:本次交接不再发 gaplessNext
    xfPending_.store(true, std::memory_order_release);
    xfActive_.store(false, std::memory_order_release);
    xfEngaged_.store(true, std::memory_order_release);
    hasNext_ = false;

    // 线程仅捕获 shared_ptr<CrossfadeSession>(绝不捕获 this),彻底消除超时 detach 后的 UAF
    std::thread th([sess](std::unique_ptr<IDecoder> dec) {
        const TrackInfo inf = dec->info();
        const OutputFormat f = dec->outFormat();
        const int ch = inf.channels > 0 ? inf.channels : 2;
        const int bps = f == OutputFormat::U8 ? 1 : f == OutputFormat::S16LE ? 2 : 4;
        const int64_t fadeF = sess->fadeFrames;
        const int64_t margin = inf.sampleRate; // 提前 1s 备量,保证 promote 时新流不断供
        std::vector<uint8_t> buf(64 * 1024);
        int64_t written = 0;
        bool eofHit = false;
        while (!sess->cancelled.load(std::memory_order_acquire) &&
               !sess->promoted.load(std::memory_order_acquire)) {
            if (written >= fadeF + margin) {
                std::unique_lock<std::mutex> lk(sess->m);
                sess->cv.wait_for(lk, std::chrono::milliseconds(20), [&sess]() {
                    return sess->cancelled.load(std::memory_order_acquire) ||
                           sess->promoted.load(std::memory_order_acquire);
                });
                continue;
            }
            const int64_t maxFrames = static_cast<int64_t>(buf.size()) / (bps * ch);
            const int64_t got = dec->readFrames(buf.data(), maxFrames, buf.size());
            if (got <= 0) {
                eofHit = true;
                break;
            }
            const size_t bytes = static_cast<size_t>(got) * ch * bps;
            const size_t w = sess->ring2.write(buf.data(), bytes);
            written += static_cast<int64_t>(w / static_cast<size_t>(bps * ch));
            sess->written.store(written, std::memory_order_release);
            if (w < bytes) {
                break; // abort(promotion/stop/seek)或不可写:终止供数
            }
        }
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "xf feed done eof=%{public}d written=%{public}lld",
                     eofHit ? 1 : 0, static_cast<long long>(written));
        {
            std::lock_guard<std::mutex> lk(sess->m);
            sess->decoder = std::move(dec); // 归还解码器(主链 adopt 或随 session 自动销毁)
            sess->threadLive.store(false, std::memory_order_release);
        }
        sess->cv.notify_all();
    }, std::move(inc));
    xfThread_.swap(th);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "crossfade engaged fade_frames=%{public}lld total=%{public}lld",
                 static_cast<long long>(fadeFrames), static_cast<long long>(sess->totalFrames));
}

// 中止过渡(持 stateM_ 调用)。adopt=true 且 xf 线程已退出时,把新曲解码器收编为主解码器,
// 并把 session->ring2 已解码头部搬运进 ring_ 续流(seek/倍速变更场景:时间轴已属新曲)。
bool Engine::abortFadeLocked(bool adopt)
{
    const bool wasActive = xfPending_.load() || xfActive_.load() || xfEngaged_.load() ||
                           xfDrainingRing2_.load() || xfPromoted_.load();
    xfPending_.store(false, std::memory_order_seq_cst);
    xfActive_.store(false, std::memory_order_seq_cst);
    xfPromoted_.store(false, std::memory_order_seq_cst);
    xfDrainingRing2_.store(false, std::memory_order_seq_cst);
    xfRingReady_.store(false, std::memory_order_seq_cst);
    xfSessionPtr_.store(nullptr, std::memory_order_seq_cst);
    waitRenderCbIdle(); // 确保渲染回调不再访问 sess 或 ring2

    std::shared_ptr<CrossfadeSession> sess;
    std::shared_ptr<CrossfadeSession> drainingSess;
    {
        std::lock_guard<std::mutex> lk(xfM_);
        sess = std::move(xfSession_);
        drainingSess = std::move(xfDrainingSession_);
    }
    bool adoptedOut = false;
    if (sess != nullptr) {
        sess->cancelled.store(true, std::memory_order_release);
        sess->ring2.abort();
        {
            std::unique_lock<std::mutex> lk(sess->m);
            sess->cv.notify_all();
            sess->cv.wait_for(lk, std::chrono::milliseconds(3000), [&sess]() {
                return !sess->threadLive.load(std::memory_order_acquire);
            });
            if (sess->threadLive.load(std::memory_order_acquire)) {
                // 超时仅 detach 独立会话线程:其只持有自有 sess 强引用,不访问 Engine::this
                OH_LOG_Print(LOG_APP, LOG_ERROR, 0, LOG_TAG, "xf thread stuck, detach isolated session");
                if (xfThread_.joinable()) {
                    xfThread_.detach();
                }
            } else {
                if (adopt && sess->decoder != nullptr) {
                    decoder_ = std::move(sess->decoder);
                    adoptedOut = true;
                }
                sess->decoder.reset();
            }
        }
        if (xfThread_.joinable()) {
            xfThread_.join();
        }
        if (adoptedOut) {
            // 非实时路径(setSpeed/applySeek):在 seeking_ 或静默态下搬运残余音频
            const bool prevSeeking = seeking_.exchange(true, std::memory_order_seq_cst);
            waitRenderCbIdle();
            ring_.flushAll();
            std::vector<uint8_t> bounce(256 * 1024);
            for (;;) {
                const size_t n = sess->ring2.read(bounce.data(), bounce.size());
                if (n == 0) {
                    break;
                }
                ring_.write(bounce.data(), n);
            }
            seeking_.store(prevSeeking, std::memory_order_release);
        }
    } else if (xfThread_.joinable()) {
        xfThread_.join();
    }
    drainingSess.reset();
    xfEngaged_.store(false, std::memory_order_release);
    notifyWake();
    if (wasActive) {
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "crossfade aborted adopt=%{public}d", adoptedOut ? 1 : 0);
    }
    return adoptedOut;
}

// 渲染回调混音读(无锁、零堆分配、零日志):
// 旧 ring_(gOut 线性淡出)+ 新 session->ring2(gIn 线性淡入)F32 加权合成。
// 窗口结束时仅置位原子标志切换至 xfDrainingRing2_(零 4MB 搬运),由 decodeLoop 异步接力。
size_t Engine::xfMixRead(uint8_t *out, size_t frames, int channels, OutputFormat srcFmt)
{
    CrossfadeSession *sess = xfSessionPtr_.load(std::memory_order_seq_cst);
    if (sess == nullptr || frames == 0) {
        if (frames > 0) {
            std::memset(out, 0, frames * static_cast<size_t>(channels) * 4);
        }
        xfActive_.store(false, std::memory_order_release);
        return frames;
    }
    const int srcBps = srcFmt == OutputFormat::U8 ? 1 : srcFmt == OutputFormat::S16LE ? 2 : 4;
    const size_t frameBytes = static_cast<size_t>(channels * srcBps);
    const size_t capA = xfTmpA_.size() / frameBytes;
    const size_t capB = xfTmpB_.size() / frameBytes;
    const size_t capF = xfTmpF_.size() / static_cast<size_t>(channels);
    const size_t maxChunk = std::min({capA, capB, capF});
    if (maxChunk == 0) {
        std::memset(out, 0, frames * static_cast<size_t>(channels) * 4);
        return frames;
    }

    size_t doneFrames = 0;
    float *dstBase = reinterpret_cast<float *>(out);
    while (doneFrames < frames) {
        const size_t chunk = std::min(frames - doneFrames, maxChunk);
        const size_t need = chunk * frameBytes;
        const size_t nOld = ring_.read(xfTmpA_.data(), need);
        const size_t nNew = sess->ring2.read(xfTmpB_.data(), need);
        const size_t oldFrames = nOld / frameBytes;
        const size_t newFrames = nNew / frameBytes;
        const double t = sess->fadeFrames > 0
                             ? std::min(1.0, static_cast<double>(xfConsumed_) / static_cast<double>(sess->fadeFrames))
                             : 1.0;
        const float gOut = static_cast<float>(1.0 - t);
        const float gIn = oldFrames < chunk ? 1.0f : static_cast<float>(t);
        float *dst = dstBase + doneFrames * static_cast<size_t>(channels);
        std::memset(dst, 0, chunk * static_cast<size_t>(channels) * 4);
        if (oldFrames > 0) {
            timbrava::convertToInterleavedF32(xfTmpA_.data(), oldFrames * frameBytes, srcFmt, dst);
            for (size_t i = 0; i < oldFrames * static_cast<size_t>(channels); i++) {
                dst[i] *= gOut;
            }
        }
        if (newFrames > 0) {
            timbrava::convertToInterleavedF32(xfTmpB_.data(), newFrames * frameBytes, srcFmt, xfTmpF_.data());
            for (size_t i = 0; i < newFrames * static_cast<size_t>(channels); i++) {
                xfTmpF_[i] *= gIn;
            }
            for (size_t i = 0; i < newFrames * static_cast<size_t>(channels); i++) {
                dst[i] += xfTmpF_[i];
            }
        }
        xfConsumed_ += static_cast<int64_t>(chunk);
        doneFrames += chunk;
    }

    // 窗口走完(或新曲短于窗口且已耗尽)→ 零拷贝 promote:
    // RT 回调继续直读 sess->ring2(xfDrainingRing2_=true),由 decodeLoop 异步接管 decoder_ 并预填 ring_。
    if (xfConsumed_ >= sess->fadeFrames || (xfConsumed_ >= sess->totalFrames && sess->totalFrames > 0)) {
        sess->promoted.store(true, std::memory_order_release);
        xfDrainingRing2_.store(true, std::memory_order_release);
        xfPromoted_.store(true, std::memory_order_release);
        xfActive_.store(false, std::memory_order_release);
        pushRtEvent(RtEvent::XF_PROMOTED);
    }
    return frames;
}

// 渲染回调消费 frames 帧后调用(无锁 SPSC):扣减交接账本头,扣穿即经无锁事件环通知上层。
void Engine::consumeGaplessFrames(int64_t frames)
{
    if (frames <= 0) {
        return;
    }
    const uint64_t curGen = gaplessGen_.load(std::memory_order_acquire);
    size_t h = gaplessHead_.load(std::memory_order_relaxed);
    const size_t t = gaplessTail_.load(std::memory_order_acquire);
    while (h != t && gaplessRing_[h & (kGaplessCap - 1)].gen != curGen) {
        ++h;
    }
    if (h != t) {
        GaplessBound &head = gaplessRing_[h & (kGaplessCap - 1)];
        head.frames -= frames;
        if (head.frames <= 0) {
            const int64_t spill = -head.frames;
            ++h;
            framesConsumed_.store(spill, std::memory_order_release);
            pushRtEvent(RtEvent::GAPLESS_NEXT);
        }
    }
    gaplessHead_.store(h, std::memory_order_release);
}

void Engine::ensureThread()
{
    std::lock_guard<std::mutex> lk(wakeM_);
    if (threadStarted_) {
        return;
    }
    quit_ = false;
    threadStarted_ = true;
    decodeThread_ = std::thread([this] { decodeLoop(); });
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "decode thread started");
}

bool Engine::openTrack(int fd, std::string *errMsg, TrackInfo *outInfo)
{
    if (errMsg == nullptr || outInfo == nullptr) {
        return false;
    }
    ensureThread();
    stopTrack();

    std::lock_guard<std::mutex> lk(stateM_);
    // 探测链:DSD(magic 确定性,最先)→ FLAC → WAV
    auto dsd = std::make_unique<DsdDecoder>();
    if (dsd->openFile(fd, TrackInfo{})) {
        decoder_ = std::move(dsd);
    } else {
        auto flac = std::make_unique<FlacDecoder>();
        if (flac->openFile(fd, TrackInfo{})) {
            decoder_ = std::move(flac);
        } else {
            auto wav = std::make_unique<WavDecoder>();
            if (wav->openFile(fd, TrackInfo{})) {
                decoder_ = std::move(wav);
            } else {
                *errMsg = "unsupported or corrupted file (dsd/flac/wav probe failed)";
                return false;
            }
        }
    }

    info_ = decoder_->info();
    syncInfoAtomicsLocked();
    fmt_ = decoder_->outFormat();
    // 频谱表按新采样率重建(禁用态下仅重置窗口,开销极小)
    timbrava::vizPrepare(info_.sampleRate, info_.channels);
    ring_.reset();
    framesConsumed_ = 0;
    eof_ = false;
    seeking_ = false;
    seekTargetFrames_ = -1;
    // crossfade 状态清零(stopTrack 已 abort,此处兜底复位全部过渡态)
    xfPending_.store(false, std::memory_order_release);
    xfActive_.store(false, std::memory_order_release);
    xfPromoted_.store(false, std::memory_order_release);
    xfDrainingRing2_.store(false, std::memory_order_release);
    xfRingReady_.store(false, std::memory_order_release);
    xfEngaged_.store(false, std::memory_order_release);
    xfSessionPtr_.store(nullptr, std::memory_order_seq_cst);
    {
        std::lock_guard<std::mutex> xlk(xfM_);
        xfSession_.reset();
        xfDrainingSession_.reset();
    }

    // 重采样与回调草稿缓冲一次性预分配(此刻 out_ 已销毁,渲染回调未运行;保证 RT 回调零堆分配)
    resFifo_.clear();
    resBase_ = 0;
    resIdx_ = 0;
    resPhase_ = 0.0;
    resCarryBuf_.clear();
    resDrained_ = false;
    resAppliedGen_ = resResetGen_.load(std::memory_order_acquire);
    const size_t chSz = static_cast<size_t>(info_.channels > 0 ? info_.channels : 2);
    const size_t srcBpsSz = fmt_ == OutputFormat::U8 ? 1u : fmt_ == OutputFormat::S16LE ? 2u : 4u;
    const size_t frameBytesSz = chSz * srcBpsSz;
    const size_t maxCbFrames = std::max<size_t>(16384u, static_cast<size_t>(info_.sampleRate > 0 ? info_.sampleRate : 48000) / 4u);
    renderTmp_.resize(maxCbFrames * frameBytesSz);
    dspIntTmp_.resize(maxCbFrames * chSz);
    xfTmpA_.resize(maxCbFrames * frameBytesSz);
    xfTmpB_.resize(maxCbFrames * frameBytesSz);
    xfTmpF_.resize(maxCbFrames * chSz);
    resTmpBuf_.resize(64u * 1024u);
    resCarryBuf_.reserve(128u * 1024u);
    resFifo_.reserve(maxCbFrames * 4u * chSz);

    // DSP(PEQ/RG/跳过静音)或倍速启用时渲染走 F32 管线;关闭时保持整型直通(比特完美)
    // crossfade(0.23.0):混音需 F32 域,启用时恒走 F32(混音窗口外的恒等路径听感无差)
    bool useDsp = dspActive() || speed_.load() != 1.0f || (xfEnabled_.load() && xfMs_.load() > 0);
    OutputFormat renderFmt = fmt_;
    if (useDsp && renderFmt != OutputFormat::F32LE) {
        renderFmt = OutputFormat::F32LE;
    }
    f32Render_ = (renderFmt == OutputFormat::F32LE);
    // 恒 prepare:让声道数/采样率始终有效(否则全关路径下播放中启用平衡时,
    // dspSetBalance 发布的参数 channels=0 不生效);声明(频段/RG/平衡)保留并按新率重算
    timbrava::dspPrepare(info_.sampleRate, info_.channels);
    timbrava::dspSetReplayGain(lastTrackGain_.load(), lastTrackPeak_.load(),
                               lastAlbumGain_.load(), lastAlbumPeak_.load(), rgMode_.load());
    out_ = std::make_unique<AudioOutput>();
    int channels = info_.channels;
    OutputFormat fmtCopy = fmt_;
    bool ok = out_->createWithFormat(
        info_, renderFmt,
        [this, channels, fmtCopy, renderFmt](OH_AudioRenderer *, void *, void *buffer, int32_t length) -> OH_AudioData_Callback_Result {
            struct RenderCbGuard {
                std::atomic<bool> &flag;
                explicit RenderCbGuard(std::atomic<bool> &f) noexcept : flag(f) {
                    flag.store(true, std::memory_order_seq_cst);
                }
                ~RenderCbGuard() noexcept {
                    flag.store(false, std::memory_order_seq_cst);
                }
            };
            RenderCbGuard cbGuard(this->inRenderCb_);

            if (length <= 0) {
                return AUDIO_DATA_CALLBACK_RESULT_VALID;
            }
            int srcBps = fmtCopy == OutputFormat::U8 ? 1 : fmtCopy == OutputFormat::S16LE ? 2 : 4;
            int frameBytes = channels * srcBps;
            if (frameBytes <= 0) {
                return AUDIO_DATA_CALLBACK_RESULT_INVALID;
            }
            if (seeking_.load(std::memory_order_seq_cst)) {
                std::memset(buffer, 0, static_cast<size_t>(length));
                return AUDIO_DATA_CALLBACK_RESULT_VALID;
            }
            const float speed = speed_.load(std::memory_order_acquire);
            if (speed != 1.0f) {
                this->produceSpeeded(static_cast<uint8_t *>(buffer), static_cast<size_t>(length),
                                     channels, fmtCopy, renderFmt == OutputFormat::F32LE);
                return AUDIO_DATA_CALLBACK_RESULT_VALID;
            }
            size_t n = 0;
            if (renderFmt == OutputFormat::F32LE) {
                // F32 渲染:按输出帧数反推源字节数再读(全部使用预分配 renderTmp_,零堆分配)
                const size_t outFrames = static_cast<size_t>(length) / (static_cast<size_t>(channels) * 4);
                const size_t want = outFrames * static_cast<size_t>(frameBytes);
                const size_t capBytes = (renderTmp_.size() / static_cast<size_t>(frameBytes)) *
                                        static_cast<size_t>(frameBytes);
                const size_t safeWant = std::min(want, capBytes);
                if (xfPending_.load(std::memory_order_acquire)) {
                    // crossfade 倒计时:旧流全量渲染,消费满 xfStartIn_ 后进入混音窗口。
                    n = ring_.read(renderTmp_.data(), safeWant);
                    if (n > 0) {
                        size_t frames = n / static_cast<size_t>(frameBytes);
                        size_t floatOut = frames * static_cast<size_t>(channels) * 4;
                        timbrava::convertToInterleavedF32(renderTmp_.data(),
                                                          frames * static_cast<size_t>(frameBytes), fmtCopy,
                                                          reinterpret_cast<float *>(buffer));
                        if (dspActive()) {
                            timbrava::dspProcessInterleavedF32(reinterpret_cast<float *>(buffer), frames);
                        }
                        timbrava::vizFeedF32(reinterpret_cast<float *>(buffer), frames, channels);
                        n = floatOut;
                        framesConsumed_ += static_cast<int64_t>(frames);
                        const int64_t after = xfStartIn_.fetch_sub(static_cast<int64_t>(frames)) -
                                              static_cast<int64_t>(frames);
                        if (after <= 0) {
                            xfPending_.store(false, std::memory_order_release);
                            xfActive_.store(true, std::memory_order_release);
                            framesConsumed_.store(0, std::memory_order_release); // 新曲时间轴从混音起点起计
                            pushRtEvent(RtEvent::XF_FADE_START);
                        }
                    }
                } else if (xfActive_.load(std::memory_order_acquire)) {
                    // 混音窗口:旧 ring_ 淡出 + 新 ring2_ 淡入;走完零拷贝切 xfDrainingRing2_
                    const size_t frames = this->xfMixRead(static_cast<uint8_t *>(buffer), outFrames, channels, fmtCopy);
                    if (dspActive()) {
                        timbrava::dspProcessInterleavedF32(reinterpret_cast<float *>(buffer), frames);
                    }
                    timbrava::vizFeedF32(reinterpret_cast<float *>(buffer), frames, channels);
                    n = frames * static_cast<size_t>(channels) * 4;
                    framesConsumed_ += static_cast<int64_t>(frames);
                } else if (xfDrainingRing2_.load(std::memory_order_acquire)) {
                    // promote 后零拷贝接力:直读 sess->ring2 余量,读尽且 ring_ 预填就绪后无缝切回 ring_
                    CrossfadeSession *sess = xfSessionPtr_.load(std::memory_order_seq_cst);
                    size_t rawGot = 0;
                    if (sess != nullptr) {
                        rawGot = sess->ring2.read(renderTmp_.data(), safeWant);
                        if (rawGot < safeWant && xfRingReady_.load(std::memory_order_acquire)) {
                            const size_t tailGot = ring_.read(renderTmp_.data() + rawGot, safeWant - rawGot);
                            rawGot += tailGot;
                            xfDrainingRing2_.store(false, std::memory_order_release);
                        }
                    } else {
                        xfDrainingRing2_.store(false, std::memory_order_release);
                        rawGot = ring_.read(renderTmp_.data(), safeWant);
                    }
                    if (rawGot > 0) {
                        size_t frames = rawGot / static_cast<size_t>(frameBytes);
                        size_t floatOut = frames * static_cast<size_t>(channels) * 4;
                        timbrava::convertToInterleavedF32(renderTmp_.data(),
                                                          frames * static_cast<size_t>(frameBytes), fmtCopy,
                                                          reinterpret_cast<float *>(buffer));
                        if (dspActive()) {
                            timbrava::dspProcessInterleavedF32(reinterpret_cast<float *>(buffer), frames);
                        }
                        timbrava::vizFeedF32(reinterpret_cast<float *>(buffer), frames, channels);
                        n = floatOut;
                        framesConsumed_ += static_cast<int64_t>(frames);
                    }
                } else {
                    n = ring_.read(renderTmp_.data(), safeWant);
                    if (n > 0) {
                        size_t frames = n / static_cast<size_t>(frameBytes);
                        size_t floatOut = frames * static_cast<size_t>(channels) * 4;
                        timbrava::convertToInterleavedF32(renderTmp_.data(),
                                                          frames * static_cast<size_t>(frameBytes), fmtCopy,
                                                          reinterpret_cast<float *>(buffer));
                        if (dspActive()) {
                            timbrava::dspProcessInterleavedF32(reinterpret_cast<float *>(buffer), frames);
                        }
                        timbrava::vizFeedF32(reinterpret_cast<float *>(buffer), frames, channels);
                        n = floatOut;
                        framesConsumed_ += static_cast<int64_t>(frames);
                        consumeGaplessFrames(static_cast<int64_t>(frames));
                    }
                }
            } else {
                n = ring_.read(static_cast<uint8_t *>(buffer), static_cast<size_t>(length));
                const int64_t framesRead = static_cast<int64_t>(n / static_cast<size_t>(frameBytes));
                framesConsumed_ += framesRead;
                consumeGaplessFrames(framesRead);
                if (framesRead > 0) {
                    if (dspActive()) {
                        // 播放中启用 DSP:整型直通流按预分配 dspIntTmp_ 分块就地转 F32→DSP→回包(零分配)
                        const size_t capFrames = dspIntTmp_.size() / static_cast<size_t>(channels);
                        size_t offsetFrames = 0;
                        const size_t totalFrames = static_cast<size_t>(framesRead);
                        while (offsetFrames < totalFrames && capFrames > 0) {
                            const size_t chunkF = std::min(totalFrames - offsetFrames, capFrames);
                            uint8_t *chunkPtr = static_cast<uint8_t *>(buffer) +
                                                offsetFrames * static_cast<size_t>(frameBytes);
                            timbrava::convertToInterleavedF32(chunkPtr, chunkF * static_cast<size_t>(frameBytes),
                                                              fmtCopy, dspIntTmp_.data());
                            timbrava::dspProcessInterleavedF32(dspIntTmp_.data(), chunkF);
                            packF32ToInt(dspIntTmp_.data(), chunkF, channels, fmtCopy, chunkPtr);
                            timbrava::vizFeedF32(dspIntTmp_.data(), chunkF, channels);
                            offsetFrames += chunkF;
                        }
                    } else {
                        // 比特完美整型直通路径同样采集(只读源缓冲,不动音频数据)
                        timbrava::vizFeedInt(static_cast<uint8_t *>(buffer),
                                             static_cast<size_t>(framesRead), channels, fmtCopy);
                    }
                }
            }
            if (n < static_cast<size_t>(length)) {
                std::memset(static_cast<uint8_t *>(buffer) + n, 0, static_cast<size_t>(length) - n);
                if (!eof_.load(std::memory_order_acquire)) {
                    int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(
                                      std::chrono::steady_clock::now().time_since_epoch())
                                      .count();
                    int64_t last = lastUnderrunMs_;
                    if (now - last > 2000) {
                        lastUnderrunMs_ = now;
                        pushRtEvent(RtEvent::UNDERRUN);
                    }
                }
            }
            return AUDIO_DATA_CALLBACK_RESULT_VALID;
        },
        [this](int forceType, int hint) {
            OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "interrupt force=%{public}d hint=%{public}d", forceType, hint);
            pushEvent("{\"ev\":\"interrupt\",\"force\":" + std::to_string(forceType) +
                      ",\"hint\":" + std::to_string(hint) + "}");
        },
        [this](int code) { pushEvent("{\"ev\":\"error\",\"src\":\"renderer\",\"code\":" + std::to_string(code) + "}"); });

    if (!ok) {
        *errMsg = "audio renderer create failed(采样率/格式可能不被支持)";
        out_.reset();
        decoder_.reset();
        return false;
    }
    out_->setVolume(volume_.load());
    mode_ = EngineMode::READY;
    *outInfo = info_;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "track opened codec=%{public}s rate=%{public}d ch=%{public}d "
                                                 "bits=%{public}d frames=%{public}lld",
                 info_.codec, info_.sampleRate, info_.channels, info_.bitsPerSample,
                 static_cast<long long>(info_.totalFrames));
    return true;
}

void Engine::play()
{
    std::lock_guard<std::mutex> lk(stateM_);
    EngineMode m = mode_.load();
    if (m != EngineMode::READY && m != EngineMode::PAUSED) {
        return;
    }
    if (out_ != nullptr && out_->start()) {
        mode_ = EngineMode::PLAYING;
        ring_.setWritable(true);
        notifyWake();
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "play");
    }
}

void Engine::pause()
{
    std::lock_guard<std::mutex> lk(stateM_);
    if (mode_.load() != EngineMode::PLAYING) {
        return;
    }
    if (out_ != nullptr && out_->pause()) {
        mode_ = EngineMode::PAUSED;
        ring_.setWritable(false);
        notifyWake();
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "pause");
    }
}

void Engine::stopTrack()
{
    std::lock_guard<std::mutex> lk(stateM_);
    nextDecoder_.reset(); // gapless 预排随当前曲一并废弃(含 IDLE 早退分支)
    hasNext_ = false;
    abortFadeLocked(false); // crossfade 过渡随 stop 一并中止(xf 线程 join、会话释放)
    clearGaplessBounds();
    curWrittenFrames_ = 0;
    if (mode_.load() == EngineMode::IDLE) {
        return;
    }
    mode_ = EngineMode::IDLE;
    ring_.abort(); // 解锁可能阻塞在 write 的解码线程
    notifyWake();
    if (out_ != nullptr) {
        out_->destroy();
        out_.reset();
    }
    decoder_.reset();
    info_ = TrackInfo{};
    syncInfoAtomicsLocked();
    framesConsumed_ = 0;
    eof_ = false;
    seeking_ = false;
    seekTargetFrames_ = -1;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "track stopped");
}

bool Engine::seekMs(int64_t ms, std::string *errMsg)
{
    if (errMsg == nullptr) {
        return false;
    }
    std::lock_guard<std::mutex> lk(stateM_);
    if (mode_.load() == EngineMode::IDLE || decoder_ == nullptr || info_.sampleRate <= 0) {
        *errMsg = "no active track";
        return false;
    }
    int64_t target = ms * info_.sampleRate / 1000;
    int64_t maxFrame = info_.totalFrames;
    if (maxFrame > 0) {
        target = std::min(target, maxFrame);
    }
    if (target < 0) {
        target = 0;
    }
    seekTargetFrames_ = target;
    ring_.setWritable(false); // 让阻塞 write 尽快退出,解码线程统一 applySeek
    ring_.abort();
    if (mode_.load() == EngineMode::PLAYING) {
        ring_.setWritable(true);
    }
    notifyWake();
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "seek req ms=%{public}lld frame=%{public}lld",
                 static_cast<long long>(ms), static_cast<long long>(target));
    return true;
}

void Engine::applySeek()
{
    int64_t target = seekTargetFrames_.exchange(-1);
    if (target < 0) {
        return;
    }
    {
        // crossfade:seek 即中止过渡。fade 已发声(Active/DrainingRing2)→ 时间轴属新曲,收编新曲解码器;
        // 仅排程(Pending)→ 时间轴仍属旧曲,维持旧解码器。
        std::lock_guard<std::mutex> lk(stateM_);
        abortFadeLocked(xfActive_.load() || xfDrainingRing2_.load());
    }
    seeking_.store(true, std::memory_order_seq_cst); // 渲染回调置零、不消费
    waitRenderCbIdle();                              // 等正在运行的渲染回调退出后再安全 flush
    ring_.setWritable(false);
    ring_.flushAll();
    bool ok = false;
    {
        std::lock_guard<std::mutex> lk(stateM_);
        if (decoder_ != nullptr) {
            ok = decoder_->seekToFrame(target);
        }
    }
    if (!ok) {
        pushEvent("{\"ev\":\"error\",\"src\":\"seek\"}");
    }
    framesConsumed_ = target;
    eof_ = false;
    clearGaplessBounds(); // seek 打乱时间轴:放弃挂起的交接通知,重新记账
    curWrittenFrames_ = 0;
    ring_.reset();
    // 经原子代次通知渲染回调独占复位重采样缓冲,严禁在解码线程直接 clear resFifo_/resCarryBuf_
    requestResamplerReset(target);
    ring_.setWritable(mode_.load() == EngineMode::PLAYING);
    // 预填 96KB 或 500ms 超时再放开渲染(P2 seek 优化:256KB/1s → 96KB/0.5s,目标 <300ms)
    for (int i = 0; i < 50 && mode_.load() == EngineMode::PLAYING; i++) {
        if (ring_.sizeLocked() >= 96 * 1024) {
            break;
        }
        std::unique_lock<std::mutex> lk(wakeM_);
        wakeCv_.wait_for(lk, std::chrono::milliseconds(10), [this]() {
            return quit_.load() || mode_.load() != EngineMode::PLAYING || ring_.sizeLocked() >= 96 * 1024;
        });
    }
    seeking_ = false;
    const int sr = curSampleRate_.load(std::memory_order_acquire);
    int64_t ms = target * 1000 / (sr > 0 ? sr : 44100);
    pushEvent("{\"ev\":\"seekDone\",\"ms\":" + std::to_string(ms) + "}");
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "seek applied frame=%{public}lld ok=%{public}d",
                 static_cast<long long>(target), ok ? 1 : 0);
}

void Engine::decodeLoop()
{
    std::vector<uint8_t> chunk(64 * 1024);
    while (!quit_.load()) {
        cleanupDrainedSession();
        EngineMode m = mode_.load();
        if (m == EngineMode::IDLE) {
            std::unique_lock<std::mutex> lk(wakeM_);
            wakeCv_.wait_for(lk, std::chrono::milliseconds(100), [this]() {
                return quit_.load() || mode_.load() != EngineMode::IDLE;
            });
            continue;
        }
        if (seekTargetFrames_.load() >= 0) {
            applySeek();
            continue;
        }
        if (m == EngineMode::READY || m == EngineMode::PAUSED) {
            std::unique_lock<std::mutex> lk(wakeM_);
            wakeCv_.wait_for(lk, std::chrono::milliseconds(50), [this]() {
                return quit_.load() || seekTargetFrames_.load() >= 0 ||
                       (mode_.load() != EngineMode::READY && mode_.load() != EngineMode::PAUSED);
            });
            continue;
        }
        if (eof_.load()) {
            // gapless(M3):当前曲解码尽且已预排下一曲 → 交换解码器无缝续填 ring。
            // ring 内剩余旧曲尾部照常渲染,新曲数据直接续写,renderer 无感——真无缝。
            // crossfade(0.23.0):启用且旧流余量足够时改走过渡——xf 线程解码新曲入 ring2_,
            // 渲染回调混音;窗口过小(<250ms)退回 gapless swap。倍速≠1 时两者均禁用。
            if (hasNext_.load()) {
                // 若上一轮 crossfade 的 ring2 尾声尚未完全播完,短等后再进入下一轮交接
                if (xfDrainingRing2_.load(std::memory_order_acquire)) {
                    std::unique_lock<std::mutex> wl(wakeM_);
                    wakeCv_.wait_for(wl, std::chrono::milliseconds(10));
                    continue;
                }
                cleanupDrainedSession();
                std::lock_guard<std::mutex> lk(stateM_);
                if (nextDecoder_ != nullptr && decoder_ != nullptr) {
                    if (speed_.load() == 1.0f) {
                        const int chL = info_.channels > 0 ? info_.channels : 2;
                        const int bpsL = fmt_ == OutputFormat::U8 ? 1 : fmt_ == OutputFormat::S16LE ? 2 : 4;
                        const int64_t remainFrames =
                            static_cast<int64_t>(ring_.sizeLocked() / static_cast<size_t>(bpsL * chL));
                        const int rateL = info_.sampleRate > 0 ? info_.sampleRate : 44100;
                        const int64_t wantFade = xfEnabled_.load()
                                                     ? static_cast<int64_t>(xfMs_.load()) * rateL / 1000
                                                     : 0;
                        const int64_t fadeFrames = std::min(wantFade, remainFrames);
                        if (wantFade > 0 && fadeFrames >= rateL / 4 && f32Render_.load()) {
                            // F32 渲染守卫:整型直通分支无混音支持,若设置晚到仍选了整型,
                            // 此处退回 gapless swap(否则 pending 永不被消费,decode 线程卡死 park)
                            // (0.23.0 实测:新进程首曲 open 先于 setCrossfade 时命中)
                            // 先算好倒计再发起(engage 内部置 pending,渲染线程立刻可见)
                            xfStartIn_ = remainFrames - fadeFrames;
                            engageCrossfadeLocked(std::move(nextDecoder_), fadeFrames);
                            nextDecoder_.reset();
                            continue;
                        }
                        // 记账:本曲实际写入 ring 的帧数 = 渲染到下曲交界的距离
                        pushGaplessBound(curWrittenFrames_);
                        curWrittenFrames_ = 0;
                        decoder_ = std::move(nextDecoder_);
                        info_ = nextInfo_;
                        syncInfoAtomicsLocked();
                        eof_ = false;
                        hasNext_ = false;
                        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG,
                                     "gapless decoder swapped next_frames=%{public}lld",
                                     static_cast<long long>(info_.totalFrames));
                        continue;
                    }
                    nextDecoder_.reset(); // 倍速:放弃无缝
                    hasNext_ = false;
                }
                continue;
            }
            // crossfade 已排程/进行中:park 至 promote/abort,再异步接管新曲解码器并预填 ring_
            if (xfPending_.load() || xfActive_.load() || xfPromoted_.load()) {
                while (!quit_.load() && (xfPending_.load() || xfActive_.load()) && !xfPromoted_.load()
                       && seekTargetFrames_.load() < 0) {
                    std::unique_lock<std::mutex> wl(wakeM_);
                    wakeCv_.wait_for(wl, std::chrono::milliseconds(10), [this]() {
                        return quit_.load() || xfPromoted_.load() || seekTargetFrames_.load() >= 0 ||
                               (!xfPending_.load() && !xfActive_.load());
                    });
                }
                if (xfPromoted_.load() && !xfActive_.load()) {
                    std::shared_ptr<CrossfadeSession> sess;
                    {
                        std::lock_guard<std::mutex> xlk(xfM_);
                        sess = xfSession_;
                    }
                    std::unique_ptr<IDecoder> inc;
                    if (sess != nullptr) {
                        // 停止 xfThread 写入(不清空 ring2 已缓冲数据,RT 正在无锁读完剩余 ~1s)
                        sess->ring2.abort();
                        {
                            std::unique_lock<std::mutex> slk(sess->m);
                            sess->cv.notify_all();
                            sess->cv.wait_for(slk, std::chrono::milliseconds(3000), [&]() {
                                return quit_.load() || !sess->threadLive.load(std::memory_order_acquire) ||
                                       sess->cancelled.load(std::memory_order_acquire);
                            });
                            if (!sess->threadLive.load(std::memory_order_acquire) &&
                                !sess->cancelled.load(std::memory_order_acquire)) {
                                inc = std::move(sess->decoder);
                            }
                        }
                    }
                    // 等 RT 回调完全离开 xfActive_(此时 RT 仅读 sess->ring2,绝不碰 ring_)再安全清空旧 ring_
                    waitRenderCbIdle();
                    ring_.flushAll();
                    ring_.reset();
                    bool adopted = false;
                    {
                        std::lock_guard<std::mutex> lk(stateM_);
                        if (inc != nullptr && mode_.load() != EngineMode::IDLE) {
                            decoder_ = std::move(inc);
                            info_ = decoder_->info();
                            syncInfoAtomicsLocked();
                            curWrittenFrames_ = 0;
                            eof_ = false;
                            adopted = true;
                            // 预填最多 256KB 新曲后续帧到 ring_,确保 RT 读空 ring2 切回 ring_ 时无缝不断音
                            const int chP = info_.channels > 0 ? info_.channels : 2;
                            const int bpsP = fmt_ == OutputFormat::U8 ? 1 : fmt_ == OutputFormat::S16LE ? 2 : 4;
                            const int64_t maxF = static_cast<int64_t>(chunk.size()) / (bpsP * chP);
                            size_t prefilled = 0;
                            while (prefilled < 256u * 1024u) {
                                const int64_t gotP = decoder_->readFrames(chunk.data(), maxF, chunk.size());
                                if (gotP <= 0) {
                                    eof_ = true;
                                    break;
                                }
                                curWrittenFrames_ += gotP;
                                const size_t bP = static_cast<size_t>(gotP) * static_cast<size_t>(chP * bpsP);
                                const size_t wP = ring_.write(chunk.data(), bP);
                                prefilled += wP;
                                if (wP < bP) {
                                    break;
                                }
                            }
                            OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG,
                                         "crossfade adopted by decode thread prefilled=%{public}zu", prefilled);
                        }
                    }
                    {
                        std::lock_guard<std::mutex> xlk(xfM_);
                        if (xfSession_ == sess) {
                            xfDrainingSession_ = std::move(xfSession_);
                        }
                    }
                    // 通知 RT 回调:ring_ 已就绪,读空 sess->ring2 后立即切回 ring_
                    xfRingReady_.store(true, std::memory_order_release);
                    xfEngaged_.store(false, std::memory_order_release);
                    xfPromoted_.store(false, std::memory_order_release);
                    (void)adopted;
                }
                continue;
            }
            if (ring_.sizeLocked() == 0 && !xfDrainingRing2_.load(std::memory_order_acquire)) {
                // 倍速时等渲染线程把重采样尾部播完再发 end(否则最多截尾 ~1s)
                if (speed_.load() != 1.0f && !resDrained_.load()) {
                    std::unique_lock<std::mutex> lk(wakeM_);
                    wakeCv_.wait_for(lk, std::chrono::milliseconds(20));
                    continue;
                }
                std::lock_guard<std::mutex> lk(stateM_);
                if (mode_.load() == EngineMode::PLAYING) {
                    if (out_ != nullptr) {
                        out_->stop();
                    }
                    mode_ = EngineMode::READY;
                    pushEvent("{\"ev\":\"end\"}");
                    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "track end");
                }
            } else {
                std::unique_lock<std::mutex> lk(wakeM_);
                wakeCv_.wait_for(lk, std::chrono::milliseconds(20));
            }
            continue;
        }
        int64_t got = 0;
        int channels = 0;
        OutputFormat fmtNow = fmt_;
        {
            std::lock_guard<std::mutex> lk(stateM_);
            if (decoder_ == nullptr) {
                continue;
            }
            channels = info_.channels;
            int bytesPerSample = fmt_ == OutputFormat::U8 ? 1 : fmt_ == OutputFormat::S16LE ? 2 : 4;
            int64_t maxFrames = static_cast<int64_t>(chunk.size()) / (bytesPerSample * channels);
            got = decoder_->readFrames(chunk.data(), maxFrames, chunk.size());
            fmtNow = fmt_;
        }
        if (got <= 0) {
            eof_ = true;
            continue;
        }
        int bytesPerSample = fmtNow == OutputFormat::U8 ? 1 : fmtNow == OutputFormat::S16LE ? 2 : 4;
        size_t bytes = static_cast<size_t>(got) * channels * bytesPerSample;
        curWrittenFrames_ += got; // 交接账本:按解码产出帧数记(部分写仅发生于 stop/seek,届时账本已清)
        size_t written = ring_.write(chunk.data(), bytes);
        if (written < bytes) {
            // 被暂停/中止打断:本段作废;P0 简化(暂停场景 write 不会被截断,只有 stop/seek)
            eof_ = false;
        }
        // 背压:缓冲 >90% 时小睡,降低空转
        if (ring_.sizeLocked() > ring_.capacity() * 9 / 10) {
            std::unique_lock<std::mutex> lk(wakeM_);
            wakeCv_.wait_for(lk, std::chrono::milliseconds(30));
        }
    }
}

void Engine::shutdown()
{
    stopTrack();
    quit_ = true;
    ring_.abort();
    notifyWake();
    if (threadStarted_ && decodeThread_.joinable()) {
        decodeThread_.join();
        threadStarted_ = false;
    }
    if (xfThread_.joinable()) {
        xfThread_.join(); // 防 joinable 线程析构 terminate
    }
}

EngineMode Engine::mode() const { return mode_.load(); }

bool Engine::hasTrack() const { return mode_.load() != EngineMode::IDLE; }

void Engine::setPeqEnabled(bool on)
{
    peqEnabled_ = on;
    timbrava::dspSetPeqEnabled(on);
    if (on) {
        const int sr = curSampleRate_.load(std::memory_order_acquire);
        const int ch = curChannels_.load(std::memory_order_acquire);
        timbrava::dspPrepare(sr > 0 ? sr : 44100, ch > 0 ? ch : 2);
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "dsp peq %{public}s", on ? "on" : "off");
}

void Engine::setPeqBand(int index, int type, float freq, float gainDb, float q)
{
    timbrava::dspSetPeqBand(index, type, freq, gainDb, q);
}

void Engine::setReplayGain(float trackGainDb, float trackPeak, float albumGainDb, float albumPeak, int mode)
{
    lastTrackGain_ = trackGainDb;
    lastTrackPeak_ = trackPeak;
    lastAlbumGain_ = albumGainDb;
    lastAlbumPeak_ = albumPeak;
    rgMode_ = mode;
    timbrava::dspSetReplayGain(trackGainDb, trackPeak, albumGainDb, albumPeak, mode);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "dsp rg mode=%{public}d track=%{public}s", mode, std::to_string(trackGainDb).c_str());
}

void Engine::setSkipSilence(bool on)
{
    skipSilence_ = on;
    timbrava::dspSetSkipSilence(on);
    if (on) {
        // 保证 DSP 配置已按当前曲目 prepare(否则门控无采样率可用)
        const int sr = curSampleRate_.load(std::memory_order_acquire);
        const int ch = curChannels_.load(std::memory_order_acquire);
        timbrava::dspPrepare(sr > 0 ? sr : 44100, ch > 0 ? ch : 2);
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "dsp skip silence %{public}s", on ? "on" : "off");
}

void Engine::setSpeed(float speed)
{
    if (!(speed > 0.0f)) {
        speed = 1.0f;
    }
    const float clamped = std::min(3.0f, std::max(0.25f, speed));
    const float prev = speed_.load(std::memory_order_acquire);
    if (clamped != 1.0f) {
        // 倍速≠1 与 crossfade 互斥:先中止过渡并请求渲染线程复位重采样,再发布新倍速
        std::lock_guard<std::mutex> lk(stateM_);
        const bool adopted = abortFadeLocked(xfActive_.load() || xfDrainingRing2_.load());
        if (adopted || prev == 1.0f) {
            requestResamplerReset(framesConsumed_.load(std::memory_order_acquire));
        }
    }
    speed_.store(clamped, std::memory_order_release);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "speed %{public}s", std::to_string(clamped).c_str());
}

void Engine::setBalance(float balance, bool mono)
{
    float b = std::max(-1.0f, std::min(1.0f, balance));
    balance_.store(b);
    mono_.store(mono);
    timbrava::dspSetBalance(b, mono);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "balance %{public}s mono=%{public}d",
                 std::to_string(b).c_str(), mono ? 1 : 0);
}

void Engine::setVizEnabled(bool on)
{
    timbrava::vizSetEnabled(on);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "viz %{public}s", on ? "on" : "off");
}

bool Engine::balanceActive() const
{
    const float b = balance_.load();
    return mono_.load() || b > 0.001f || b < -0.001f;
}

bool Engine::dspActive() const
{
    return peqEnabled_.load() || rgMode_.load() != 0 || skipSilence_.load() || balanceActive();
}

// ReplayGain 扫描:独立解码器全曲解码 → 50ms 块 RMS → 95 分位。
// 在 napi 异步工作线程运行;与播放管线共享的只有 dsp.cpp 的分析静态区
// (ArkTS 侧保证同一时间只有一次扫描)。
bool Engine::analyzeTrack(int fd, float *outRmsDb, float *outPeak, int64_t *outDurationMs, std::string *errMsg)
{
    if (outRmsDb == nullptr || outPeak == nullptr || outDurationMs == nullptr || errMsg == nullptr) {
        return false;
    }
    std::unique_ptr<IDecoder> dec;
    auto flac = std::make_unique<FlacDecoder>();
    if (flac->openFile(fd, TrackInfo{})) {
        dec = std::move(flac);
    } else {
        auto wav = std::make_unique<WavDecoder>();
        if (wav->openFile(fd, TrackInfo{})) {
            dec = std::move(wav);
        } else {
            *errMsg = "unsupported codec for rg scan (flac/wav only)";
            return false;
        }
    }
    const TrackInfo info = dec->info();
    const int ch = info.channels > 0 ? info.channels : 2;
    const OutputFormat fmt = dec->outFormat();
    const int bps = fmt == OutputFormat::U8 ? 1 : fmt == OutputFormat::S16LE ? 2 : 4;

    timbrava::DspAnalyzer analyzer;
    std::vector<uint8_t> buf(256 * 1024);
    int64_t totalFrames = 0;
    for (;;) {
        const int64_t maxFrames = static_cast<int64_t>(buf.size()) / (static_cast<int64_t>(bps) * ch);
        const int64_t got = dec->readFrames(buf.data(), maxFrames, buf.size());
        if (got <= 0) {
            break;
        }
        totalFrames += got;
        std::vector<float> fbuf(static_cast<size_t>(got) * ch);
        timbrava::convertToInterleavedF32(buf.data(), static_cast<size_t>(got) * ch * bps, fmt, fbuf.data());
        analyzer.addBlock(fbuf.data(), static_cast<size_t>(got), ch);
    }
    float rms = 0.0f;
    float peak = 0.0f;
    analyzer.finish(&rms, &peak);
    *outRmsDb = rms;
    *outPeak = peak;
    *outDurationMs = info.sampleRate > 0 ? totalFrames * 1000 / info.sampleRate : 0;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "analyze done frames=%{public}lld rms=%{public}s peak=%{public}s",
                 static_cast<long long>(totalFrames), std::to_string(rms).c_str(),
                 std::to_string(peak).c_str());
    return true;
}

// 波形包络(0.19.0):独立解码器整曲读一遍,按桶取峰值,全局归一化。
// 与 analyzeTrack 同构:flac/wav;DSD 整曲解码代价过高,不纳入(波形条仅 PCM 无损)。
bool Engine::analyzeEnvelope(int fd, int buckets, std::vector<float> &out, std::string *errMsg)
{
    if (errMsg == nullptr) {
        return false;
    }
    if (buckets <= 0 || buckets > 4096) {
        buckets = 400;
    }
    std::unique_ptr<IDecoder> dec;
    auto flac = std::make_unique<FlacDecoder>();
    if (flac->openFile(fd, TrackInfo{})) {
        dec = std::move(flac);
    } else {
        auto wav = std::make_unique<WavDecoder>();
        if (wav->openFile(fd, TrackInfo{})) {
            dec = std::move(wav);
        } else {
            *errMsg = "unsupported codec for envelope (flac/wav only)";
            return false;
        }
    }
    const TrackInfo info = dec->info();
    const int ch = info.channels > 0 ? info.channels : 2;
    const OutputFormat fmt = dec->outFormat();
    const int bps = fmt == OutputFormat::U8 ? 1 : fmt == OutputFormat::S16LE ? 2 : 4;

    out.assign(static_cast<size_t>(buckets), 0.0f);
    std::vector<uint8_t> buf(256 * 1024);
    int64_t frameIdx = 0;
    const double invTotal = info.totalFrames > 0 ? static_cast<double>(buckets) / static_cast<double>(info.totalFrames) : 0.0;
    std::vector<float> fbuf;
    for (;;) {
        const int64_t maxFrames = static_cast<int64_t>(buf.size()) / (static_cast<int64_t>(bps) * ch);
        const int64_t got = dec->readFrames(buf.data(), maxFrames, buf.size());
        if (got <= 0) {
            break;
        }
        fbuf.resize(static_cast<size_t>(got) * ch);
        timbrava::convertToInterleavedF32(buf.data(), static_cast<size_t>(got) * ch * bps, fmt, fbuf.data());
        for (int64_t f = 0; f < got; f++) {
            const int64_t bi = static_cast<int64_t>(static_cast<double>(frameIdx + f) * invTotal);
            size_t b = (bi >= 0 && bi < buckets) ? static_cast<size_t>(bi) : static_cast<size_t>(buckets - 1);
            const float *frame = fbuf.data() + static_cast<size_t>(f) * ch;
            float peak = 0.0f;
            for (int c = 0; c < ch; c++) {
                const float a = frame[c] < 0.0f ? -frame[c] : frame[c];
                if (a > peak) {
                    peak = a;
                }
            }
            if (peak > out[b]) {
                out[b] = peak;
            }
        }
        frameIdx += got;
    }
    // 全局归一化到 [0,1]
    float gmax = 0.0f;
    for (const float v : out) {
        if (v > gmax) {
            gmax = v;
        }
    }
    if (gmax > 1e-6f) {
        for (float &v : out) {
            v /= gmax;
        }
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "envelope done frames=%{public}lld buckets=%{public}d",
                 static_cast<long long>(frameIdx), buckets);
    return true;
}

void Engine::setVolume(float vol)
{
    volume_ = std::max(0.0f, std::min(1.0f, vol));
    std::lock_guard<std::mutex> lk(stateM_);
    if (out_ != nullptr) {
        out_->setVolume(volume_.load());
    }
}

int64_t Engine::positionMs()
{
    const int sr = curSampleRate_.load(std::memory_order_acquire);
    if (sr <= 0) {
        return 0;
    }
    return framesConsumed_.load(std::memory_order_acquire) * 1000 / sr;
}

int64_t Engine::durationMs() const
{
    const int sr = curSampleRate_.load(std::memory_order_acquire);
    const int64_t tf = curTotalFrames_.load(std::memory_order_acquire);
    if (sr <= 0 || tf <= 0) {
        return 0;
    }
    return tf * 1000 / sr;
}

// ---------------- 倍速重采样(渲染回调线程) ----------------

// 向 resFifo_ 补充输入帧:读 ring → 完整帧组装 → 转 F32 → DSP。
// 返回 resIdx_ 之后(含当前对)可用的帧数是否达到 need。
bool Engine::feedResampler(int64_t needFrames, int channels, OutputFormat srcFmt)
{
    const int srcBps = srcFmt == OutputFormat::U8 ? 1 : srcFmt == OutputFormat::S16LE ? 2 : 4;
    const size_t frameBytes = static_cast<size_t>(channels * srcBps);
    if (resTmpBuf_.empty()) {
        resTmpBuf_.resize(64 * 1024);
    }
    for (;;) {
        const int64_t avail = static_cast<int64_t>(resFifo_.size() / static_cast<size_t>(channels)) -
                              (resIdx_ - resBase_);
        if (avail >= needFrames) {
            return true;
        }
        size_t n = ring_.read(resTmpBuf_.data(), resTmpBuf_.size());
        if (n > 0) {
            resCarryBuf_.insert(resCarryBuf_.end(), resTmpBuf_.data(), resTmpBuf_.data() + n);
        }
        const size_t frames = resCarryBuf_.size() / frameBytes;
        if (frames == 0) {
            return false; // ring 空(未 EOF)或 EOF 且无残余
        }
        const size_t useBytes = frames * frameBytes;
        const size_t oldFloats = resFifo_.size();
        resFifo_.resize(oldFloats + frames * static_cast<size_t>(channels));
        timbrava::convertToInterleavedF32(resCarryBuf_.data(), useBytes, srcFmt,
                                          resFifo_.data() + oldFloats);
        if (dspActive()) {
            timbrava::dspProcessInterleavedF32(resFifo_.data() + oldFloats, frames);
        }
        const size_t rem = resCarryBuf_.size() - useBytes;
        if (rem > 0) {
            std::memmove(resCarryBuf_.data(), resCarryBuf_.data() + useBytes, rem);
        }
        resCarryBuf_.resize(rem);
        // 惰性压缩:已消费帧过多时丢弃前段
        const int64_t consumedOff = resIdx_ - resBase_;
        if (consumedOff > 16384) {
            resFifo_.erase(resFifo_.begin(),
                           resFifo_.begin() + static_cast<long>(consumedOff * static_cast<int64_t>(channels)));
            resBase_ = resIdx_;
        }
    }
}

void Engine::produceSpeeded(uint8_t *out, size_t outBytes, int channels, OutputFormat renderFmt, bool f32Render)
{
    // 消费来自 setSpeed / applySeek 的原子复位请求(仅渲染回调线程触碰 resFifo_/resCarryBuf_)
    const uint64_t gen = resResetGen_.load(std::memory_order_acquire);
    if (gen != resAppliedGen_) {
        resAppliedGen_ = gen;
        const int64_t startF = resResetFrame_.load(std::memory_order_relaxed);
        resFifo_.clear();
        resCarryBuf_.clear();
        resBase_ = startF;
        resIdx_ = startF;
        resPhase_ = 0.0;
        resDrained_.store(false, std::memory_order_relaxed);
    }
    const int srcBps = renderFmt == OutputFormat::U8 ? 1 : renderFmt == OutputFormat::S16LE ? 2 : 4;
    const size_t outBps = f32Render ? 4u : static_cast<size_t>(srcBps);
    const size_t outFramesWanted = outBytes / (static_cast<size_t>(channels) * outBps);
    const double speed = speed_.load();
    size_t produced = 0;
    while (produced < outFramesWanted) {
        feedResampler(2, channels, fmt_);
        const int64_t avail = static_cast<int64_t>(resFifo_.size() / static_cast<size_t>(channels)) -
                              (resIdx_ - resBase_);
        if (avail <= 0) {
            if (eof_.load()) {
                resDrained_ = true; // 输入耗尽且已消费完:解码线程可发 end
            }
            break; // ring 暂空或尾部播完:本轮剩余填零
        }
        const float *f0 = resFifo_.data() + static_cast<size_t>(resIdx_ - resBase_) * channels;
        const float *f1 = (avail >= 2) ? f0 + channels : f0; // EOF 末帧:保持最后样本
        const float frac = static_cast<float>(resPhase_);
        if (f32Render) {
            float *dst = reinterpret_cast<float *>(out) + produced * channels;
            for (int c = 0; c < channels; ++c) {
                dst[c] = f0[c] + (f1[c] - f0[c]) * frac;
            }
        } else {
            // 整型渲染流:插值结果量化回渲染格式(speed ≠ 1 本身有损,可接受)
            float tmpFrame[kDspMaxChannels];
            const int chClamped = channels > kDspMaxChannels ? kDspMaxChannels : channels;
            for (int c = 0; c < chClamped; ++c) {
                tmpFrame[c] = f0[c] + (f1[c] - f0[c]) * frac;
            }
            uint8_t *dst = out + produced * static_cast<size_t>(channels) * srcBps;
            packF32ToInt(tmpFrame, 1, chClamped, renderFmt, dst);
        }
        ++produced;
        resPhase_ += speed;
        while (resPhase_ >= 1.0) {
            resPhase_ -= 1.0;
            ++resIdx_;
        }
    }
    // 倍速路径频谱采集(插值成品即所听内容)
    if (produced > 0) {
        if (f32Render) {
            timbrava::vizFeedF32(reinterpret_cast<float *>(out), produced, channels);
        } else {
            timbrava::vizFeedInt(out, produced, channels, renderFmt);
        }
    }
    // 剩余填零
    const size_t filled = produced * static_cast<size_t>(channels) * outBps;
    if (filled < outBytes) {
        std::memset(out + filled, 0, outBytes - filled);
    }
    framesConsumed_ = resIdx_;
}

} // namespace timbrava
