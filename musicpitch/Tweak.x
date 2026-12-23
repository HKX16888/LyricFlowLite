// MusicPitch 0.3.0 —— 回到 Apple Music App 内实现「升调 / 降调」
//
// 0.3.0 相对 0.1.x 的关键变化（针对 iOS 17 音乐闪退 + 没有效果）：
//   1. iOS 17 起系统音频渲染从 mediaserverd 拆到了 audiomxd。本插件现在只在
//      真正的音频服务进程 audiomxd / mediaserverd 里挂钩 AudioUnitRender，
//      Music App 进程里不安装任何音频 hook，只负责显示界面 —— 不再动 Music
//      自己的 AudioUnit 调用，避免音乐闪退。
//   2. 渲染线程严格实时安全：纯 C 的 WSOLA 变调（读采样 + 线性插值 + 重叠相加），
//      没有 ObjC、没有 malloc、没有阻塞锁、没有文件日志、没有嵌套 AudioUnitRender；
//      只处理最外层 AudioUnitRender（depth==0）的输出总线 0，输入/麦克风总线不碰。
//   3. 先通过 AudioUnitGetProperty(StreamFormat) 确认输出确实是 float32 PCM
//      (1~2 声道) 才处理，其它格式原样旁路。
//   4. 0 半音完全旁路；变调只改音高不改速度（-12 ~ +12 半音，一个八度）。
//   5. 界面重做：Music 内悬浮毛玻璃圆形音符按钮（可拖动、位置记忆），点开
//      圆角毛玻璃面板：大号读数、整数半音滑杆、−1/还原/+1 按钮、触感反馈，
//      配色跟随 Apple Music 红色。空白处触摸穿透，不影响 Music 操作。
//
// 日志：Music 沙盒 Library/Caches/MusicPitch.log；
//       音频守护进程尽量写 /var/mobile/Library/Caches/MusicPitch.log（失败则 /tmp）。

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <pthread.h>
#import <substrate.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>
#import <stdint.h>

static NSString *const kMPNotifyName = @"com.hkx.musicpitch.semitones";
static const int kMPMinSemitones = -12;
static const int kMPMaxSemitones = 12;

static BOOL gMPIsDaemon = NO;
static BOOL gMPIsMusic = NO;

// 目标半音（音分，1 半音 = 100 音分）。UI 写 notifyd，daemon 的 notify 回调写这里；
// 渲染线程用 acquire load 读取。
static int gMPDesiredCents = 0;

static int MPClampSemitones(int s) {
    if (s < kMPMinSemitones) s = kMPMinSemitones;
    if (s > kMPMaxSemitones) s = kMPMaxSemitones;
    return s;
}

// ---------------- logging ----------------
static void MPLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[MusicPitch] %@", msg);

    static NSString *logPath = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (gMPIsDaemon) {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray<NSString *> *cands = @[ @"/var/mobile/Library/Caches/MusicPitch.log",
                                            @"/tmp/MusicPitch.log" ];
            for (NSString *p in cands) {
                if ([fm createFileAtPath:p contents:nil attributes:nil] ||
                    [fm fileExistsAtPath:p]) {
                    logPath = p;
                    break;
                }
            }
        } else {
            NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
            NSString *dir = dirs.firstObject ?: NSTemporaryDirectory();
            logPath = [dir stringByAppendingPathComponent:@"MusicPitch.log"];
        }
    });
    if (!logPath) return;
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:logPath]) {
            [fm createFileAtPath:logPath contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (fh) {
            [fh seekToEndOfFile];
            NSData *d = [[msg stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            [fh writeData:d];
            [fh closeFile];
        }
    } @catch (NSException *e) {
        (void)e;
    }
}

// ============================================================================
//                        Real-time WSOLA pitch shifter
//     纯 C、渲染线程安全：没有 ObjC / 分配 / 日志 / 阻塞锁 / 嵌套 AU 调用
// ============================================================================
//
// 做法：把输入流按「先重采样升/降调、再做时间拉伸恢复时长」合并成直接公式：
//   输出帧 n 放在输出位置 base = n*S（帧长 W，50% 重叠，周期 Hann 窗）；
//   该帧从输入位置 anchor 开始，以步长 r = 2^(cents/1200) 读取 W 个采样：
//       y[k] = x(anchor + r*k)
//   由于每帧锚点按 S 前进（1:1），整体保持时长；帧内以 r 倍速读取实现变调。
//   anchor 在 ideal = base - L 附近 ±Δ 内做 WSOLA 互相关对齐，保证相邻帧
//   在重叠区相位连续，避免梳状滤波声。
//   固定引入 L 个采样的延迟（L = 3072 ≈ 64ms @48k），输入输出采样数一一对应，
//   每块渲染进来多少帧就输出多少帧。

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
    uintptr_t key;       // AudioUnit 指针
    int channels;        // 1 / 2
    int interleaved;     // 1 = 单 buffer 交织；0 = 每声道一个 buffer（planar）
    int active;          // 当前是否在变调处理
    int layout;
    int havePrev;
    int busy;
    float ratio;
    int64_t lastAnchor;
    int64_t inPos;
    int64_t outPos;
    uint64_t nextFrame;
    float in[2][MPS_RING];
    float acc[2][MPS_ACC];
} MPSStream;

static MPSStream gMPSStreams[MPS_MAX_STREAMS];
static pthread_mutex_t gMPSRegLock = PTHREAD_MUTEX_INITIALIZER;

static void MPSInit(void) {
    if (gMPSWinReady) return;
    for (int k = 0; k < MPS_W; k++) {
        gMPSWin[k] = 0.5f * (1.0f - cosf(6.283185307179586f * (float)k / (float)MPS_W));
    }
    memset(gMPSStreams, 0, sizeof(gMPSStreams));
    gMPSWinReady = 1;
}

static void MPSReset(MPSStream *s) {
    memset(s->in, 0, sizeof(s->in));
    memset(s->acc, 0, sizeof(s->acc));
    s->inPos = 0;
    s->outPos = 0;
    s->nextFrame = 0;
    s->lastAnchor = 0;
    s->havePrev = 0;
}

// 读取输入环形缓冲（线性插值，越界返回 0）
static inline float MPSRead(const MPSStream *s, int ch, double pos, int64_t inPos) {
    if (pos < 0.0) return 0.0f;
    int64_t i = (int64_t)pos;
    if (i >= inPos) return 0.0f;
    double frac = pos - (double)i;
    float a = s->in[ch][(uint32_t)i & MPS_RING_MASK];
    float b = 0.0f;
    if (i + 1 < inPos) b = s->in[ch][(uint32_t)(i + 1) & MPS_RING_MASK];
    return a + (float)((double)(b - a) * frac);
}

// 合成第 nextFrame 帧（在输入 [0, inPos) 可用时调用）
static void MPSSynthFrame(MPSStream *s, int64_t inPos) {
    int64_t base = (int64_t)s->nextFrame * MPS_HOP;
    int64_t ideal = base - MPS_LATENCY;
    double r = (double)s->ratio;
    int64_t anchor = ideal;

    // 完美衔接点大约在 ideal + (r-1)*HOP（上一帧的延续位置），围绕它搜索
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

// 渲染线程入口：outData 是某一层 AudioUnitRender 的 ioData
static void MPSRender(uintptr_t key, AudioBufferList *io, uint32_t frames,
                      int channels, int interleaved, int cents) {
    if (!gMPSWinReady || !io || frames == 0 || frames > MPS_MAX_FRAMES) return;
    if (channels < 1 || channels > 2) return;

    MPSStream *s = NULL;
    if (pthread_mutex_trylock(&gMPSRegLock) == 0) {
        int empty = -1;
        for (int i = 0; i < MPS_MAX_STREAMS; i++) {
            if (gMPSStreams[i].key == key) { s = &gMPSStreams[i]; break; }
            if (empty < 0 && gMPSStreams[i].key == 0) empty = i;
        }
        if (!s && empty >= 0) {
            s = &gMPSStreams[empty];
            s->key = key;
            s->active = 0;
            s->channels = channels;
            s->interleaved = interleaved;
            s->havePrev = 0;
            s->inPos = 0;
            s->outPos = 0;
            s->nextFrame = 0;
            s->lastAnchor = 0;
        }
        pthread_mutex_unlock(&gMPSRegLock);
    }
    if (!s) return;

    // 同一流同一时刻只允许一个线程处理；已有线程在处理则本次原样旁路
    if (__atomic_exchange_n(&s->busy, 1, __ATOMIC_ACQUIRE)) return;

    if (cents == 0) {
        if (s->active) s->active = 0;
        __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE);
        return;
    }

    // 校验 ioData 布局是否与格式一致
    AudioBufferList *abl = io;
    if (interleaved || channels == 1) {
        if (abl->mNumberBuffers < 1) { __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE); return; }
        AudioBuffer *b0 = &abl->mBuffers[0];
        if (!b0->mData || b0->mDataByteSize < frames * (UInt32)(sizeof(float) * channels)) {
            __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE);
            return;
        }
    } else {
        if (abl->mNumberBuffers < 2) { __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE); return; }
        AudioBuffer *b0 = &abl->mBuffers[0];
        AudioBuffer *b1 = &abl->mBuffers[1];
        if (!b0->mData || !b1->mData ||
            b0->mDataByteSize < frames * (UInt32)sizeof(float) ||
            b1->mDataByteSize < frames * (UInt32)sizeof(float)) {
            __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE);
            return;
        }
    }

    if (s->channels != channels || s->interleaved != interleaved) {
        s->channels = channels;
        s->interleaved = interleaved;
        if (s->active) {
            s->active = 0;
            s->havePrev = 0;
            s->inPos = 0;
            s->outPos = 0;
            s->nextFrame = 0;
            s->lastAnchor = 0;
        }
    }
    if (!s->active) {
        MPSReset(s);
        s->active = 1;
    }
    s->ratio = exp2f((float)cents / 1200.0f);

    // 1) 写入本块输入到环形缓冲
    {
        int64_t ip = s->inPos;
        if (interleaved) {
            const float *src = (const float *)abl->mBuffers[0].mData;
            if (channels == 2) {
                for (uint32_t i = 0; i < frames; i++) {
                    uint32_t idx = (uint32_t)(ip + (int64_t)i) & MPS_RING_MASK;
                    s->in[0][idx] = src[i * 2];
                    s->in[1][idx] = src[i * 2 + 1];
                }
            } else {
                for (uint32_t i = 0; i < frames; i++) {
                    float v = src[i];
                    uint32_t idx = (uint32_t)(ip + (int64_t)i) & MPS_RING_MASK;
                    s->in[0][idx] = v;
                    s->in[1][idx] = v;
                }
            }
        } else {
            const float *l = (const float *)abl->mBuffers[0].mData;
            const float *r = (channels == 2) ? (const float *)abl->mBuffers[1].mData : l;
            for (uint32_t i = 0; i < frames; i++) {
                uint32_t idx = (uint32_t)(ip + (int64_t)i) & MPS_RING_MASK;
                s->in[0][idx] = l[i];
                s->in[1][idx] = r[i];
            }
        }
        s->inPos += (int64_t)frames;
    }

    const int64_t inPos = s->inPos;
    const double r = (double)s->ratio;

    // 2) 生成所有输入已就绪的输出帧（最迟可读到 anchor + r*(W-1)+1）
    while (1) {
        int64_t base = (int64_t)s->nextFrame * MPS_HOP;
        int64_t ideal = base - MPS_LATENCY;
        double maxNeed = (double)ideal + (r - 1.0) * (double)MPS_HOP +
                         (double)MPS_DELTA + r * (double)MPS_W + 4.0;
        if (maxNeed > (double)inPos) break;
        MPSSynthFrame(s, inPos);
    }

    // 3) 输出 frames 个采样（重叠相加完成，可安全取出并清零）
    if (interleaved) {
        float *dst = (float *)abl->mBuffers[0].mData;
        if (channels == 2) {
            for (uint32_t i = 0; i < frames; i++) {
                uint32_t ai = (uint32_t)s->outPos & MPS_ACC_MASK;
                float l = s->acc[0][ai];
                float rr = s->acc[1][ai];
                s->acc[0][ai] = 0.0f;
                s->acc[1][ai] = 0.0f;
                s->outPos++;
                dst[i * 2] = l;
                dst[i * 2 + 1] = rr;
            }
        } else {
            for (uint32_t i = 0; i < frames; i++) {
                uint32_t ai = (uint32_t)s->outPos & MPS_ACC_MASK;
                float l = s->acc[0][ai];
                s->acc[0][ai] = 0.0f;
                s->acc[1][ai] = 0.0f;
                s->outPos++;
                dst[i] = l;
            }
        }
    } else {
        float *dl = (float *)abl->mBuffers[0].mData;
        float *dr = (channels == 2) ? (float *)abl->mBuffers[1].mData : dl;
        for (uint32_t i = 0; i < frames; i++) {
            uint32_t ai = (uint32_t)s->outPos & MPS_ACC_MASK;
            float l = s->acc[0][ai];
            float rr = s->acc[1][ai];
            s->acc[0][ai] = 0.0f;
            s->acc[1][ai] = 0.0f;
            s->outPos++;
            dl[i] = l;
            if (channels == 2) dr[i] = rr;
        }
    }

    __atomic_store_n(&s->busy, 0, __ATOMIC_RELEASE);
}

// ============================================================================
//                           Audio daemon (audiomxd)
// ============================================================================

static OSStatus (*gMPOrigAudioUnitRender)(AudioUnit unit,
                                          AudioUnitRenderActionFlags *ioActionFlags,
                                          const AudioTimeStamp *inTimeStamp,
                                          UInt32 inOutputBusNumber,
                                          UInt32 inNumberFrames,
                                          AudioBufferList *ioData) = NULL;

static pthread_key_t gMPDepthKey;
static int gMPDepthKeyReady = 0;
static int gMPHookInstalled = 0;
static int gMPDaemonLogCount = 0;

// 每 (unit) 的输出格式缓存（只在渲染线程第一次见到该 unit 时查一次）
typedef struct {
    uintptr_t key;
    int8_t used;
    int8_t valid;
    int8_t channels;
    int8_t interleaved;
} MPFmtSlot;
static MPFmtSlot gMPFmtSlots[8];
static int gMPFmtNext = 0;
static pthread_mutex_t gMPFmtLock = PTHREAD_MUTEX_INITIALIZER;

static int MPGetOutputFormat(AudioUnit unit, UInt32 bus, int *outCh, int *outInterleaved) {
    if (pthread_mutex_trylock(&gMPFmtLock) != 0) return 0;
    uintptr_t key = (uintptr_t)unit;
    for (int i = 0; i < 8; i++) {
        if (gMPFmtSlots[i].used && gMPFmtSlots[i].key == key) {
            int ok = gMPFmtSlots[i].valid;
            if (ok) {
                *outCh = gMPFmtSlots[i].channels;
                *outInterleaved = gMPFmtSlots[i].interleaved;
            }
            pthread_mutex_unlock(&gMPFmtLock);
            return ok;
        }
    }

    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    UInt32 fsz = sizeof(f);
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, bus, &f, &fsz);
    int valid = 0, ch = 0, inter = 0;
    if (st == noErr && fsz == sizeof(f) &&
        f.mFormatID == kAudioFormatLinearPCM &&
        (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
        f.mBitsPerChannel == 32 &&
        f.mChannelsPerFrame >= 1 && f.mChannelsPerFrame <= 2 &&
        f.mSampleRate >= 8000.0 && f.mSampleRate <= 192000.0) {
        ch = (int)f.mChannelsPerFrame;
        inter = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 0 : 1;
        UInt32 expectFrame = inter ? (UInt32)(ch * 4) : 4u;
        if (f.mBytesPerFrame == expectFrame) valid = 1;
    }

    int idx = gMPFmtNext % 8;
    gMPFmtNext++;
    gMPFmtSlots[idx].key = key;
    gMPFmtSlots[idx].used = 1;
    gMPFmtSlots[idx].valid = (int8_t)valid;
    gMPFmtSlots[idx].channels = (int8_t)ch;
    gMPFmtSlots[idx].interleaved = (int8_t)inter;

    if (gMPDaemonLogCount < 12) {
        gMPDaemonLogCount++;
        // 一次性诊断日志（每个新 unit 一次），不在热路径重复
        MPLog(@"daemon: new unit %p sr=%.0f ch=%d noninterleaved=%d valid=%d (st=%d flags=0x%x)",
              (void *)key, f.mSampleRate, (int)f.mChannelsPerFrame,
              (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : 0, valid, (int)st,
              (unsigned)f.mFormatFlags);
    }
    pthread_mutex_unlock(&gMPFmtLock);
    if (valid) {
        *outCh = ch;
        *outInterleaved = inter;
    }
    return valid;
}

static OSStatus MPAudioUnitRenderHook(AudioUnit unit,
                                      AudioUnitRenderActionFlags *ioActionFlags,
                                      const AudioTimeStamp *inTimeStamp,
                                      UInt32 inOutputBusNumber,
                                      UInt32 inNumberFrames,
                                      AudioBufferList *ioData) {
    int depth = 0;
    if (gMPDepthKeyReady) {
        depth = (int)(intptr_t)pthread_getspecific(gMPDepthKey);
        pthread_setspecific(gMPDepthKey, (void *)(intptr_t)(depth + 1));
    }
    OSStatus st = gMPOrigAudioUnitRender(unit, ioActionFlags, inTimeStamp,
                                         inOutputBusNumber, inNumberFrames, ioData);
    if (gMPDepthKeyReady) {
        pthread_setspecific(gMPDepthKey, (void *)(intptr_t)depth);
    }

    // 只处理最外层渲染的输出总线 0（系统最终混音输出）；嵌套渲染/麦克风总线不碰
    if (st == noErr && depth == 0 && unit && ioData &&
        inOutputBusNumber == 0 && inNumberFrames > 0 && inNumberFrames <= MPS_MAX_FRAMES) {
        int cents = __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE);
        if (cents != 0) {
            int ch = 0, inter = 0;
            if (MPGetOutputFormat(unit, inOutputBusNumber, &ch, &inter)) {
                MPSRender((uintptr_t)unit, ioData, inNumberFrames, ch, inter, cents);
            }
        }
    }
    return st;
}

static int gMPNotifyToken = 0;

static void MPDaemonApplyState(int64_t state) {
    int semis = MPClampSemitones((int)state);
    int cents = semis * 100;
    int old = __atomic_exchange_n(&gMPDesiredCents, cents, __ATOMIC_ACQ_REL);
    if (old != cents) {
        MPLog(@"daemon: pitch -> %+d semitones (%d cents)", semis, cents);
    }
}

static void MPDaemonInstall(void) {
    MPSInit();
    if (!gMPHookInstalled) {
        pthread_key_create(&gMPDepthKey, NULL);
        gMPDepthKeyReady = 1;
        MSHookFunction((void *)AudioUnitRender,
                       (void *)MPAudioUnitRenderHook,
                       (void **)&gMPOrigAudioUnitRender);
        gMPHookInstalled = 1;
        MPLog(@"daemon: AudioUnitRender hook installed in %@", NSProcessInfo.processInfo.processName);
    }

    uint64_t state = 0;
    int t = 0;
    if (notify_register_check(kMPNotifyName.UTF8String, &t) == NOTIFY_STATUS_OK) {
        notify_get_state(t, &state);
        notify_cancel(t);
    }
    MPDaemonApplyState((int64_t)state);

    notify_register_dispatch(kMPNotifyName.UTF8String, &gMPNotifyToken,
                             dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                             ^(int token) {
        uint64_t s = 0;
        if (notify_get_state(token, &s) != NOTIFY_STATUS_OK) return;
        MPDaemonApplyState((int64_t)s);
    });
}

// ============================================================================
//                       Music App UI (悬浮按钮 + 调音面板)
// ============================================================================

static int gMPUIToken = 0;

static int MPReadSemitones(void) {
    uint64_t state = 0;
    if (gMPUIToken == 0) {
        notify_register_check(kMPNotifyName.UTF8String, &gMPUIToken);
    }
    if (gMPUIToken) {
        notify_get_state(gMPUIToken, &state);
    }
    return MPClampSemitones((int)(int64_t)state);
}

static void MPWriteSemitones(int semis) {
    semis = MPClampSemitones(semis);
    if (gMPUIToken == 0) {
        notify_register_check(kMPNotifyName.UTF8String, &gMPUIToken);
    }
    if (gMPUIToken) {
        notify_set_state(gMPUIToken, (uint64_t)(int64_t)semis);
    }
    notify_post(kMPNotifyName.UTF8String);
}

static NSString *MPNoteNameForShift(int semis) {
    static NSString *names[12] = { @"C", @"C♯", @"D", @"D♯", @"E", @"F", @"F♯", @"G", @"G♯", @"A", @"A♯", @"B" };
    int idx = ((semis % 12) + 12) % 12;
    return names[idx];
}

static UIColor *MPAccentColor(void) {
    return [UIColor colorWithRed:250.0 / 255.0 green:45.0 / 255.0 blue:72.0 / 255.0 alpha:1.0];
}

@protocol MPOverlayLayoutDelegate <NSObject>
- (void)overlayDidLayout:(UIView *)root;
@end

// 透明穿透容器：空白区域不拦截触摸，只有按钮/面板响应
@interface MPOverlayRootView : UIView
@property (nonatomic, weak) id<MPOverlayLayoutDelegate> layoutDelegate;
@end
@implementation MPOverlayRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.layoutDelegate overlayDidLayout:self];
}
@end

static UIWindow *MPFindHostWindow(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return nil;
    UIWindow *fallback = nil;
    for (UIScene *s in app.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (s.activationState != UISceneActivationStateForegroundActive) {
            if (!fallback && ws.windows.count > 0) fallback = ws.windows.firstObject;
            continue;
        }
        for (UIWindow *win in ws.windows) {
            if (win.isKeyWindow && !win.hidden) return win;
        }
        for (UIWindow *win in ws.windows) {
            if (!win.hidden && win.alpha > 0.01) return win;
        }
        if (ws.windows.count > 0) return ws.windows.firstObject;
    }
    return fallback;
}

static NSString *const kMPPosXKey = @"com.hkx.musicpitch.entry.x";
static NSString *const kMPPosYKey = @"com.hkx.musicpitch.entry.y";

@interface MPPitchController : NSObject <MPOverlayLayoutDelegate>
@property (nonatomic, weak) UIWindow *hostWindow;
@property (nonatomic, strong) MPOverlayRootView *overlayRoot;
@property (nonatomic, strong) UIView *entryView;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIVisualEffectView *panel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UIButton *minusButton;
@property (nonatomic, strong) UIButton *plusButton;
@property (nonatomic, strong) UIButton *resetButton;
@property (nonatomic, strong) UISelectionFeedbackGenerator *selectionFeedback;
@property (nonatomic, assign) int semitones;
@property (nonatomic, assign) CGFloat panelWidth;
@property (nonatomic, assign) CGFloat panelHeight;
- (UIButton *)makePillButtonWithTitle:(NSString *)title action:(SEL)action;
- (CGPoint)clampedEntryCenter:(CGPoint)c inBounds:(CGRect)b insets:(UIEdgeInsets)ins;
- (BOOL)attachToHostWindow;
- (void)overlayDidLayout:(UIView *)root;
- (void)applySemitones:(int)semis haptic:(BOOL)haptic;
- (void)refreshUI;
- (void)showPanel;
- (void)hidePanel;
@end

@implementation MPPitchController

- (instancetype)init {
    self = [super init];
    if (self) {
        _semitones = MPReadSemitones();
        _selectionFeedback = [[UISelectionFeedbackGenerator alloc] init];
        [_selectionFeedback prepare];
        _panelWidth = 340.0;
        _panelHeight = 272.0;
    }
    return self;
}

- (UIButton *)makePillButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.75;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.35] forState:UIControlStateDisabled];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    b.layer.cornerRadius = 21.0;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (BOOL)buildUI {
    UIWindow *w = MPFindHostWindow();
    if (!w) return NO;
    self.hostWindow = w;

    MPOverlayRootView *root = [[MPOverlayRootView alloc] initWithFrame:w.bounds];
    root.backgroundColor = UIColor.clearColor;
    root.userInteractionEnabled = YES;
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.layoutDelegate = self;
    self.overlayRoot = root;

    CGRect bounds = w.bounds;

    // ---------------- 悬浮入口按钮 ----------------
    CGFloat entrySize = 48.0;
    UIView *entry = [[UIView alloc] initWithFrame:CGRectMake(bounds.size.width - 14.0 - entrySize,
                                                             bounds.size.height * 0.44,
                                                             entrySize, entrySize)];
    entry.backgroundColor = UIColor.clearColor;
    entry.userInteractionEnabled = YES;

    UIVisualEffectView *entryBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    entryBlur.frame = entry.bounds;
    entryBlur.userInteractionEnabled = NO;
    entryBlur.layer.cornerRadius = entrySize * 0.5;
    entryBlur.layer.cornerCurve = kCACornerCurveContinuous;
    entryBlur.layer.masksToBounds = YES;
    entryBlur.layer.borderWidth = 0.8;
    entryBlur.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [entry addSubview:entryBlur];

    UIImageView *icon = [[UIImageView alloc] initWithFrame:entry.bounds];
    icon.contentMode = UIViewContentModeCenter;
    UIImageSymbolConfiguration *iconCfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    UIImage *noteImg = [UIImage systemImageNamed:@"music.note" withConfiguration:iconCfg];
    icon.image = [noteImg imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    icon.tintColor = UIColor.whiteColor;
    icon.userInteractionEnabled = NO;
    [entry addSubview:icon];

    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(entrySize - 24.0, -5.0, 32.0, 19.0)];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightBold];
    badge.textColor = UIColor.whiteColor;
    badge.backgroundColor = MPAccentColor();
    badge.layer.cornerRadius = 9.5;
    badge.layer.masksToBounds = YES;
    badge.hidden = YES;
    badge.userInteractionEnabled = NO;
    [entry addSubview:badge];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(entryTapped)];
    [entry addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(entryPanned:)];
    [entry addGestureRecognizer:pan];

    // 位置记忆
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kMPPosXKey] && [ud objectForKey:kMPPosYKey]) {
        entry.center = CGPointMake([ud doubleForKey:kMPPosXKey], [ud doubleForKey:kMPPosYKey]);
    }
    entry.center = [self clampedEntryCenter:entry.center inBounds:bounds insets:w.safeAreaInsets];

    self.entryView = entry;
    self.badgeLabel = badge;
    [root addSubview:entry];

    // ---------------- 调音面板 ----------------
    UIBlurEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:effect];
    panel.layer.cornerRadius = 28.0;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 0.8;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    panel.hidden = YES;
    panel.alpha = 0.0;
    self.panel = panel;
    [root addSubview:panel];

    UIView *content = panel.contentView;
    CGFloat pw = self.panelWidth;
    CGFloat ph = self.panelHeight;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(22, 16, pw - 100, 24)];
    title.text = @"音调";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = UIColor.whiteColor;
    [content addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(pw - 22 - 30, 13, 30, 30);
    UIImage *xImg = [UIImage systemImageNamed:@"xmark"
                                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold]];
    [close setImage:[xImg imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1.0 alpha:0.72];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.11];
    close.layer.cornerRadius = 15.0;
    [close addTarget:self action:@selector(hidePanelTapped) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:close];

    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(22, 46, pw - 44, 44)];
    value.font = [UIFont systemFontOfSize:36 weight:UIFontWeightHeavy];
    value.textColor = UIColor.whiteColor;
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = 0.6;
    self.valueLabel = value;
    [content addSubview:value];

    UILabel *detail = [[UILabel alloc] initWithFrame:CGRectMake(22, 92, pw - 44, 18)];
    detail.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    detail.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    self.detailLabel = detail;
    [content addSubview:detail];

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(22, 124, pw - 44, 32)];
    slider.minimumValue = (float)kMPMinSemitones;
    slider.maximumValue = (float)kMPMaxSemitones;
    slider.continuous = YES;
    slider.minimumTrackTintColor = MPAccentColor();
    slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    slider.accessibilityLabel = @"音调半音";
    self.slider = slider;
    [content addSubview:slider];

    CGFloat usable = pw - 44.0;
    UILabel *minLab = [[UILabel alloc] initWithFrame:CGRectMake(22, 160, 100, 14)];
    minLab.text = @"−12 降八度";
    minLab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    minLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:minLab];

    UILabel *midLab = [[UILabel alloc] initWithFrame:CGRectMake(22 + (usable - 60.0) * 0.5, 160, 60, 14)];
    midLab.text = @"0 原调";
    midLab.textAlignment = NSTextAlignmentCenter;
    midLab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    midLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:midLab];

    UILabel *maxLab = [[UILabel alloc] initWithFrame:CGRectMake(pw - 22 - 100, 160, 100, 14)];
    maxLab.text = @"+12 升八度";
    maxLab.textAlignment = NSTextAlignmentRight;
    maxLab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    maxLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:maxLab];

    CGFloat by = 194.0;
    CGFloat gap = 8.0;
    CGFloat bw = (usable - gap * 2.0) / 3.0;
    UIButton *minus = [self makePillButtonWithTitle:@"−1 半音" action:@selector(minusTapped)];
    minus.frame = CGRectMake(22, by, bw, 42);
    self.minusButton = minus;
    [content addSubview:minus];

    UIButton *reset = [self makePillButtonWithTitle:@"还原" action:@selector(resetTapped)];
    reset.frame = CGRectMake(22 + bw + gap, by, bw, 42);
    self.resetButton = reset;
    [content addSubview:reset];

    UIButton *plus = [self makePillButtonWithTitle:@"+1 半音" action:@selector(plusTapped)];
    plus.frame = CGRectMake(22 + (bw + gap) * 2.0, by, bw, 42);
    self.plusButton = plus;
    [content addSubview:plus];

    panel.frame = CGRectMake((bounds.size.width - pw) * 0.5,
                             (bounds.size.height - ph) * 0.5 - bounds.size.height * 0.06,
                             pw, ph);

    [self refreshUI];
    MPLog(@"UI ready window=%@ bounds=%.0fx%.0f initial=%d",
          NSStringFromClass([w class]), bounds.size.width, bounds.size.height, self.semitones);
    return YES;
}

- (CGPoint)clampedEntryCenter:(CGPoint)c inBounds:(CGRect)b insets:(UIEdgeInsets)ins {
    CGFloat r = 24.0;
    CGFloat minX = ins.left + r + 8.0;
    CGFloat maxX = b.size.width - ins.right - r - 8.0;
    CGFloat minY = ins.top + r + 8.0;
    CGFloat maxY = b.size.height - ins.bottom - r - 12.0;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    c.x = MAX(minX, MIN(maxX, c.x));
    c.y = MAX(minY, MIN(maxY, c.y));
    return c;
}

- (BOOL)attachToHostWindow {
    if (!self.overlayRoot) return NO;
    UIWindow *w = MPFindHostWindow();
    if (!w) return NO;
    self.hostWindow = w;
    if (self.overlayRoot.superview == w) {
        [w bringSubviewToFront:self.overlayRoot];
        return YES;
    }
    [self.overlayRoot removeFromSuperview];
    self.overlayRoot.frame = w.bounds;
    [w addSubview:self.overlayRoot];
    [self overlayDidLayout:self.overlayRoot];
    return YES;
}

- (void)windowDidBecomeKey:(NSNotification *)note {
    if (!gMPIsMusic) return;
    UIWindow *key = nil;
    if ([note.object isKindOfClass:[UIWindow class]]) key = (UIWindow *)note.object;
    if (!key) key = MPFindHostWindow();
    if (!key) return;
    if (self.overlayRoot.superview != key) {
        [self attachToHostWindow];
    }
}

- (void)overlayDidLayout:(UIView *)root {
    CGFloat bw = root.bounds.size.width;
    CGFloat bh = root.bounds.size.height;
    if (bw <= 0 || bh <= 0) return;
    UIEdgeInsets ins = self.hostWindow ? self.hostWindow.safeAreaInsets : UIEdgeInsetsZero;
    CGPoint ec = [self clampedEntryCenter:self.entryView.center inBounds:root.bounds insets:ins];
    if (self.entryView.center.x != ec.x || self.entryView.center.y != ec.y) {
        self.entryView.center = ec;
    }
    CGFloat pw = MIN(self.panelWidth, bw - 32.0);
    CGFloat ph = self.panelHeight;
    self.panel.frame = CGRectMake((bw - pw) * 0.5, (bh - ph) * 0.5 - bh * 0.06, pw, ph);
}

- (void)applySemitones:(int)semis haptic:(BOOL)haptic {
    semis = MPClampSemitones(semis);
    if (semis == self.semitones) {
        [self refreshUI];
        return;
    }
    self.semitones = semis;
    MPWriteSemitones(semis);
    if (haptic) {
        [self.selectionFeedback selectionChanged];
        [self.selectionFeedback prepare];
    }
    [self refreshUI];
    MPLog(@"UI set semitones=%+d", semis);
}

- (void)refreshUI {
    int s = self.semitones;
    if (lroundf(self.slider.value) != (long)s) {
        self.slider.value = (float)s;
    }
    if (s == 0) {
        self.valueLabel.text = @"原调";
        self.detailLabel.text = @"未改变音高 · 与原曲一致";
        self.badgeLabel.hidden = YES;
        self.resetButton.enabled = NO;
        self.resetButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        self.resetButton.alpha = 0.45;
    } else {
        self.valueLabel.text = [NSString stringWithFormat:@"%+d 半音", s];
        NSString *dir = s > 0 ? @"升调" : @"降调";
        self.detailLabel.text = [NSString stringWithFormat:@"%@ %d 个半音 · 音高 C → %@（不变速）",
                                 dir, abs(s), MPNoteNameForShift(s)];
        self.badgeLabel.text = [NSString stringWithFormat:@"%+d", s];
        self.badgeLabel.hidden = NO;
        self.resetButton.enabled = YES;
        self.resetButton.backgroundColor = MPAccentColor();
        self.resetButton.alpha = 1.0;
    }
    self.minusButton.enabled = (s > kMPMinSemitones);
    self.plusButton.enabled = (s < kMPMaxSemitones);
    self.minusButton.alpha = self.minusButton.enabled ? 1.0 : 0.38;
    self.plusButton.alpha = self.plusButton.enabled ? 1.0 : 0.38;
}

- (void)showPanel {
    [self.overlayRoot bringSubviewToFront:self.panel];
    [self.overlayRoot bringSubviewToFront:self.entryView];
    self.panel.hidden = NO;
    self.panel.alpha = 0.0;
    self.panel.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.5
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.panel.alpha = 1.0;
        self.panel.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hidePanel {
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.panel.alpha = 0.0;
        self.panel.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        if (self.panel.alpha < 0.05) {
            self.panel.hidden = YES;
            self.panel.transform = CGAffineTransformIdentity;
        }
    }];
}

- (void)entryTapped {
    if (self.panel.hidden) {
        [self showPanel];
    } else {
        [self hidePanel];
    }
}

- (void)hidePanelTapped {
    [self hidePanel];
}

- (void)entryPanned:(UIPanGestureRecognizer *)pan {
    UIView *v = self.entryView;
    UIView *parent = v.superview;
    if (!parent) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:v];
        if (!self.panel.hidden) [parent bringSubviewToFront:self.panel];
    }
    CGPoint t = [pan translationInView:parent];
    CGPoint c = v.center;
    c.x += t.x;
    c.y += t.y;
    UIEdgeInsets ins = self.hostWindow ? self.hostWindow.safeAreaInsets : UIEdgeInsetsZero;
    v.center = [self clampedEntryCenter:c inBounds:parent.bounds insets:ins];
    [pan setTranslation:CGPointZero inView:parent];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:v.center.x forKey:kMPPosXKey];
        [ud setDouble:v.center.y forKey:kMPPosYKey];
        [ud synchronize];
        [self.selectionFeedback selectionChanged];
        [self.selectionFeedback prepare];
    }
}

- (void)resetTapped {
    [self applySemitones:0 haptic:YES];
}

- (void)minusTapped {
    [self applySemitones:self.semitones - 1 haptic:YES];
}

- (void)plusTapped {
    [self applySemitones:self.semitones + 1 haptic:YES];
}

- (void)sliderChanged:(UISlider *)slider {
    int s = (int)lroundf(slider.value);
    [self applySemitones:s haptic:YES];
    if ((int)lroundf(slider.value) != s) slider.value = (float)s;
}

@end

static MPPitchController *gMPController = nil;

static BOOL MPStartMusicUI(void) {
    if (gMPController) return YES;
    @try {
        MPPitchController *c = [[MPPitchController alloc] init];
        if ([c buildUI]) {
            gMPController = c;
            [c attachToHostWindow];
            [[NSNotificationCenter defaultCenter] addObserver:c
                                                 selector:@selector(windowDidBecomeKey:)
                                                     name:UIWindowDidBecomeKeyNotification
                                                   object:nil];
            return YES;
        }
    } @catch (NSException *e) {
        MPLog(@"UI exception: %@ - %@", e.name, e.reason);
    }
    gMPController = nil;
    return NO;
}

static void MPTryStartMusicUI(int attempt) {
    if (gMPController) return;
    if (MPStartMusicUI()) {
        MPLog(@"UI attached at attempt %d", attempt);
        return;
    }
    if (attempt < 30) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MPTryStartMusicUI(attempt + 1);
        });
    } else {
        MPLog(@"UI gave up: no host window after %d attempts", attempt);
    }
}

// ============================================================================
//                                   entry
// ============================================================================

%ctor {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName;
        if ([proc isEqualToString:@"audiomxd"] || [proc isEqualToString:@"mediaserverd"]) {
            gMPIsDaemon = YES;
            MPLog(@"loaded into %@", proc);
            MPDaemonInstall();
        } else if ([proc isEqualToString:@"Music"]) {
            gMPIsMusic = YES;
            MPLog(@"loaded into Music (UI only, no audio hooks)");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MPTryStartMusicUI(0);
            });
        }
    }
}
