// 频谱可视化实现:4096 点 FFT + 48 对数频段 + 3 槽无锁三缓冲发布。
// 音频线程路径(feed→FFT→publish)零锁零分配;窗口重置与采样率换表经原子代次交由音频线程独占执行。
#include "viz.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>

namespace timbrava {

namespace {

constexpr int kFftSize = 4096;
constexpr int kHopSize = 1024;
constexpr int kHalfSize = kFftSize / 2;
constexpr float kBandLoHz = 30.0f;
constexpr float kBandHiHz = 20000.0f;
constexpr float kNormFloorDb = -84.0f;
constexpr float kNormRangeDb = 84.0f;
constexpr double kPi = 3.14159265358979323846;

std::atomic<bool> g_enabled{false};
std::atomic<int> g_targetSr{48000};
std::atomic<uint32_t> g_resetGen{1}; // 采样率变化或开关切换时递增,由音频线程独占清窗与重算频段表

// ---- 不可变 FFT 常量表(std::call_once 初始化一次,任意线程只读) ----
std::once_flag g_fftTablesOnce;
float g_hann[kFftSize] = {0.0f};
int g_rev[kFftSize] = {0};
float g_twRe[kHalfSize] = {0.0f};
float g_twIm[kHalfSize] = {0.0f};

void ensureFftTables() {
    std::call_once(g_fftTablesOnce, []() {
        for (int i = 0; i < kFftSize; i++) {
            g_hann[i] = 0.5f * (1.0f - std::cos(2.0f * static_cast<float>(kPi) *
                                                static_cast<float>(i) / static_cast<float>(kFftSize - 1)));
        }
        int bits = 0;
        for (int t = kFftSize; t > 1; t >>= 1) {
            bits++;
        }
        for (int i = 0; i < kFftSize; i++) {
            int r = 0;
            for (int b = 0; b < bits; b++) {
                if (i & (1 << b)) {
                    r |= 1 << (bits - 1 - b);
                }
            }
            g_rev[i] = r;
        }
        for (int k = 0; k < kHalfSize; k++) {
            const double a = -2.0 * kPi * static_cast<double>(k) / static_cast<double>(kFftSize);
            g_twRe[k] = static_cast<float>(std::cos(a));
            g_twIm[k] = static_cast<float>(std::sin(a));
        }
    });
}

// ---- 音频线程独占工作区(控制/JS 线程绝不触碰) ----
int g_audioSr = 0;
uint32_t g_appliedResetGen = 0;
int g_bandBin[kVizBandCount + 1] = {0};
float g_win[kFftSize] = {0.0f};
int g_winPos = 0;
int g_pending = 0;
float g_fftRe[kFftSize] = {0.0f};
float g_fftIm[kFftSize] = {0.0f};
int g_frameId = 0;

// ---- 3 槽无锁单向三缓冲发布(音频线程 wait-free 写,JS 线程单调递增读,无 192kHz 覆写风险) ----
// g_pubState: bits[0..1] = latest 槽号(0..2), bit 2 (4u) = 是否有未消费新帧。
// 不变式:{g_writerSlot, g_readerSlot, g_pubState & 3} 恒为 {0,1,2} 排列。
VizSnapshot g_slots[3];
std::atomic<uint32_t> g_pubState{0};
int g_writerSlot = 1; // 音频线程独占
int g_readerSlot = 2; // JS 线程独占(g_pollM 保护多读并发)
std::mutex g_pollM;

void buildBandBins(int sr) {
    const float safeSr = static_cast<float>(sr > 0 ? sr : 48000);
    const float nyqHz = safeSr * 0.5f;
    // 上限不超过 98% Nyquist,避免低采样率(<40kHz)下高频段全部钳位到 kHalfSize-1 呈死寂
    const float hiHz = std::min(kBandHiHz, std::max(kBandLoHz * 2.0f, nyqHz * 0.98f));
    const float loHz = std::min(kBandLoHz, hiHz * 0.5f);
    int prev = 1;
    g_bandBin[0] = 1;
    for (int b = 1; b <= kVizBandCount; b++) {
        const float f = loHz * std::pow(hiHz / loHz,
                                        static_cast<float>(b) / static_cast<float>(kVizBandCount));
        int bin = static_cast<int>(f * static_cast<float>(kFftSize) / safeSr + 0.5f);
        bin = std::max(prev + 1, bin);
        bin = std::min(bin, kHalfSize);
        g_bandBin[b] = bin;
        prev = bin;
    }
}

void syncAudioState() {
    ensureFftTables();
    const uint32_t gen = g_resetGen.load(std::memory_order_acquire);
    if (gen != g_appliedResetGen) {
        g_appliedResetGen = gen;
        const int sr = g_targetSr.load(std::memory_order_relaxed);
        if (sr != g_audioSr) {
            g_audioSr = sr;
            buildBandBins(sr);
        }
        g_winPos = 0;
        g_pending = 0;
        std::memset(g_win, 0, sizeof(g_win));
    }
}

// 就地迭代 radix-2 FFT(输入已按 g_rev 重排)
void runFft() {
    for (int len = 2; len <= kFftSize; len <<= 1) {
        const int half = len >> 1;
        const int step = kFftSize / len;
        for (int i = 0; i < kFftSize; i += len) {
            for (int j = 0; j < half; j++) {
                const int w = j * step;
                const float ur = g_fftRe[i + j];
                const float ui = g_fftIm[i + j];
                const float xr = g_fftRe[i + j + half];
                const float xi = g_fftIm[i + j + half];
                const float vr = xr * g_twRe[w] - xi * g_twIm[w];
                const float vi = xr * g_twIm[w] + xi * g_twRe[w];
                g_fftRe[i + j] = ur + vr;
                g_fftIm[i + j] = ui + vi;
                g_fftRe[i + j + half] = ur - vr;
                g_fftIm[i + j + half] = ui - vi;
            }
        }
    }
}

// 降混一帧并写入环形窗
inline void appendMono(const float *frame, int ch) {
    float m = 0.0f;
    for (int c = 0; c < ch; c++) {
        m += frame[c];
    }
    m /= static_cast<float>(ch > 0 ? ch : 1);
    g_win[g_winPos] = m;
    g_winPos = (g_winPos + 1) % kFftSize;
}

// 一次 FFT:取最近 kFftSize 个样本加窗变换 → 频段能量 → 三槽无锁发布
void processHop() {
    double sumSq = 0.0;
    float peak = 0.0f;
    for (int i = 0; i < kFftSize; i++) {
        const float s = g_win[(g_winPos + i) % kFftSize];
        const float a = s < 0.0f ? -s : s;
        if (a > peak) {
            peak = a;
        }
        sumSq += static_cast<double>(s) * static_cast<double>(s);
        g_fftRe[i] = s * g_hann[i];
        g_fftIm[i] = 0.0f;
    }
    for (int i = 0; i < kFftSize; i++) {
        const int r = g_rev[i];
        if (r > i) {
            std::swap(g_fftRe[i], g_fftRe[r]);
            std::swap(g_fftIm[i], g_fftIm[r]);
        }
    }
    runFft();

    VizSnapshot &snap = g_slots[g_writerSlot];
    for (int b = 0; b < kVizBandCount; b++) {
        const int startBin = std::min(g_bandBin[b], kHalfSize - 1);
        const int endBin = std::min(kHalfSize, std::max(startBin + 1, g_bandBin[b + 1]));
        double energy = 0.0;
        for (int k = startBin; k < endBin; k++) {
            energy += static_cast<double>(g_fftRe[k]) * g_fftRe[k] +
                      static_cast<double>(g_fftIm[k]) * g_fftIm[k];
        }
        const float db = 10.0f * static_cast<float>(std::log10(energy + 1e-12));
        float norm = (db - kNormFloorDb) / kNormRangeDb;
        norm = std::max(0.0f, std::min(1.0f, norm));
        snap.bands[b] = norm;
    }
    const float rms = std::sqrt(static_cast<float>(sumSq / kFftSize));
    snap.rmsDb = 20.0f * std::log10(rms + 1e-9f);
    snap.peak = peak;
    snap.frameId = ++g_frameId;

    const uint32_t prev = g_pubState.exchange(static_cast<uint32_t>(g_writerSlot) | 4u,
                                              std::memory_order_acq_rel);
    g_writerSlot = static_cast<int>(prev & 3u);
}

} // namespace

void vizSetEnabled(bool on) {
    const bool was = g_enabled.exchange(on, std::memory_order_acq_rel);
    if (was != on) {
        // 交由音频线程独占清窗,避免与渲染回调并发写 g_win/g_winPos
        g_resetGen.fetch_add(1, std::memory_order_release);
    }
}

bool vizEnabled() {
    return g_enabled.load(std::memory_order_relaxed);
}

void vizPrepare(int sampleRate, int channels) {
    (void)channels;
    ensureFftTables();
    g_targetSr.store(sampleRate > 0 ? sampleRate : 48000, std::memory_order_relaxed);
    g_resetGen.fetch_add(1, std::memory_order_release);
}

void vizFeedF32(const float *data, size_t frameCount, int channels) {
    if (!g_enabled.load(std::memory_order_acquire) || data == nullptr || frameCount == 0 || channels <= 0) {
        return;
    }
    syncAudioState();
    const int chSum = channels > 8 ? 8 : channels;
    const size_t stride = static_cast<size_t>(channels);
    for (size_t f = 0; f < frameCount; f++) {
        appendMono(data + f * stride, chSum);
        if (++g_pending >= kHopSize) {
            g_pending = 0;
            processHop();
        }
    }
}

void vizFeedInt(const uint8_t *data, size_t frameCount, int channels, OutputFormat fmt) {
    if (!g_enabled.load(std::memory_order_acquire) || data == nullptr || frameCount == 0 || channels <= 0) {
        return;
    }
    syncAudioState();
    const int chSum = channels > 8 ? 8 : channels;
    const size_t bps = fmt == OutputFormat::U8 ? 1u : fmt == OutputFormat::S16LE ? 2u : 4u;
    const size_t frameBytes = static_cast<size_t>(channels) * bps;
    float frame[8];
    for (size_t f = 0; f < frameCount; f++) {
        const uint8_t *p = data + f * frameBytes;
        switch (fmt) {
            case OutputFormat::U8:
                for (int c = 0; c < chSum; c++) {
                    frame[c] = (static_cast<float>(p[c]) - 128.0f) / 128.0f;
                }
                break;
            case OutputFormat::S16LE:
                for (int c = 0; c < chSum; c++) {
                    const int16_t v = static_cast<int16_t>(p[2 * c] | (static_cast<uint16_t>(p[2 * c + 1]) << 8));
                    frame[c] = static_cast<float>(v) / 32768.0f;
                }
                break;
            default: // S32LE
                for (int c = 0; c < chSum; c++) {
                    const int32_t v = static_cast<int32_t>(p[4 * c] | (static_cast<uint32_t>(p[4 * c + 1]) << 8) |
                                                           (static_cast<uint32_t>(p[4 * c + 2]) << 16) |
                                                           (static_cast<uint32_t>(p[4 * c + 3]) << 24));
                    frame[c] = static_cast<float>(static_cast<double>(v) / 2147483648.0);
                }
                break;
        }
        appendMono(frame, chSum);
        if (++g_pending >= kHopSize) {
            g_pending = 0;
            processHop();
        }
    }
}

bool vizPoll(VizSnapshot *out) {
    if (out == nullptr) {
        return false;
    }
    std::lock_guard<std::mutex> lk(g_pollM);
    uint32_t cur = g_pubState.load(std::memory_order_acquire);
    while ((cur & 4u) != 0u) {
        if (g_pubState.compare_exchange_weak(cur, static_cast<uint32_t>(g_readerSlot),
                                             std::memory_order_acq_rel,
                                             std::memory_order_acquire)) {
            g_readerSlot = static_cast<int>(cur & 3u);
            break;
        }
    }
    *out = g_slots[g_readerSlot];
    return out->frameId > 0;
}

} // namespace timbrava
