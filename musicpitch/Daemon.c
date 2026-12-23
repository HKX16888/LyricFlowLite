// MusicPitchDaemon 0.4.0 —— 只注入系统音频服务进程（audiomxd / mediaserverd）
//
// 重要安全约束（0.3.0 黑屏事故的教训）：
//   * 这是纯 C 源码：不 import / 不链接 Foundation、UIKit、QuartzCore、Objective-C
//     运行时，没有任何 @interface / NSString / dispatch block。守护进程只加载
//     AudioToolbox + 本文件代码，绝不把 UIKit 带进 audiomxd / mediaserverd。
//   * 启动时什么都不 hook：只在 notify 线程等待音调值。只有用户把音调调到非 0
//     时才在后台线程安装 AudioUnitRender 钩子；音调为 0 时钩子（如果已装）
//     只做一次原子读就直接调用原函数，逐字节旁路。
//   * notifyd 状态在重启后归零；本版用全新的键 com.hkx.musicpitch.pitch.v4，
//     安装后默认就是 0，所以首次启动守护进程完全处于“无钩子”状态。
//   * 渲染线程：纯整数/浮点 C 运算，无 ObjC、无 malloc、无阻塞锁、无日志
//     （仅每个新 AudioUnit 首次探测时写一行诊断日志，最多 12 行）。
//   * 只处理最外层 AudioUnitRender（pthread key 记嵌套深度）的输出总线 0，
//     float32 1~2 声道，其它格式/嵌套渲染/麦克风总线一律原样旁路；
//     缓冲区全部校验长度，输出做有限值检查。
//
// 变调：纯 C WSOLA 实时变调（-12 ~ +12 半音，变调不变速，固定约 64ms 延迟 @48k）。

#include <AudioToolbox/AudioToolbox.h>
#include <substrate.h>
#include <notify.h>
#include <pthread.h>
#include <math.h>
#include <stdint.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdlib.h>
#include <errno.h>

static const char *const kMPNotifyName = "com.hkx.musicpitch.pitch.v4";
#define MP_MIN_SEMI (-12)
#define MP_MAX_SEMI (12)

static const char *gMPProcName = "";

// ============================================================================
//                         纯 C 日志（非热路径）
// ============================================================================

static int gMPLogFd = -1;
static int gMPLogLines = 0;

static void MPLogOpen(void) {
    const char *cands[2] = { "/var/mobile/Library/Caches/MusicPitch.log",
                             "/tmp/MusicPitch.log" };
    for (int i = 0; i < 2; i++) {
        int fd = open(cands[i], O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
        if (fd >= 0) {
            gMPLogFd = fd;
            return;
        }
    }
}

static void MPLogC(const char *fmt, ...) {
    if (gMPLogFd < 0 || gMPLogLines >= 400) return;
    char buf[320];
    int n = snprintf(buf, sizeof(buf), "[%s] ", gMPProcName);
    if (n < 0) return;
    if (n > (int)sizeof(buf) - 2) n = (int)sizeof(buf) - 2;
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(buf + n, sizeof(buf) - (size_t)n - 1, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += m;
    if (n > (int)sizeof(buf) - 2) n = (int)sizeof(buf) - 2;
    buf[n++] = '\n';
    if (write(gMPLogFd, buf, (size_t)n) < 0) {
        // 忽略（磁盘满 / 沙盒变化）
    }
    gMPLogLines++;
}

// ============================================================================
//                           Real-time WSOLA 变调
// ============================================================================
//
// 输出帧 n 放在输出位置 base = n*HOP（帧长 W=1024，50% 重叠，周期 Hann 窗）；
// 该帧从输入位置 anchor 开始以步长 r = 2^(cents/1200) 读取 W 个采样（线性插值）：
//     y[k] = x(anchor + r*k)
// 锚点围绕 ideal + (r-1)*HOP 在 ±DELTA 内用归一化互相关找与上一帧最连贯的位置。
// 输入输出采样数一一对应 → 只变音高不变速度；固定引入 L=3072 采样延迟。

#define MPS_W 1024
#define MPS_HOP 512
#define MPS_DELTA 192
#define MPS_CORR 64
#define MPS_RING 8192
#define MPS_RING_MASK (MPS_RING - 1)
#define MPS_ACC 16384
#define MPS_ACC_MASK (MPS_ACC - 1)
#define MPS_LATENCY 3072
#define MPS_MAX_FRAMES 4096
#define MPS_MAX_STREAMS 6

static float gMPSWin[MPS_W];
static int gMPSWinReady = 0;

typedef struct {
    int channels;        // 1 / 2
    int interleaved;     // 1 = 单 buffer 交织；0 = 每声道一个 buffer（planar）
    int active;
    int havePrev;
    int busy;
    int gen;             // 音调代次：变化时重置状态
    float ratio;
    int64_t lastAnchor;
    int64_t inPos;
    int64_t outPos;
    uint64_t nextFrame;
    float in[2][MPS_RING];
    float acc[2][MPS_ACC];
} MPSStream;

typedef struct {
    uintptr_t key;       // 0 空，1 认领中，否则 AudioUnit 指针
    int state;           // 0 未探测，1 探测中，2 有效，-1 不支持
    int channels;
    int interleaved;
    MPSStream dsp;
} MPStream;

static MPStream gMPStreams[MPS_MAX_STREAMS];

static void MPSInitWin(void) {
    if (gMPSWinReady) return;
    for (int k = 0; k < MPS_W; k++) {
        gMPSWin[k] = 0.5f * (1.0f - cosf(6.283185307179586f * (float)k / (float)MPS_W));
    }
    gMPSWinReady = 1;
}

// 只清累加缓冲与游标，不清输入环形缓冲（inPos=0 后旧数据不会被读到）
static void MPSReset(MPSStream *s) {
    memset(s->acc, 0, sizeof(s->acc));
    s->inPos = 0;
    s->outPos = 0;
    s->nextFrame = 0;
    s->lastAnchor = 0;
    s->havePrev = 0;
}

static inline float MPSRead(const MPSStream *s, int ch, double pos, int64_t inPos) {
    if (!(pos >= 0.0)) return 0.0f;      // 负数 / NaN
    if (pos >= (double)inPos) return 0.0f;
    int64_t i = (int64_t)pos;
    if (i >= inPos) return 0.0f;
    double frac = pos - (double)i;
    float a = s->in[ch][(uint32_t)i & MPS_RING_MASK];
    float b = 0.0f;
    if (i + 1 < inPos) b = s->in[ch][(uint32_t)(i + 1) & MPS_RING_MASK];
    return a + (float)((double)(b - a) * frac);
}

static void MPSSynthFrame(MPSStream *s, int64_t inPos) {
    int64_t base = (int64_t)s->nextFrame * MPS_HOP;
    int64_t ideal = base - MPS_LATENCY;
    double r = (double)s->ratio;
    int64_t anchor = ideal;

    int64_t center = ideal + (int64_t)llround((r - 1.0) * (double)MPS_HOP);
    if (s->havePrev) {
        int64_t prev = s->lastAnchor;
        float bestScore = -1.0f;
        int bestLam = 0;
        for (int lam = -MPS_DELTA; lam <= MPS_DELTA; lam++) {
            int64_t a = center + lam;
            double corr = 0.0, energy = 0.0;
            double pT = (double)prev + r * (double)MPS_HOP;
            double pC = (double)a;
            for (int k = 0; k < MPS_CORR; k++) {
                float t = MPSRead(s, 0, pT, inPos);
                float c = MPSRead(s, 0, pC, inPos);
                corr += (double)t * (double)c;
                energy += (double)c * (double)c;
                pT += r;
                pC += r;
            }
            float score = (float)((corr * corr) / (energy + 1e-9));
            if (score > bestScore) {
                bestScore = score;
                bestLam = lam;
            }
        }
        anchor = center + bestLam;
    }
    s->lastAnchor = anchor;
    s->havePrev = 1;

    int ch = s->channels;
    for (int k = 0; k < MPS_W; k++) {
        float w = gMPSWin[k];
        double pos = (double)anchor + r * (double)k;
        uint32_t oi = ((uint32_t)base + (uint32_t)k) & MPS_ACC_MASK;
        s->acc[0][oi] += MPSRead(s, 0, pos, inPos) * w;
        if (ch == 2) {
            s->acc[1][oi] += MPSRead(s, 1, pos, inPos) * w;
        }
    }
    s->nextFrame++;
}

// 只做衰减/防爆音保护：NaN/Inf → 0，绝对值超过 4 的异常值钳制
static inline float MPSanitize(float v) {
    if (!isfinite(v)) return 0.0f;
    if (v > 4.0f) return 4.0f;
    if (v < -4.0f) return -4.0f;
    return v;
}

static void MPSRender(MPStream *st, AudioBufferList *io, uint32_t frames,
                      int channels, int interleaved, int cents, int gen) {
    if (!gMPSWinReady || !io || frames == 0 || frames > MPS_MAX_FRAMES) return;
    if (channels < 1 || channels > 2) return;

    MPSStream *s = &st->dsp;
    if (__atomic_exchange_n(&s->busy, 1, __ATOMIC_ACQUIRE)) return;

    // ---- 校验 ioData 布局是否与格式一致 ----
    float *p0 = NULL, *p1 = NULL;
    if (interleaved || channels == 1) {
        if (io->mNumberBuffers >= 1) {
            AudioBuffer *b = &io->mBuffers[0];
            UInt32 need = frames * (UInt32)(sizeof(float) * (UInt32)channels);
            if (b->mData && b->mDataByteSize >= need) {
                p0 = (float *)b->mData;
            }
        }
    } else {
        if (io->mNumberBuffers >= 2) {
            AudioBuffer *b0 = &io->mBuffers[0];
            AudioBuffer *b1 = &io->mBuffers[1];
            UInt32 need = frames * (UInt32)sizeof(float);
            if (b0->mData && b1->mData &&
                b0->mDataByteSize >= need && b1->mDataByteSize >= need) {
                p0 = (float *)b0->mData;
                p1 = (float *)b1->mData;
            }
        }
    }
    if (!p0) goto done;

    if (s->channels != channels || s->interleaved != interleaved ||
        s->gen != gen || !s->active) {
        s->channels = channels;
        s->interleaved = interleaved;
        s->gen = gen;
        MPSReset(s);
        s->active = 1;
    }
    s->ratio = exp2f((float)cents / 1200.0f);

    // ---- 1) 写入本块输入到环形缓冲 ----
    {
        int64_t ip = s->inPos;
        if (interleaved) {
            if (channels == 2) {
                for (uint32_t i = 0; i < frames; i++) {
                    uint32_t idx = (uint32_t)(ip + (int64_t)i) & MPS_RING_MASK;
                    s->in[0][idx] = p0[i * 2];
                    s->in[1][idx] = p0[i * 2 + 1];
                }
            } else {
                for (uint32_t i = 0; i < frames; i++) {
                    float v = p0[i];
                    uint32_t idx = (uint32_t)(ip + (int64_t)i) & MPS_RING_MASK;
                    s->in[0][idx] = v;
                    s->in[1][idx] = v;
                }
            }
        } else {
            const float *r = (channels == 2) ? p1 : p0;
            for (uint32_t i = 0; i < frames; i++) {
                uint32_t idx = (uint32_t)(ip + (int64_t)i) & MPS_RING_MASK;
                s->in[0][idx] = p0[i];
                s->in[1][idx] = r[i];
            }
        }
        s->inPos += (int64_t)frames;
    }

    const int64_t inPos = s->inPos;
    const double r = (double)s->ratio;

    // ---- 2) 生成所有输入已就绪的输出帧（有界循环） ----
    for (int guard = 0; guard < 64; guard++) {
        int64_t base = (int64_t)s->nextFrame * MPS_HOP;
        int64_t ideal = base - MPS_LATENCY;
        double maxNeed = (double)ideal + (r - 1.0) * (double)MPS_HOP +
                         (double)MPS_DELTA + r * (double)MPS_W + 4.0;
        if (maxNeed > (double)inPos) break;
        MPSSynthFrame(s, inPos);
    }

    // ---- 3) 输出 frames 个采样（重叠相加完成，取出并清零） ----
    if (interleaved || channels == 1) {
        if (channels == 2) {
            for (uint32_t i = 0; i < frames; i++) {
                uint32_t ai = (uint32_t)s->outPos & MPS_ACC_MASK;
                float l = s->acc[0][ai];
                float rr = s->acc[1][ai];
                s->acc[0][ai] = 0.0f;
                s->acc[1][ai] = 0.0f;
                s->outPos++;
                p0[i * 2] = MPSanitize(l);
                p0[i * 2 + 1] = MPSanitize(rr);
            }
        } else {
            for (uint32_t i = 0; i < frames; i++) {
                uint32_t ai = (uint32_t)s->outPos & MPS_ACC_MASK;
                float l = s->acc[0][ai];
                s->acc[0][ai] = 0.0f;
                s->acc[1][ai] = 0.0f;
                s->outPos++;
                p0[i] = MPSanitize(l);
            }
        }
    } else {
        float *dl = p0;
        float *dr = (channels == 2) ? p1 : p0;
        for (uint32_t i = 0; i < frames; i++) {
            uint32_t ai = (uint32_t)s->outPos & MPS_ACC_MASK;
            float l = s->acc[0][ai];
            float rr = s->acc[1][ai];
            s->acc[0][ai] = 0.0f;
            s->acc[1][ai] = 0.0f;
            s->outPos++;
            dl[i] = MPSanitize(l);
            if (channels == 2) dr[i] = MPSanitize(rr);
        }
    }

done:
    __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE);
}

// ============================================================================
//                    AudioUnit 流注册与格式探测（每个 unit 一次）
// ============================================================================

static MPStream *MPStreamFor(uintptr_t key) {
    if (!key) return NULL;
    int empty = -1;
    for (int i = 0; i < MPS_MAX_STREAMS; i++) {
        uintptr_t k = __atomic_load_n(&gMPStreams[i].key, __ATOMIC_ACQUIRE);
        if (k == key) return &gMPStreams[i];
        if (k == 0 && empty < 0) empty = i;
    }
    if (empty < 0) return NULL;
    uintptr_t expect = 0;
    if (!__atomic_compare_exchange_n(&gMPStreams[empty].key, &expect, (uintptr_t)1,
                                     0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
        if (expect == key) return &gMPStreams[empty];
        return NULL;
    }
    gMPStreams[empty].state = 0;
    gMPStreams[empty].channels = 0;
    gMPStreams[empty].interleaved = 0;
    __atomic_store_n(&gMPStreams[empty].key, key, __ATOMIC_RELEASE);
    return &gMPStreams[empty];
}

// 返回 1 表示支持处理，0 表示不支持/正在被他线程探测
static int MPDescribe(MPStream *st, AudioUnit unit) {
    if (__atomic_exchange_n(&st->state, 1, __ATOMIC_ACQ_REL) != 0) return 0;

    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    UInt32 fsz = sizeof(f);
    OSStatus err = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                        kAudioUnitScope_Output, 0, &f, &fsz);
    int valid = 0, ch = 0, inter = 0;
    if (err == noErr && fsz == sizeof(f) &&
        f.mFormatID == kAudioFormatLinearPCM &&
        (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
        f.mBitsPerChannel == 32 &&
        f.mChannelsPerFrame >= 1 && f.mChannelsPerFrame <= 2 &&
        f.mSampleRate >= 8000.0 && f.mSampleRate <= 192000.0) {
        ch = (int)f.mChannelsPerFrame;
        inter = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 0 : 1;
        UInt32 expect = inter ? (UInt32)(ch * 4) : 4u;
        if (f.mBytesPerFrame == expect) valid = 1;
    }

    // 先置字段，再以 release 发布 state，读端 acquire 后可见；
    // DSP 状态由 MPSRender 在发现 channels/interleaved 变化时自行重置
    st->channels = ch;
    st->interleaved = inter;
    __atomic_store_n(&st->state, valid ? 2 : -1, __ATOMIC_RELEASE);

    if (gMPLogLines < 12) {
        MPLogC("unit %p sr=%.0f ch=%d noninterleaved=%d valid=%d st=%d flags=0x%x",
               (void *)(uintptr_t)unit, f.mSampleRate, (int)f.mChannelsPerFrame,
               (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : 0,
               valid, (int)err, (unsigned)f.mFormatFlags);
    }
    return valid;
}

static void MPInvalidate(AudioUnit unit) {
    uintptr_t key = (uintptr_t)unit;
    if (!key) return;
    for (int i = 0; i < MPS_MAX_STREAMS; i++) {
        if (__atomic_load_n(&gMPStreams[i].key, __ATOMIC_ACQUIRE) == key) {
            __atomic_store_n(&gMPStreams[i].state, 0, __ATOMIC_RELEASE);
        }
    }
}

// ============================================================================
//                        AudioUnit 钩子（按需安装）
// ============================================================================

static OSStatus (*gMPOrigAudioUnitRender)(AudioUnit unit,
                                          AudioUnitRenderActionFlags *ioActionFlags,
                                          const AudioTimeStamp *inTimeStamp,
                                          UInt32 inOutputBusNumber,
                                          UInt32 inNumberFrames,
                                          AudioBufferList *ioData) = NULL;
static OSStatus (*gMPOrigAudioUnitInitialize)(AudioUnit unit) = NULL;
static OSStatus (*gMPOrigAudioUnitSetProperty)(AudioUnit unit, AudioUnitPropertyID inID,
                                               AudioUnitScope inScope, AudioUnitElement inElement,
                                               const void *inData, UInt32 inDataSize) = NULL;
static OSStatus (*gMPOrigAudioComponentInstanceDispose)(AudioComponentInstance inst) = NULL;

static pthread_key_t gMPDepthKey;
static int gMPDepthKeyReady = 0;
static int gMPHooksInstalled = 0;

static int gMPDesiredCents = 0;
static int gMPCentsGen = 0;

static OSStatus MPAudioUnitRenderHook(AudioUnit unit,
                                      AudioUnitRenderActionFlags *ioActionFlags,
                                      const AudioTimeStamp *inTimeStamp,
                                      UInt32 inOutputBusNumber,
                                      UInt32 inNumberFrames,
                                      AudioBufferList *ioData) {
    int cents = __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE);
    // 原调 / 非输出总线 / 参数异常：直接旁路，不做任何额外工作
    if (cents == 0 || !unit || !ioData || inOutputBusNumber != 0 ||
        inNumberFrames == 0 || inNumberFrames > MPS_MAX_FRAMES) {
        return gMPOrigAudioUnitRender(unit, ioActionFlags, inTimeStamp,
                                      inOutputBusNumber, inNumberFrames, ioData);
    }

    int depth = 0;
    if (gMPDepthKeyReady) {
        depth = (int)(intptr_t)pthread_getspecific(gMPDepthKey);
        pthread_setspecific(gMPDepthKey, (void *)(intptr_t)(depth + 1));
    }

    MPStream *st = (depth == 0) ? MPStreamFor((uintptr_t)unit) : NULL;
    int state = -1;
    if (st) {
        state = __atomic_load_n(&st->state, __ATOMIC_ACQUIRE);
        if (state == 0) state = MPDescribe(st, unit) ? 2 : -1;
    }

    OSStatus status = gMPOrigAudioUnitRender(unit, ioActionFlags, inTimeStamp,
                                             inOutputBusNumber, inNumberFrames, ioData);
    if (gMPDepthKeyReady) {
        pthread_setspecific(gMPDepthKey, (void *)(intptr_t)depth);
    }

    if (status == noErr && depth == 0 && st && state == 2 &&
        __atomic_load_n(&st->state, __ATOMIC_ACQUIRE) == 2 &&
        !(ioActionFlags && (*ioActionFlags & kAudioUnitRenderAction_OutputIsSilence))) {
        int gen = __atomic_load_n(&gMPCentsGen, __ATOMIC_ACQUIRE);
        MPSRender(st, ioData, inNumberFrames, st->channels, st->interleaved, cents, gen);
    }
    return status;
}

static OSStatus MPAudioUnitInitializeHook(AudioUnit unit) {
    OSStatus r = gMPOrigAudioUnitInitialize(unit);
    MPInvalidate(unit);
    return r;
}

static OSStatus MPAudioUnitSetPropertyHook(AudioUnit unit, AudioUnitPropertyID inID,
                                           AudioUnitScope inScope, AudioUnitElement inElement,
                                           const void *inData, UInt32 inDataSize) {
    OSStatus r = gMPOrigAudioUnitSetProperty(unit, inID, inScope, inElement, inData, inDataSize);
    if (inID == kAudioUnitProperty_StreamFormat || inID == kAudioUnitProperty_SampleRate) {
        MPInvalidate(unit);
    }
    return r;
}

static OSStatus MPAudioComponentInstanceDisposeHook(AudioComponentInstance inst) {
    MPInvalidate((AudioUnit)inst);
    return gMPOrigAudioComponentInstanceDispose(inst);
}

// 只在音调第一次变成非 0 时安装（后台 notify 线程调用，不在渲染线程）
static void MPInstallHooks(void) {
    if (gMPHooksInstalled) return;
    gMPHooksInstalled = 1;
    MPSInitWin();
    if (!gMPDepthKeyReady) {
        if (pthread_key_create(&gMPDepthKey, NULL) == 0) gMPDepthKeyReady = 1;
    }
    MSHookFunction((void *)AudioUnitRender,
                   (void *)MPAudioUnitRenderHook,
                   (void **)&gMPOrigAudioUnitRender);
    MSHookFunction((void *)AudioUnitInitialize,
                   (void *)MPAudioUnitInitializeHook,
                   (void **)&gMPOrigAudioUnitInitialize);
    MSHookFunction((void *)AudioUnitSetProperty,
                   (void *)MPAudioUnitSetPropertyHook,
                   (void **)&gMPOrigAudioUnitSetProperty);
    MSHookFunction((void *)AudioComponentInstanceDispose,
                   (void *)MPAudioComponentInstanceDisposeHook,
                   (void **)&gMPOrigAudioComponentInstanceDispose);
    MPLogC("hooks installed");
}

static void MPApplyState(int64_t raw) {
    int semis = (int)raw;
    if (semis < MP_MIN_SEMI) semis = MP_MIN_SEMI;
    if (semis > MP_MAX_SEMI) semis = MP_MAX_SEMI;
    int cents = semis * 100;
    int old = __atomic_exchange_n(&gMPDesiredCents, cents, __ATOMIC_ACQ_REL);
    if (old == cents) return;
    __atomic_add_fetch(&gMPCentsGen, 1, __ATOMIC_ACQ_REL);
    if (cents != 0) MPInstallHooks();
    MPLogC("pitch -> %+d semitones (%d cents)", semis, cents);
}

// ============================================================================
//                          notifyd 监听（纯 C 线程）
// ============================================================================

static int gMPNotifyToken = -1;

static void *MPNotifyThread(void *arg) {
    int fd = (int)(intptr_t)arg;
    uint64_t buf[8];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            uint64_t s = 0;
            if (notify_get_state(gMPNotifyToken, &s) == NOTIFY_STATUS_OK) {
                MPApplyState((int64_t)s);
            }
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
    return NULL;
}

__attribute__((constructor))
static void MPDaemonCtor(void) {
    const char *pn = getprogname();
    if (!pn) pn = "";
    gMPProcName = pn;
    // plist 已限定进程，这里再兜底一次
    if (strcmp(pn, "audiomxd") != 0 && strcmp(pn, "mediaserverd") != 0) return;

    MPLogOpen();
    MPLogC("loaded (hooks deferred until pitch != 0)");

    uint64_t state = 0;
    int t = 0;
    if (notify_register_check(kMPNotifyName, &t) == NOTIFY_STATUS_OK) {
        notify_get_state(t, &state);
        notify_cancel(t);
    }

    int fd = -1;
    if (notify_register_file_descriptor(kMPNotifyName, &fd, 0, &gMPNotifyToken) == NOTIFY_STATUS_OK && fd >= 0) {
        pthread_t th;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&th, &attr, MPNotifyThread, (void *)(intptr_t)fd) != 0) {
            MPLogC("notify thread failed");
        }
        pthread_attr_destroy(&attr);
    } else {
        MPLogC("notify_register_file_descriptor failed");
    }

    // 启动时若已有非 0 值（不重启而重载守护进程时）才安装钩子；重启后 notifyd 状态为 0
    MPApplyState((int64_t)state);
}
