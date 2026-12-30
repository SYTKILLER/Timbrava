// Timbrava DSP 总链实现(ReplayGain → PEQ → 软限幅)。
//
// [参数发布:三槽轮换 —— “双缓冲 + 无锁切换”的加固版]
// Flick 的做法是双缓冲:UI 线程写影子系数组,atomic 序号交换,音频回调只读。
// 纯双缓冲存在一个已知竞态:若 UI 线程在音频回调尚在读取旧系数组时连续发布
// 两次,第二次会覆写音频线程正在读取的缓冲,音频线程可能读到半新半旧的系数
// (极端情况下滤波器瞬间不稳定)。本实现保留其全部核心思想(固定容量、
// atomic 序号交换、process() 零分配),把槽数升为 3,采用经典三槽轮换:
//   - writer 槽:控制线程独占持有,可随意覆写;
//   - reader 槽:音频线程独占持有,可随意读取;
//   - latest 槽:最近一次发布完成的参数组。
// 任一侧“发布/取用”都通过一次 atomic exchange 把自己持有的槽与 latest 互换。
// 不变式:任一时刻每槽至多被一方持有 ⇒ 音频线程取到的参数组在它下一次取用
// 之前绝不会被控制线程改写,全程无互斥锁。音频线程每次 process 仅做一次
// 原子下标交换(单条 CPU 指令,O(1),非系统调用),对系数数据本身只读。
//
// [处理链] data → RG 线性增益(10^(dB/20))→ PEQ 31×biquad 串联 → 软限幅(≤1.0)
// 全部为逐样本浮点运算;恒等路径逐位直通;状态与系数全部静态存储,零分配。

#include "dsp.h"
#include "decoder.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <vector>

namespace timbrava {

namespace {

// ---------------- 常量 ----------------

constexpr double kPi = 3.14159265358979323846; // RBJ 公式用
// 31 段图示 EQ 常用带宽(约 1/6 倍频程)对应的 Q;仅作 flat 重置时的默认值,
// 0 dB 时 peak 为精确恒等,Q 不影响直通特性。
constexpr float kDefaultPeqQ = 4.318f;
// 低于约 -300 dBFS 视为静音,冲洗 denormal(见 biquadTick)。
constexpr double kDenormalFloor = 1e-30;

// 默认 31 个中心频率:f(i) = 20·800^(i/30),即 20Hz~16kHz 几何均分。
const float *defaultPeqFreqs() {
    static const std::array<float, kPeqBandCount> kFreqs = [] {
        std::array<float, kPeqBandCount> a{};
        for (int i = 0; i < kPeqBandCount; ++i) {
            a[i] = 20.0f * std::pow(800.0f, static_cast<float>(i) /
                                               static_cast<float>(kPeqBandCount - 1));
        }
        return a;
    }();
    return kFreqs.data();
}

// ---------------- 控制线程主配置 ----------------

// 单个 PEQ 频段的“声明”(UI 视角)。系数按当前采样率即时计算,故只存声明,
// 采样率变化后无需 UI 重新下发即可得到正确系数。
struct BandSpec {
    int type = kPeqPeak;
    float freq = 1000.0f;
    float gainDb = 0.0f;
    float q = kDefaultPeqQ;
};

// 控制线程持有的总配置(仅控制线程读写,由 g_configMutex 保护)。
struct DspConfig {
    DspConfig() {
        const float *f = defaultPeqFreqs();
        for (int b = 0; b < kPeqBandCount; ++b) {
            bands[b] = BandSpec{kPeqPeak, f[b], 0.0f, kDefaultPeqQ}; // 默认全 flat
        }
    }

    int sampleRate = 48000;
    int channels = 0; // 0 = 尚未 prepare,process 直接返回
    bool peqEnabled = false;
    bool skipSilence = false;

    BandSpec bands[kPeqBandCount];

    // ReplayGain:存声明值,发布时按 mode 折算线性增益
    float rgTrackGainDb = 0.0f;
    float rgTrackPeak = 0.0f;
    float rgAlbumGainDb = 0.0f;
    float rgAlbumPeak = 0.0f;
    int rgMode = kReplayGainOff;

    // 声道平衡/单声道(0.18.0):声明值,发布时进不可变快照
    float balance = 0.0f; // [-1,1]
    bool mono = false;

    // 状态代次:prepare / PEQ 开关切换时递增,音频线程据此自行清零滤波状态
    // (避免控制线程直接清零与音频线程产生数据竞争)。
    uint32_t stateEpoch = 1;
};

// ---------------- 音频线程参数组(不可变快照) ----------------

constexpr int kCoeffsPerBand = 5; // b0, b1, b2, a1, a2(a0 已归一化)

// 一次发布 = 全链参数的不可变快照。音频线程持有该槽期间内容绝不变更。
struct DspParams {
    DspParams() { // 初始即恒等:全段直通、增益 1,未配置时逐位透明
        for (int b = 0; b < kPeqBandCount; ++b) {
            identity[b] = true;
            coeffs[b][0] = 1.0;
            coeffs[b][1] = coeffs[b][2] = coeffs[b][3] = coeffs[b][4] = 0.0;
        }
    }

    int sampleRate = 48000;
    int channels = 0;
    bool peqEnabled = false;
    bool skipSilence = false;
    bool allIdentity = true; // 31 段全部恒等 → PEQ 整链直通
    uint32_t stateEpoch = 1;
    float rgGain = 1.0f; // 线性增益(= 10^(dB/20);mode==off 时为 1)

    float balance = 0.0f;      // [-1,1]
    bool mono = false;
    bool balanceActive = false; // balance≠0 或 mono → 平衡阶段参与处理

    bool identity[kPeqBandCount] = {};        // 该段是否恒等(可跳过)
    double coeffs[kPeqBandCount][kCoeffsPerBand] = {};
};

// ---------------- RBJ Audio EQ Cookbook 双二阶系数 ----------------

// 公式逐条抄录自:Robert Bristow-Johnson, "Cookbook formulae for audio EQ
// biquad filter coefficients"(Peaking EQ / LowShelf / HighShelf / LPF /
// HPF 各小节),输出按 a0 归一化。全程使用 double 精度计算并保持 double 存储,
// 压低低频(20Hz @ 192kHz) / 高 Q 段的系数量化误差。
// out = {b0, b1, b2, a1, a2};参数越界一律钳位,保证系数有限、滤波器稳定。
void rbjBiquad(const BandSpec &s, int sampleRate, double out[kCoeffsPerBand]) {
    const double fs = (sampleRate >= 8000) ? static_cast<double>(sampleRate) : 48000.0;

    double f0 = static_cast<double>(s.freq);
    if (!(f0 > 0.0)) f0 = 1000.0;          // NaN / 非正防护
    const double nyq = 0.5 * fs;
    if (f0 < 10.0) f0 = 10.0;              // 频率下限
    if (f0 > nyq * 0.98) f0 = nyq * 0.98;  // 上限留 2% 余量,防近奈奎斯特失稳

    double q = static_cast<double>(s.q);
    if (!(q > 0.0)) q = 1.0;               // NaN / 非正防护
    if (q < 0.1) q = 0.1;
    if (q > 24.0) q = 24.0;

    double gainDb = static_cast<double>(s.gainDb);
    if (!(gainDb > -1.0e9 && gainDb < 1.0e9)) gainDb = 0.0; // NaN / Inf 防护
    if (gainDb < -30.0) gainDb = -30.0;    // 防御性钳位(正常 EQ 在 ±18 dB 内)
    if (gainDb > 30.0) gainDb = 30.0;

    // RBJ 公共项:w0 = 2π·f0/Fs;alpha = sin(w0)/(2Q);A = 10^(dBgain/40)
    const double w0 = 2.0 * kPi * f0 / fs;
    const double cosw0 = std::cos(w0);
    const double sinw0 = std::sin(w0);
    const double alpha = sinw0 / (2.0 * q);
    const double A = std::pow(10.0, gainDb / 40.0);

    double b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0;
    switch (s.type) {
    case kPeqPeak: // RBJ: Peaking EQ
        b0 = 1.0 + alpha * A;
        b1 = -2.0 * cosw0;
        b2 = 1.0 - alpha * A;
        a0 = 1.0 + alpha / A;
        a1 = -2.0 * cosw0;
        a2 = 1.0 - alpha / A;
        break;
    case kPeqLowShelf: { // RBJ: LowShelf
        const double sq = std::sqrt(A);
        b0 = A * ((A + 1.0) - (A - 1.0) * cosw0 + 2.0 * sq * alpha);
        b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosw0);
        b2 = A * ((A + 1.0) - (A - 1.0) * cosw0 - 2.0 * sq * alpha);
        a0 = (A + 1.0) + (A - 1.0) * cosw0 + 2.0 * sq * alpha;
        a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosw0);
        a2 = (A + 1.0) + (A - 1.0) * cosw0 - 2.0 * sq * alpha;
        break;
    }
    case kPeqHighShelf: { // RBJ: HighShelf
        const double sq = std::sqrt(A);
        b0 = A * ((A + 1.0) + (A - 1.0) * cosw0 + 2.0 * sq * alpha);
        b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosw0);
        b2 = A * ((A + 1.0) + (A - 1.0) * cosw0 - 2.0 * sq * alpha);
        a0 = (A + 1.0) - (A - 1.0) * cosw0 + 2.0 * sq * alpha;
        a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosw0);
        a2 = (A + 1.0) - (A - 1.0) * cosw0 - 2.0 * sq * alpha;
        break;
    }
    case kPeqLowPass: // RBJ: LPF(12 dB/oct)
        b0 = (1.0 - cosw0) / 2.0;
        b1 = 1.0 - cosw0;
        b2 = (1.0 - cosw0) / 2.0;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosw0;
        a2 = 1.0 - alpha;
        break;
    case kPeqHighPass: // RBJ: HPF(12 dB/oct)
        b0 = (1.0 + cosw0) / 2.0;
        b1 = -(1.0 + cosw0);
        b2 = (1.0 + cosw0) / 2.0;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosw0;
        a2 = 1.0 - alpha;
        break;
    default: // 未知类型:恒等直通(防御)
        out[0] = 1.0;
        out[1] = out[2] = out[3] = out[4] = 0.0;
        return;
    }

    out[0] = b0 / a0;
    out[1] = b1 / a0;
    out[2] = b2 / a0;
    out[3] = a1 / a0;
    out[4] = a2 / a0;
}

// 频段是否恒等(H(z) ≡ 1):b0==1 且分子分母逐项相同。peak/shelf 在 0 dB
// (A==1)时 RBJ 公式分子分母逐项相同,自然满足;LP/HP 永不恒等。
// 据此跳过该段的 biquad 运算,实现逐位直通(bypass 恒等保证)。
inline bool bandIsIdentity(const double c[kCoeffsPerBand]) {
    return c[0] == 1.0 && c[1] == c[3] && c[2] == c[4];
}

// ---------------- ReplayGain ----------------

// 线性增益 = 10^(dB/20);钳位 ±60 dB(正常 ReplayGain 在 ±20 dB 内,纯防御)。
inline float rgLinearGain(float db) {
    if (!(db > -1.0e9f && db < 1.0e9f)) return 1.0f; // NaN / Inf 防护
    if (db < -60.0f) db = -60.0f;
    if (db > 60.0f) db = 60.0f;
    return std::pow(10.0f, db / 20.0f);
}

// ---------------- 软限幅(链尾) ----------------

// 归一化 tanh 软拐点(任务在 tanh / 1.5 次幂之间二选一,选 tanh):
//   |x| ≤ 0.95:线性直通;
//   |x| > 0.95:y = 0.95 + 0.05·tanh((|x|-0.95)/0.05)(按符号展开),渐近上界 1.0。
// 选择理由:
//   1) 线性区逐位直通,未过冲样本零失真 —— HiFi 优先;
//   2) 拐点处 C1 连续(左右斜率均为 1),无斜率突变,压限启动瞬间不引入
//      额外谐波;
//   3) 输出上界严格 1.0 且渐近逼近,永不二次过冲;同为 C1、同拐点宽度时,
//      1.5 次幂曲线对满幅样本削减更大(≈ -0.27 dB @1.0,本方案 ≈ -0.10 dB),
//      对合法满幅素材的透明度略差;
//   4) tanh 仅对 |x| > 0.95 的过冲样本计算,常规信号零额外开销。
// 拐点取 0.95 而非 1.0:C1 连续要求压缩在硬上限前留出过渡带;0.95~1.0 区间
// 的合法满幅样本至多被压低约 0.10 dB,听感不可闻。
inline float softLimit(float x) {
    if (!std::isfinite(x)) return 0.0f;
    constexpr float kKnee = 0.95f;
    const float a = x < 0.0f ? -x : x;
    if (a <= kKnee) return x;
    const float y = kKnee + (1.0f - kKnee) * std::tanh((a - kKnee) / (1.0f - kKnee));
    return x < 0.0f ? -y : y;
}

// ---------------- 每声道滤波状态与双二阶运算 ----------------

// 双二阶状态(Direct Form II Transposed,double 精度):
// 相比 float DF-I,在 20Hz @ 192kHz 高 Q 段具备更优的数值稳定性与信噪比。
struct BiquadState {
    double s1 = 0.0, s2 = 0.0;
};

// DF-II Transposed 双二阶差分方程:
//   y[n] = b0·x[n] + s1
//   s1   = b1·x[n] - a1·y[n] + s2
//   s2   = b2·x[n] - a2·y[n]
// 附带 NaN/Inf 自愈清洗(异常状态自动清零防止污染整曲)与 denormal 冲洗。
inline float biquadTick(float x, const double *c, BiquadState &st) {
    const double xd = std::isfinite(x) ? static_cast<double>(x) : 0.0;
    const double y = c[0] * xd + st.s1;
    const double nextS1 = c[1] * xd - c[3] * y + st.s2;
    const double nextS2 = c[2] * xd - c[4] * y;
    if (!std::isfinite(y) || !std::isfinite(nextS1) || !std::isfinite(nextS2)) {
        st.s1 = 0.0;
        st.s2 = 0.0;
        return 0.0f;
    }
    st.s1 = (nextS1 > kDenormalFloor || nextS1 < -kDenormalFloor) ? nextS1 : 0.0;
    st.s2 = (nextS2 > kDenormalFloor || nextS2 < -kDenormalFloor) ? nextS2 : 0.0;
    if (y > kDenormalFloor || y < -kDenormalFloor) {
        return static_cast<float>(y);
    }
    return 0.0f;
}

// 单声道 PEQ 串联:恒等段跳过(逐位直通),其余段依序级联。
// 每声道独立状态(sts 指向该声道自己的 31 段状态),互不串扰。
inline float peqChain(float x, BiquadState *sts, const DspParams &p) {
    for (int b = 0; b < kPeqBandCount; ++b) {
        if (p.identity[b]) continue;
        x = biquadTick(x, p.coeffs[b], sts[b]);
    }
    return x;
}

// ---------------- 全局状态 ----------------

DspConfig g_config;       // 控制线程主配置
std::mutex g_configMutex; // 仅控制线程竞争(序列化多个 setter),音频线程绝不触碰

DspParams g_slots[3];             // 参数三槽(见文件头“三槽轮换”说明)
std::atomic<int> g_latestSlot{0}; // latest 槽下标(两侧 exchange)
unsigned g_writerSlot = 1;        // 控制线程独占
unsigned g_readerSlot = 2;        // 音频线程独占

BiquadState g_state[kDspMaxChannels][kPeqBandCount]; // 每声道状态,音频线程独占
uint32_t g_lastEpoch = 0;                            // 音频线程已应用的状态代次

// 跳过静音门(仅音频线程访问,无需同步)
float g_gateGain = 1.0f;     // 当前门增益(0~1,渐变)
int64_t g_silenceRun = 0;    // 连续静音帧计数
constexpr float kGateThresh = 0.0031623f; // -50 dBFS

// 门控一帧:整帧峰值判定 → 渐变增益。进入静音 500ms 保持后 250ms 渐降为 0,
// 信号恢复 60ms 渐回 1。
inline void gateTick(float *frame, int ch, int sampleRate) {
    float peak = 0.0f;
    for (int c = 0; c < ch; ++c) {
        const float a = frame[c] < 0.0f ? -frame[c] : frame[c];
        if (a > peak) peak = a;
    }
    if (peak < kGateThresh) {
        ++g_silenceRun;
    } else {
        g_silenceRun = 0;
    }
    const double sr = sampleRate > 0 ? static_cast<double>(sampleRate) : 48000.0;
    const int64_t hold = static_cast<int64_t>(0.5 * sr);
    const float target = (g_silenceRun > hold) ? 0.0f : 1.0f;
    const float step = 1.0f / static_cast<float>(target == 0.0f ? 0.25 * sr : 0.06 * sr);
    if (g_gateGain > target) {
        g_gateGain = (g_gateGain - step > target) ? g_gateGain - step : target;
    } else if (g_gateGain < target) {
        g_gateGain = (g_gateGain + step < target) ? g_gateGain + step : target;
    }
    if (g_gateGain < 1.0f) {
        for (int c = 0; c < ch; ++c) {
            frame[c] *= g_gateGain;
        }
    }
}

// 由控制线程配置构建不可变参数快照(仅控制线程调用,系数计算集中在此)。
DspParams buildParams(const DspConfig &cfg) {
    DspParams p;
    p.sampleRate = cfg.sampleRate;
    p.channels = cfg.channels;
    p.peqEnabled = cfg.peqEnabled;
    p.skipSilence = cfg.skipSilence;
    p.stateEpoch = cfg.stateEpoch;
    p.rgGain = (cfg.rgMode == kReplayGainTrack) ? rgLinearGain(cfg.rgTrackGainDb)
               : (cfg.rgMode == kReplayGainAlbum) ? rgLinearGain(cfg.rgAlbumGainDb)
                                                  : 1.0f;
    p.balance = cfg.balance;
    p.mono = cfg.mono;
    p.balanceActive = cfg.mono || cfg.balance > 0.001f || cfg.balance < -0.001f;

    bool all = true;
    for (int b = 0; b < kPeqBandCount; ++b) {
        double c[kCoeffsPerBand];
        rbjBiquad(cfg.bands[b], cfg.sampleRate, c);
        bool finite = true;
        for (int k = 0; k < kCoeffsPerBand; ++k) {
            finite = finite && std::isfinite(c[k]);
        }
        if (!finite) { // 极端参数兜底:恒等,保证音频线程永不发散
            c[0] = 1.0;
            c[1] = c[2] = c[3] = c[4] = 0.0;
        }
        for (int k = 0; k < kCoeffsPerBand; ++k) {
            p.coeffs[b][k] = c[k];
        }
        p.identity[b] = bandIsIdentity(c);
        all = all && p.identity[b];
    }
    p.allIdentity = all;
    return p;
}

// 发布:把当前配置写入 writer 槽并原子交换为 latest(持有 g_configMutex 时调用)。
void publishParams() {
    g_slots[g_writerSlot] = buildParams(g_config);
    const int prev = g_latestSlot.exchange(static_cast<int>(g_writerSlot),
                                           std::memory_order_acq_rel);
    g_writerSlot = static_cast<unsigned>(prev); // 旧 latest 归还为下一写槽
}

// 取用:音频线程用自己的 reader 槽换出最新完成的参数组(无锁,唯一原子操作)。
// 交换后旧 reader 槽经 latest 交还控制线程复用,因此本组参数在下次取用前
// 不会被改写(不变式见文件头)。
inline const DspParams *acquireParams() {
    const int fresh = g_latestSlot.exchange(static_cast<int>(g_readerSlot),
                                            std::memory_order_acq_rel);
    g_readerSlot = static_cast<unsigned>(fresh);
    return &g_slots[fresh];
}

} // namespace

// ---------------- 公开 API ----------------

void dspPrepare(int sampleRate, int channels) {
    std::lock_guard<std::mutex> lk(g_configMutex);
    int sr = sampleRate;
    if (sr < 8000) sr = 8000;      // 防御性钳位
    if (sr > 768000) sr = 768000;
    int ch = channels;
    if (ch < 1) ch = 1;
    if (ch > kDspMaxChannels) ch = kDspMaxChannels;
    g_config.sampleRate = sr;
    g_config.channels = ch;
    ++g_config.stateEpoch; // 推进状态代次 → 音频线程自行清零滤波状态
    publishParams();       // 按新采样率重算全部系数(已设置的频段 / RG 保留)
}

void dspProcessInterleavedF32(float *data, size_t frameCount) {
    if (data == nullptr || frameCount == 0) return;
    const DspParams &p = *acquireParams();

    // 状态代次变化(prepare / PEQ 或跳过静音开关)→ 由音频线程自行清零,避免跨线程竞争
    if (p.stateEpoch != g_lastEpoch) {
        for (int c = 0; c < kDspMaxChannels; ++c) {
            for (int b = 0; b < kPeqBandCount; ++b) {
                g_state[c][b] = BiquadState{};
            }
        }
        g_gateGain = 1.0f;
        g_silenceRun = 0;
        g_lastEpoch = p.stateEpoch;
    }
    if (!p.skipSilence) {
        g_gateGain = 1.0f;
        g_silenceRun = 0;
    }

    const int ch = p.channels;
    if (ch <= 0) return; // 尚未 prepare

    const bool rgOn = (p.rgGain != 1.0f);
    const bool peqOn = (p.peqEnabled && !p.allIdentity);
    if (!rgOn && !peqOn && !p.skipSilence && !p.balanceActive) {
        return; // DSP 全关:逐位直通(恒等保证)
    }

    for (size_t f = 0; f < frameCount; ++f) {
        float *frame = data + f * static_cast<size_t>(ch);
        // 逐声道先出 RG/PEQ 结果(平衡/单声道需要全声道值后置),再统一限幅
        float vals[kDspMaxChannels];
        for (int c = 0; c < ch; ++c) {
            float x = frame[c];
            if (rgOn) {
                x *= p.rgGain; // RG:线性增益 = 10^(dB/20)(控制线程预算)
            }
            if (peqOn) {
                x = peqChain(x, g_state[c], p); // PEQ:31 段 biquad 串联
            }
            vals[c] = x;
        }
        if (p.balanceActive && ch >= 2) {
            if (p.mono) {
                // 单声道合并:左右取均值(>2 声道仅混前两声道,罕见格式保守处理)
                const float m = (vals[0] + vals[1]) * 0.5f;
                vals[0] = m;
                vals[1] = m;
            }
            if (p.balance > 0.0f) {
                vals[1] *= (1.0f - p.balance); // 偏右:衰减右声道
            } else if (p.balance < 0.0f) {
                vals[0] *= (1.0f + p.balance); // 偏左:衰减左声道
            }
        }
        for (int c = 0; c < ch; ++c) {
            frame[c] = softLimit(vals[c]); // 软限幅:兜住 RG / PEQ / 平衡 造成的 >1.0 过冲
        }
        if (p.skipSilence) {
            gateTick(frame, ch, p.sampleRate);
        }
    }
}

void dspSetPeqBand(int index, int type, float freq, float gainDb, float q) {
    std::lock_guard<std::mutex> lk(g_configMutex);
    if (index == kPeqResetAllIndex) {
        const float *f = defaultPeqFreqs();
        for (int b = 0; b < kPeqBandCount; ++b) {
            g_config.bands[b] = BandSpec{kPeqPeak, f[b], 0.0f, kDefaultPeqQ};
        }
    } else if (index >= 0 && index < kPeqBandCount) {
        BandSpec s;
        s.type = (type >= kPeqPeak && type <= kPeqHighPass) ? type : kPeqPeak;
        s.freq = freq;
        s.gainDb = gainDb;
        s.q = q;
        g_config.bands[index] = s;
    } else {
        return; // 非法 index:静默忽略
    }
    publishParams();
}

void dspSetPeqEnabled(bool enabled) {
    std::lock_guard<std::mutex> lk(g_configMutex);
    if (g_config.peqEnabled != enabled) {
        g_config.peqEnabled = enabled;
        // 开关切换重置滤波状态,避免旧状态残留导致再开启瞬间的爆音
        ++g_config.stateEpoch;
    }
    publishParams();
}

void dspSetSkipSilence(bool enabled) {
    std::lock_guard<std::mutex> lk(g_configMutex);
    if (g_config.skipSilence != enabled) {
        g_config.skipSilence = enabled;
        ++g_config.stateEpoch; // 由音频线程独占复位 g_gateGain / g_silenceRun,消除数据竞争
    }
    publishParams();
}

void dspSetReplayGain(float trackGainDb, float trackPeak, float albumGainDb,
                      float albumPeak, int mode) {
    std::lock_guard<std::mutex> lk(g_configMutex);
    g_config.rgTrackGainDb = trackGainDb;
    g_config.rgTrackPeak = trackPeak;     // 峰值供上层显示 / 防削波预判;
    g_config.rgAlbumGainDb = albumGainDb; // DSP 端按规范直接应用增益,
    g_config.rgAlbumPeak = albumPeak;     // 超限样本由链尾软压限兜底
    g_config.rgMode = (mode == kReplayGainTrack || mode == kReplayGainAlbum)
                          ? mode
                          : kReplayGainOff;
    publishParams();
}

void dspSetBalance(float balance, bool mono) {
    std::lock_guard<std::mutex> lk(g_configMutex);
    float b = balance;
    if (!(b > -1.0e9f && b < 1.0e9f)) b = 0.0f; // NaN / Inf 防护
    if (b > 1.0f) b = 1.0f;
    if (b < -1.0f) b = -1.0f;
    g_config.balance = b;
    g_config.mono = mono;
    publishParams();
}

const float *dspPeqDefaultFreqs() {
    return defaultPeqFreqs();
}

// ---------------- 全曲响度分析(ReplayGain 扫描器) ----------------
// P2 近似:未加等响(Y1988)权重,直接对 50ms 块取 RMS;增益公式
// gain_dB = -18 - p95RMS_dB(ReplayGain 2.0 参考 -18 LUFS 的简化)。

namespace {
constexpr size_t kAnaBlockFrames = 2400; // 50ms @48k;其他采样率按时间折算
std::mutex g_anaMutex;
DspAnalyzer g_legacyAnalyzer;
} // namespace

void DspAnalyzer::reset() {
    blockDb_.clear();
    carry_.clear();
    sumSq_ = 0.0;
    count_ = 0;
    peak_ = 0.0f;
}

void DspAnalyzer::addBlock(const float *data, size_t frameCount, int channels) {
    if (data == nullptr || frameCount == 0 || channels <= 0) {
        return;
    }
    const size_t total = frameCount * static_cast<size_t>(channels);
    for (size_t i = 0; i < total; ++i) {
        const float a = data[i] < 0.0f ? -data[i] : data[i];
        if (a > peak_) {
            peak_ = a;
        }
        sumSq_ += static_cast<double>(data[i]) * static_cast<double>(data[i]);
    }
    count_ += total;

    carry_.insert(carry_.end(), data, data + total);
    const size_t framesInCarry = carry_.size() / static_cast<size_t>(channels);
    const size_t blockFrames = kAnaBlockFrames;
    size_t offset = 0;
    while (framesInCarry - offset >= blockFrames) {
        double sum = 0.0;
        const size_t n = blockFrames * static_cast<size_t>(channels);
        for (size_t i = 0; i < n; ++i) {
            const double s = static_cast<double>(carry_[offset * static_cast<size_t>(channels) + i]);
            sum += s * s;
        }
        const double rms = std::sqrt(sum / static_cast<double>(n));
        blockDb_.push_back(static_cast<float>(20.0 * std::log10(rms > 1e-9 ? rms : 1e-9)));
        offset += blockFrames;
    }
    if (offset > 0) {
        carry_.erase(carry_.begin(),
                     carry_.begin() + static_cast<long>(offset * static_cast<size_t>(channels)));
    }
}

void DspAnalyzer::finish(float *outRmsDb, float *outPeak) const {
    if (outRmsDb == nullptr || outPeak == nullptr) {
        return;
    }
    *outPeak = peak_;
    if (blockDb_.empty()) {
        *outRmsDb = -90.0f;
        return;
    }
    std::vector<float> sorted = blockDb_;
    std::sort(sorted.begin(), sorted.end());
    const size_t idx = static_cast<size_t>(0.95 * static_cast<double>(sorted.size() - 1));
    *outRmsDb = sorted[idx];
}

void dspAnalyzeReset() {
    std::lock_guard<std::mutex> lk(g_anaMutex);
    g_legacyAnalyzer.reset();
}

void dspAnalyzeBlock(const float *data, size_t frameCount, int channels) {
    std::lock_guard<std::mutex> lk(g_anaMutex);
    g_legacyAnalyzer.addBlock(data, frameCount, channels);
}

void dspAnalyzeFinish(float *outRmsDb, float *outPeak) {
    std::lock_guard<std::mutex> lk(g_anaMutex);
    g_legacyAnalyzer.finish(outRmsDb, outPeak);
}


// ---- 整型源格式 → 交错 F32(渲染回调内使用;dr_flac S32 为左对齐 24bit) ----
// U8(无符号)→[-1,1);S16→/32768;S32→/2147483648
void convertToInterleavedF32(const uint8_t *src, size_t byteCount, OutputFormat fmt, float *dst)
{
    switch (fmt) {
        case OutputFormat::U8: {
            const size_t n = byteCount;
            for (size_t i = 0; i < n; i++) {
                dst[i] = (static_cast<float>(src[i]) - 128.0f) / 128.0f;
            }
            break;
        }
        case OutputFormat::S16LE: {
            const size_t n = byteCount / 2;
            for (size_t i = 0; i < n; i++) {
                const int16_t v = static_cast<int16_t>(src[2 * i] | (static_cast<uint16_t>(src[2 * i + 1]) << 8));
                dst[i] = static_cast<float>(v) / 32768.0f;
            }
            break;
        }
        case OutputFormat::S32LE: {
            const size_t n = byteCount / 4;
            for (size_t i = 0; i < n; i++) {
                const int32_t v = static_cast<int32_t>(src[4 * i] | (static_cast<uint32_t>(src[4 * i + 1]) << 8) |
                                                       (static_cast<uint32_t>(src[4 * i + 2]) << 16) |
                                                       (static_cast<uint32_t>(src[4 * i + 3]) << 24));
                dst[i] = static_cast<float>(static_cast<double>(v) / 2147483648.0);
            }
            break;
        }
        case OutputFormat::F32LE:
            std::memcpy(dst, src, byteCount);
            break;
        default:
            break;
    }
}

} // namespace timbrava
