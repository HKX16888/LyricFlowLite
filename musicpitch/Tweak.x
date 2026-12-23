// MusicPitch 0.1.0
// 给 Apple Music 加「升调 / 降调」（变调不变速）的越狱插件。
//
// 原理：
//   1. 在 mediaserverd 里 hook AudioUnitRender，找到系统混音用的
//      MultiChannelMixer（'mcmx'）输出，在它的输出缓冲上做实时变调；
//      变调由 Apple 的 AUNewTimePitch（kAudioUnitSubType_NewTimePitch）完成，
//      rate 固定 1.0、pitch 以音分为单位（±1200 = ±12 半音），只改音高不改速度。
//      普通 AVPlayer / MTAudioProcessingTap 对 Apple Music 的 DRM/HLS 流无效，
//      因此只能在系统音频混音处处理（对当前正在播放的系统混音生效）。
//   2. 在 Music App 里（弱链接 UIKit，mediaserverd 不会加载 UIKit）显示一个
//      可拖动的悬浮按钮和调音面板，通过 notifyd 的全局 state 把半音数传给
//      mediaserverd（Music 沙盒无法直接写系统文件）。
//   3. 0 半音 = 原调，直接旁路不创建变调单元。

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <pthread.h>
#import <stdatomic.h>
#import <string.h>
#import <math.h>
#import <stdlib.h>
#import <unistd.h>
#import <substrate.h>

static NSString *const kMPNotifyName = @"com.hkx.musicpitch.semitones";
static const int kMPMinSemitones = -12;
static const int kMPMaxSemitones = 12;

static BOOL gMPIsDaemon = NO;
static BOOL gMPIsMusic = NO;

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
            logPath = @"/var/mobile/Library/Caches/MusicPitch.log";
        } else {
            NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
            NSString *dir = dirs.firstObject ?: NSTemporaryDirectory();
            logPath = [dir stringByAppendingPathComponent:@"MusicPitch.log"];
        }
    });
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
//                          mediaserverd audio engine
// ============================================================================

typedef enum {
    MPAudioLayoutUnsupported = 0,
    MPAudioLayoutMonoFloat32 = 1,
    MPAudioLayoutInterleavedStereoFloat32 = 2,
    MPAudioLayoutNonInterleavedStereoFloat32 = 3,
} MPAudioLayout;

#define kMPMaxFrames 8192
#define kMPMaxMixers 24

typedef struct {
    AudioUnit unit;
    uint64_t order;
    BOOL used;
} MPMixerRec;

static MPMixerRec gMPMixers[kMPMaxMixers];
static pthread_mutex_t gMPMixersLock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t gMPMixerOrder = 0;

// 当前处理的目标混音单元 + 代数（变更时递增，渲染线程据此重新读取格式）
static uintptr_t gMPActiveUnit = 0;
static uint64_t gMPActiveEpoch = 0;

// 期望音高（音分，1 半音 = 100 音分），UI 修改后由 notify 回调写入
static int gMPDesiredCents = 0;

// 变调单元状态（由 gMPPitchLock 保护；渲染线程只用 trylock）
static pthread_mutex_t gMPPitchLock = PTHREAD_MUTEX_INITIALIZER;
static AudioUnit gMPPitchAU = NULL;
static BOOL gMPPitchReady = NO;
static AudioStreamBasicDescription gMPFmt;
static int gMPLayout = MPAudioLayoutUnsupported;
static int gMPChannels = 0;
static BOOL gMPFmtValid = NO;
static uintptr_t gMPFmtUnit = 0;
static uint64_t gMPFmtEpoch = 0;
static int gMPAppliedCents = 0;
static double gMPSampleTime = 0.0;

// 给 AUNewTimePitch 喂输入/取输出的静态缓冲（避免实时线程里 malloc）
static float gMPFeed[2][kMPMaxFrames];
static float gMPOut[2][kMPMaxFrames];
static float gMPCallbackBuf[2][kMPMaxFrames];
static uint32_t gMPFeedFrames = 0;

static _Thread_local int tMPInPitchRender = 0;

// 控制队列（非实时线程）：格式查询与 AU 创建都在这里做，渲染线程只读缓存
static dispatch_queue_t gMPControlQueue = NULL;
static int gMPProbePending = 0;
static int gMPRenderLogCount = 0;
static int gMPProbeLogCount = 0;

typedef struct {
    AudioBufferList list;
    AudioBuffer extra;
} MPABL2;

static BOOL MPLayoutFromFormat(const AudioStreamBasicDescription *f, MPAudioLayout *layoutOut, int *chOut) {
    if (!f) return NO;
    if (f->mFormatID != kAudioFormatLinearPCM) return NO;
    if ((f->mFormatFlags & kAudioFormatFlagIsFloat) == 0) return NO;
    if (f->mBitsPerChannel != 32) return NO;
    if (f->mSampleRate < 8000.0 || f->mSampleRate > 192000.0 || !isfinite(f->mSampleRate)) return NO;

    BOOL nonInterleaved = (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 ch = f->mChannelsPerFrame;
    MPAudioLayout layout = MPAudioLayoutUnsupported;
    if (!nonInterleaved && ch == 1 && f->mBytesPerFrame == sizeof(float)) {
        layout = MPAudioLayoutMonoFloat32;
    } else if (!nonInterleaved && ch == 2 && f->mBytesPerFrame == sizeof(float) * 2) {
        layout = MPAudioLayoutInterleavedStereoFloat32;
    } else if (nonInterleaved && ch == 2 && f->mBytesPerFrame == sizeof(float)) {
        layout = MPAudioLayoutNonInterleavedStereoFloat32;
    }
    if (layout == MPAudioLayoutUnsupported) return NO;
    if (layoutOut) *layoutOut = layout;
    if (chOut) *chOut = (int)ch;
    return YES;
}

static void MPMixersRecomputeActiveLocked(void) {
    AudioUnit best = NULL;
    uint64_t bestOrder = 0;
    for (int i = 0; i < kMPMaxMixers; i++) {
        if (gMPMixers[i].used && gMPMixers[i].order >= bestOrder) {
            best = gMPMixers[i].unit;
            bestOrder = gMPMixers[i].order;
        }
    }
    uintptr_t old = __atomic_load_n(&gMPActiveUnit, __ATOMIC_RELAXED);
    if (old != (uintptr_t)best) {
        __atomic_store_n(&gMPActiveUnit, (uintptr_t)best, __ATOMIC_RELEASE);
        __atomic_add_fetch(&gMPActiveEpoch, 1, __ATOMIC_RELEASE);
        MPLog(@"active mixer -> %p", best);
    }
}

static void MPMixerRegister(AudioUnit unit) {
    if (!unit) return;
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    AudioComponentDescription desc;
    if (!comp || AudioComponentGetDescription(comp, &desc) != noErr) return;
    if (desc.componentSubType != kAudioUnitSubType_MultiChannelMixer) return;

    pthread_mutex_lock(&gMPMixersLock);
    int idx = -1;
    for (int i = 0; i < kMPMaxMixers; i++) {
        if (gMPMixers[i].used && gMPMixers[i].unit == unit) {
            idx = i;
            break;
        }
    }
    if (idx < 0) {
        for (int i = 0; i < kMPMaxMixers; i++) {
            if (!gMPMixers[i].used) {
                idx = i;
                break;
            }
        }
    }
    if (idx >= 0) {
        gMPMixers[idx].unit = unit;
        gMPMixers[idx].order = ++gMPMixerOrder;
        gMPMixers[idx].used = YES;
        MPMixersRecomputeActiveLocked();
        MPLog(@"mixer initialized: %p order=%llu", unit, (unsigned long long)gMPMixerOrder);
    }
    pthread_mutex_unlock(&gMPMixersLock);
}

static void MPMixerRemove(AudioUnit unit) {
    if (!unit) return;
    pthread_mutex_lock(&gMPMixersLock);
    for (int i = 0; i < kMPMaxMixers; i++) {
        if (gMPMixers[i].used && gMPMixers[i].unit == unit) {
            gMPMixers[i].used = NO;
            gMPMixers[i].unit = NULL;
            MPMixersRecomputeActiveLocked();
            MPLog(@"mixer removed: %p", unit);
            break;
        }
    }
    pthread_mutex_unlock(&gMPMixersLock);
}

static void MPPitchDisposeLocked(void);
static BOOL MPPitchEnsureLocked(const AudioStreamBasicDescription *fmt, int layout, int cents);

static void MPProbeFormatOnControlQueue(AudioUnit unit, uint64_t epoch) {
    if (!unit) return;
    pthread_mutex_lock(&gMPPitchLock);

    // 确认该单元仍在混音单元表里（并且持有 gMPMixersLock 直到取完属性，
    // AudioComponentInstanceDispose 的 hook 会在释放前先拿这把锁并摘除，
    // 因此不会在已释放的 AudioUnit 上取属性）。
    pthread_mutex_lock(&gMPMixersLock);
    BOOL registered = NO;
    for (int i = 0; i < kMPMaxMixers; i++) {
        if (gMPMixers[i].used && gMPMixers[i].unit == unit) { registered = YES; break; }
    }
    if (!registered) {
        pthread_mutex_unlock(&gMPMixersLock);
        pthread_mutex_unlock(&gMPPitchLock);
        return;
    }

    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    UInt32 fsz = sizeof(f);
    OSStatus fs = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, 0, &f, &fsz);
    pthread_mutex_unlock(&gMPMixersLock);

    if (fs == noErr && fsz == sizeof(f)) {
        MPAudioLayout layout = MPAudioLayoutUnsupported;
        int ch = 0;
        if (MPLayoutFromFormat(&f, &layout, &ch)) {
            BOOL changed = !gMPFmtValid || (uintptr_t)unit != gMPFmtUnit ||
                           memcmp(&f, &gMPFmt, sizeof(f)) != 0;
            if (changed) {
                gMPFmt = f;
                gMPLayout = layout;
                gMPChannels = ch;
                gMPFmtValid = YES;
                gMPFmtUnit = (uintptr_t)unit;
                gMPFmtEpoch = epoch;
                MPPitchDisposeLocked();
                MPLog(@"probe: mixer fmt ok unit=%p sr=%.0f ch=%d layout=%d", unit, f.mSampleRate, ch, layout);
            } else {
                gMPFmtEpoch = epoch;
            }
            int cents = __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE);
            if (cents != 0) {
                if (!gMPPitchReady) {
                    MPPitchEnsureLocked(&gMPFmt, gMPLayout, cents);
                } else if (gMPPitchAU) {
                    AudioUnitSetParameter(gMPPitchAU, kNewTimePitchParam_Pitch,
                                          kAudioUnitScope_Global, 0, (Float32)cents, 0);
                    gMPAppliedCents = cents;
                }
            }
        } else {
            if (__atomic_fetch_add(&gMPProbeLogCount, 1, __ATOMIC_RELAXED) < 4) {
                MPLog(@"probe: unsupported fmt id=0x%x flags=0x%x ch=%u bpf=%u sr=%.0f",
                      (unsigned)f.mFormatID, (unsigned)f.mFormatFlags,
                      (unsigned)f.mChannelsPerFrame, (unsigned)f.mBytesPerFrame, f.mSampleRate);
            }
            gMPFmtValid = NO;
            gMPFmtUnit = (uintptr_t)unit;
            gMPFmtEpoch = epoch;
            gMPLayout = MPAudioLayoutUnsupported;
            MPPitchDisposeLocked();
        }
    } else {
        if (__atomic_fetch_add(&gMPProbeLogCount, 1, __ATOMIC_RELAXED) < 4) {
            MPLog(@"probe: GetProperty failed fs=%d fsz=%u", (int)fs, (unsigned)fsz);
        }
        gMPFmtValid = NO;
        gMPFmtUnit = (uintptr_t)unit;
        gMPFmtEpoch = epoch;
        gMPLayout = MPAudioLayoutUnsupported;
        MPPitchDisposeLocked();
    }
    pthread_mutex_unlock(&gMPPitchLock);
}

static void MPPitchDisposeLocked(void);
static void MPPitchDisposeLocked(void) {
    if (gMPPitchAU) {
        AudioUnit au = gMPPitchAU;
        gMPPitchAU = NULL;
        gMPPitchReady = NO;
        AudioUnitUninitialize(au);
        AudioComponentInstanceDispose(au);
        MPLog(@"pitch unit disposed");
    }
    gMPPitchReady = NO;
    gMPAppliedCents = 0;
}

static OSStatus MPPitchInputProc(void *refCon,
                                AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp,
                                UInt32 inBusNumber,
                                UInt32 inNumberFrames,
                                AudioBufferList *ioData);

static BOOL MPPitchEnsureLocked(const AudioStreamBasicDescription *fmt, int layout, int cents) {
    if (gMPPitchAU && gMPPitchReady) {
        return YES;
    }
    if (gMPPitchAU) {
        MPPitchDisposeLocked();
    }
    int ch = (int)fmt->mChannelsPerFrame;
    if (ch < 1 || ch > 2) return NO;

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType = kAudioUnitType_FormatConverter;
    desc.componentSubType = kAudioUnitSubType_NewTimePitch;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) {
        MPLog(@"pitch: component not found");
        return NO;
    }
    AudioUnit au = NULL;
    OSStatus st = AudioComponentInstanceNew(comp, &au);
    if (st != noErr || !au) {
        MPLog(@"pitch: instanceNew failed st=%d", (int)st);
        return NO;
    }

    AudioStreamBasicDescription a;
    memset(&a, 0, sizeof(a));
    a.mSampleRate = fmt->mSampleRate;
    a.mFormatID = kAudioFormatLinearPCM;
    a.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    a.mBytesPerPacket = sizeof(float);
    a.mFramesPerPacket = 1;
    a.mBytesPerFrame = sizeof(float);
    a.mChannelsPerFrame = (UInt32)ch;
    a.mBitsPerChannel = 32;

    st = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &a, sizeof(a));
    if (st == noErr) {
        st = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &a, sizeof(a));
    }
    UInt32 maxFrames = 4096;
    if (st == noErr) {
        st = AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));
    }
    if (st == noErr) {
        AURenderCallbackStruct cb;
        memset(&cb, 0, sizeof(cb));
        cb.inputProc = MPPitchInputProc;
        cb.inputProcRefCon = NULL;
        st = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    }
    if (st == noErr) {
        st = AudioUnitInitialize(au);
    }
    if (st != noErr) {
        MPLog(@"pitch: setup failed st=%d", (int)st);
        if (au) AudioComponentInstanceDispose(au);
        return NO;
    }

    AudioUnitSetParameter(au, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, 1.0f, 0);
    AudioUnitSetParameter(au, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, (Float32)cents, 0);

    gMPPitchAU = au;
    gMPPitchReady = YES;
    gMPAppliedCents = cents;
    gMPLayout = layout;
    gMPChannels = ch;
    gMPSampleTime = 0.0;
    MPLog(@"pitch ready: sr=%.0f ch=%d layout=%d cents=%d", a.mSampleRate, ch, layout, cents);
    return YES;
}

static OSStatus MPPitchInputProc(void *refCon,
                                AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp,
                                UInt32 inBusNumber,
                                UInt32 inNumberFrames,
                                AudioBufferList *ioData) {
    (void)refCon; (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
    if (!ioData) return noErr;
    for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
        AudioBuffer *b = &ioData->mBuffers[i];
        if (inNumberFrames == 0 || inNumberFrames > kMPMaxFrames) {
            if (b->mData && b->mDataByteSize > 0) {
                memset(b->mData, 0, b->mDataByteSize);
            }
            continue;
        }
        if (!b->mData) {
            if (i >= 2) continue;
            b->mData = gMPCallbackBuf[i];
            b->mDataByteSize = inNumberFrames * sizeof(float);
        }
        uint32_t cap = b->mDataByteSize / sizeof(float);
        uint32_t w = inNumberFrames < cap ? inNumberFrames : cap;
        uint32_t avail = ((int)i < gMPChannels) ? gMPFeedFrames : 0;
        uint32_t cpy = w < avail ? w : avail;
        float *dst = (float *)b->mData;
        if (cpy > 0 && i < 2) {
            memcpy(dst, gMPFeed[i], cpy * sizeof(float));
        }
        if (w > cpy) {
            memset(dst + cpy, 0, (w - cpy) * sizeof(float));
        }
    }
    return noErr;
}

static void MPPitchProcessLocked(AudioBufferList *ioData, UInt32 frames, const AudioTimeStamp *ts) {
    (void)ts;
    if (!gMPPitchReady || !gMPPitchAU || !ioData) return;
    if (frames == 0 || frames > kMPMaxFrames) return;

    // 1) 按当前缓冲布局把输入拍平到 gMPFeed（非交织 float32）
    BOOL ok = NO;
    switch (gMPLayout) {
        case MPAudioLayoutMonoFloat32: {
            if (ioData->mNumberBuffers >= 1) {
                AudioBuffer *b = &ioData->mBuffers[0];
                if (b->mData && b->mDataByteSize >= frames * sizeof(float)) {
                    memcpy(gMPFeed[0], b->mData, frames * sizeof(float));
                    ok = YES;
                }
            }
            break;
        }
        case MPAudioLayoutInterleavedStereoFloat32: {
            if (ioData->mNumberBuffers >= 1) {
                AudioBuffer *b = &ioData->mBuffers[0];
                if (b->mData && b->mDataByteSize >= frames * sizeof(float) * 2) {
                    const float *src = (const float *)b->mData;
                    float *l = gMPFeed[0];
                    float *r = gMPFeed[1];
                    for (UInt32 i = 0; i < frames; i++) {
                        l[i] = src[i * 2];
                        r[i] = src[i * 2 + 1];
                    }
                    ok = YES;
                }
            }
            break;
        }
        case MPAudioLayoutNonInterleavedStereoFloat32: {
            if (ioData->mNumberBuffers >= 2) {
                AudioBuffer *b0 = &ioData->mBuffers[0];
                AudioBuffer *b1 = &ioData->mBuffers[1];
                if (b0->mData && b1->mData &&
                    b0->mDataByteSize >= frames * sizeof(float) &&
                    b1->mDataByteSize >= frames * sizeof(float)) {
                    memcpy(gMPFeed[0], b0->mData, frames * sizeof(float));
                    memcpy(gMPFeed[1], b1->mData, frames * sizeof(float));
                    ok = YES;
                }
            }
            break;
        }
        default:
            break;
    }
    if (!ok) return;

    // 2) 更新音高参数（音分）
    int desired = __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE);
    if (desired != gMPAppliedCents) {
        AudioUnitSetParameter(gMPPitchAU, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, (Float32)desired, 0);
        gMPAppliedCents = desired;
    }

    gMPFeedFrames = frames;

    // 3) 渲染 AUNewTimePitch 到独立输出缓冲（不直接动原 ioData，失败时原音保留）
    MPABL2 out;
    memset(&out, 0, sizeof(out));
    out.list.mNumberBuffers = (UInt32)gMPChannels;
    AudioBuffer *ob = out.list.mBuffers;
    ob[0].mNumberChannels = 1;
    ob[0].mData = gMPOut[0];
    ob[0].mDataByteSize = frames * sizeof(float);
    if (gMPChannels == 2) {
        ob[1].mNumberChannels = 1;
        ob[1].mData = gMPOut[1];
        ob[1].mDataByteSize = frames * sizeof(float);
    }

    AudioTimeStamp outTS;
    memset(&outTS, 0, sizeof(outTS));
    outTS.mFlags = kAudioTimeStampSampleTimeValid;
    outTS.mSampleTime = gMPSampleTime;
    gMPSampleTime += frames;

    AudioUnitRenderActionFlags flags = 0;
    tMPInPitchRender++;
    OSStatus st = AudioUnitRender(gMPPitchAU, &flags, &outTS, 0, frames, &out.list);
    tMPInPitchRender--;
    if (st != noErr) return;

    // 4) 写回原 ioData 的布局
    switch (gMPLayout) {
        case MPAudioLayoutMonoFloat32: {
            AudioBuffer *b = &ioData->mBuffers[0];
            memcpy(b->mData, gMPOut[0], frames * sizeof(float));
            break;
        }
        case MPAudioLayoutInterleavedStereoFloat32: {
            AudioBuffer *b = &ioData->mBuffers[0];
            float *dst = (float *)b->mData;
            const float *l = gMPOut[0];
            const float *r = gMPOut[1];
            for (UInt32 i = 0; i < frames; i++) {
                dst[i * 2] = l[i];
                dst[i * 2 + 1] = r[i];
            }
            break;
        }
        case MPAudioLayoutNonInterleavedStereoFloat32: {
            AudioBuffer *b0 = &ioData->mBuffers[0];
            AudioBuffer *b1 = &ioData->mBuffers[1];
            memcpy(b0->mData, gMPOut[0], frames * sizeof(float));
            memcpy(b1->mData, gMPOut[1], frames * sizeof(float));
            break;
        }
        default:
            break;
    }
}

// 应用 UI 传来的半音数（音分计算在此）
static void MPControlSetSemitones(int semis) {
    semis = MPClampSemitones(semis);
    int cents = semis * 100;
    __atomic_store_n(&gMPDesiredCents, cents, __ATOMIC_RELEASE);

    if (cents == 0) {
        pthread_mutex_lock(&gMPPitchLock);
        MPPitchDisposeLocked();
        pthread_mutex_unlock(&gMPPitchLock);
        MPLog(@"control: semitones=0 (bypass)");
        return;
    }
    AudioUnit active = (AudioUnit)__atomic_load_n(&gMPActiveUnit, __ATOMIC_ACQUIRE);
    if (active) {
        uint64_t epoch = __atomic_load_n(&gMPActiveEpoch, __ATOMIC_ACQUIRE);
        MPProbeFormatOnControlQueue(active, epoch);
    }
    MPLog(@"control: semitones=%d cents=%d (%s)", semis, cents, gMPPitchReady ? "unit ready" : "deferred");
}

static int gMPNotifyToken = 0;

static void MPDaemonStartControl(void) {
    // 读取当前全局 state（例如 Music 进程先设置、或上次残留）
    uint64_t state = 0;
    int t = 0;
    if (notify_register_check(kMPNotifyName.UTF8String, &t) == NOTIFY_STATUS_OK) {
        notify_get_state(t, &state);
        notify_cancel(t);
    }
    int semis = MPClampSemitones((int)(int64_t)state);
    dispatch_queue_t q = dispatch_queue_create("com.hkx.musicpitch.control", DISPATCH_QUEUE_SERIAL);
    gMPControlQueue = q;
    dispatch_async(q, ^{
        MPControlSetSemitones(semis);
    });
    notify_register_dispatch(kMPNotifyName.UTF8String, &gMPNotifyToken, q, ^(int token) {
        uint64_t s = 0;
        if (notify_get_state(token, &s) != NOTIFY_STATUS_OK) return;
        int v = MPClampSemitones((int)(int64_t)s);
        MPControlSetSemitones(v);
    });
    MPLog(@"daemon control queue started, initial semitones=%d", semis);
}

// ---- AudioUnit life-cycle hooks：找到并跟踪系统混音用的 mcmx 单元 ----

%hookf(OSStatus, AudioUnitInitialize, AudioUnit unit) {
    OSStatus st = %orig;
    if (st == noErr && gMPIsDaemon) {
        MPMixerRegister(unit);
        AudioUnit active = (AudioUnit)__atomic_load_n(&gMPActiveUnit, __ATOMIC_ACQUIRE);
        int cents = __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE);
        if (active && cents != 0 && gMPControlQueue) {
            uint64_t epoch = __atomic_load_n(&gMPActiveEpoch, __ATOMIC_ACQUIRE);
            dispatch_async(gMPControlQueue, ^{
                MPProbeFormatOnControlQueue(active, epoch);
            });
        }
    }
    return st;
}

%hookf(OSStatus, AudioUnitUninitialize, AudioUnit unit) {
    // 先摘除再实际反初始化：保证控制队列 probe 不会操作正在销毁的单元
    if (gMPIsDaemon) MPMixerRemove(unit);
    OSStatus st = %orig;
    return st;
}

%hookf(OSStatus, AudioComponentInstanceDispose, AudioComponentInstance inst) {
    // 同上：先摘除（MPMixerRemove 只做指针比较，不访问该单元内部）
    if (gMPIsDaemon && inst) MPMixerRemove((AudioUnit)inst);
    OSStatus st = %orig;
    return st;
}

%hookf(OSStatus, AudioUnitRender, AudioUnit unit,
       AudioUnitRenderActionFlags *ioActionFlags,
       const AudioTimeStamp *inTimeStamp,
       UInt32 inBusNumber,
       UInt32 inNumberFrames,
       AudioBufferList *ioData) {
    OSStatus st = %orig;
    if (st != noErr || tMPInPitchRender || !gMPIsDaemon) return st;
    if (!unit || !ioData || inNumberFrames == 0 || inBusNumber != 0) return st;

    AudioUnit active = (AudioUnit)__atomic_load_n(&gMPActiveUnit, __ATOMIC_ACQUIRE);
    if (!active || unit != active) return st;

    int rc = __atomic_fetch_add(&gMPRenderLogCount, 1, __ATOMIC_RELAXED);
    if (rc < 6) {
        MPLog(@"render: active mixer unit=%p frames=%u desired=%d ready=%d fmtValid=%d fmtUnit=%p",
              unit, (unsigned)inNumberFrames,
              __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE),
              gMPPitchReady ? 1 : 0, gMPFmtValid ? 1 : 0, (void *)gMPFmtUnit);
    }

    // 实时线程：只读缓存状态；格式查询/AU 创建一律交给控制队列
    if (!(gMPFmtValid && gMPFmtUnit == (uintptr_t)unit)) {
        if (gMPControlQueue && __atomic_exchange_n(&gMPProbePending, 1, __ATOMIC_ACQ_REL) == 0) {
            uint64_t epoch = __atomic_load_n(&gMPActiveEpoch, __ATOMIC_ACQUIRE);
            dispatch_async(gMPControlQueue, ^{
                __atomic_store_n(&gMPProbePending, 0, __ATOMIC_RELEASE);
                MPProbeFormatOnControlQueue(unit, epoch);
            });
        }
        return st;
    }

    int cents = __atomic_load_n(&gMPDesiredCents, __ATOMIC_ACQUIRE);
    if (cents == 0) return st;

    if (pthread_mutex_trylock(&gMPPitchLock) != 0) return st;
    if ((AudioUnit)__atomic_load_n(&gMPActiveUnit, __ATOMIC_ACQUIRE) == unit &&
        gMPFmtValid && gMPFmtUnit == (uintptr_t)unit) {
        if (gMPPitchReady && gMPPitchAU) {
            MPPitchProcessLocked(ioData, inNumberFrames, inTimeStamp);
        }
    }
    pthread_mutex_unlock(&gMPPitchLock);
    return st;
}

// ============================================================================
//                              Music App overlay UI
// ============================================================================

@class MPFlutterController;

static MPFlutterController *gMPController = nil;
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

// 透明穿透容器：空白区域不拦截触摸，只有按钮/滑杆响应
@interface MPOverlayRootView : UIView
@end
@implementation MPOverlayRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

// 找 Music 当前前台场景里的宿主窗口（不自己新建 UIWindow，避免 iOS 17 场景生命周期冲突）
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

@interface MPFlutterController : NSObject
@property (nonatomic, weak) UIWindow *overlayWindow;
@property (nonatomic, strong) UIView *overlayRoot;
@property (nonatomic, strong) UIButton *entryButton;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIVisualEffectView *panel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UIButton *minusButton;
@property (nonatomic, strong) UIButton *plusButton;
@property (nonatomic, strong) UIButton *resetButton;
@property (nonatomic, assign) int semitones;
@end

@implementation MPFlutterController

- (instancetype)init {
    self = [super init];
    if (self) {
        _semitones = MPReadSemitones();
    }
    return self;
}

- (BOOL)buildUI {
    UIWindow *w = MPFindHostWindow();
    if (!w) return NO;
    self.overlayWindow = w;

    MPOverlayRootView *layerRoot = [[MPOverlayRootView alloc] initWithFrame:w.bounds];
    layerRoot.backgroundColor = UIColor.clearColor;
    layerRoot.userInteractionEnabled = YES;
    layerRoot.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [w addSubview:layerRoot];
    self.overlayRoot = layerRoot;

    UIView *root = layerRoot;
    CGRect bounds = root.bounds;

    // ---- 悬浮入口按钮 ----
    UIButton *entry = [UIButton buttonWithType:UIButtonTypeCustom];
    entry.frame = CGRectMake(bounds.size.width - 70, bounds.size.height * 0.40, 56, 56);
    entry.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.82];
    entry.layer.cornerRadius = 28;
    entry.layer.borderWidth = 1.0;
    entry.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    [entry setTitle:@"♯" forState:UIControlStateNormal];
    [entry setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    entry.titleLabel.font = [UIFont systemFontOfSize:25 weight:UIFontWeightSemibold];
    entry.accessibilityLabel = @"音乐音调";
    entry.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [entry addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [entry addGestureRecognizer:pan];

    // 小角标：当前半音数
    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(32, -4, 30, 17)];
    badge.text = @"";
    badge.textAlignment = NSTextAlignmentCenter;
    badge.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightBold];
    badge.textColor = UIColor.blackColor;
    badge.backgroundColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    badge.layer.cornerRadius = 8.5;
    badge.layer.masksToBounds = YES;
    badge.hidden = YES;
    [entry addSubview:badge];

    self.entryButton = entry;
    self.badgeLabel = badge;
    [root addSubview:entry];

    // ---- 调音面板 ----
    CGFloat pw = MIN(320.0, bounds.size.width - 28.0);
    CGFloat ph = 212.0;
    CGFloat px = (bounds.size.width - pw) * 0.5;
    CGFloat py = MAX(70.0, bounds.size.height * 0.135);

    UIBlurEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:effect];
    panel.frame = CGRectMake(px, py, pw, ph);
    panel.layer.cornerRadius = 26;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 0.6;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    panel.hidden = YES;
    panel.alpha = 0.0;
    self.panel = panel;
    [root addSubview:panel];

    UIView *content = panel.contentView;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 15, 150, 24)];
    title.text = @"音乐音调";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = UIColor.whiteColor;
    [content addSubview:title];

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeCustom];
    reset.frame = CGRectMake(pw - 100, 14, 46, 26);
    [reset setTitle:@"还原" forState:UIControlStateNormal];
    [reset setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.85] forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    reset.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    reset.layer.cornerRadius = 13;
    [reset addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    self.resetButton = reset;
    [content addSubview:reset];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(pw - 46, 12, 32, 30);
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.72] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [close addTarget:self action:@selector(hidePanel) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:close];

    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(20, 44, pw - 40, 40)];
    value.font = [UIFont systemFontOfSize:32 weight:UIFontWeightBold];
    value.textColor = UIColor.whiteColor;
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = 0.7;
    self.valueLabel = value;
    [content addSubview:value];

    UILabel *detail = [[UILabel alloc] initWithFrame:CGRectMake(20, 86, pw - 40, 18)];
    detail.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    detail.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    self.detailLabel = detail;
    [content addSubview:detail];

    UIButton *minus = [UIButton buttonWithType:UIButtonTypeCustom];
    minus.frame = CGRectMake(20, 120, 36, 36);
    [minus setTitle:@"−" forState:UIControlStateNormal];
    [minus setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    minus.titleLabel.font = [UIFont systemFontOfSize:25 weight:UIFontWeightMedium];
    minus.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    minus.layer.cornerRadius = 18;
    [minus addTarget:self action:@selector(minusTapped) forControlEvents:UIControlEventTouchUpInside];
    self.minusButton = minus;
    [content addSubview:minus];

    UIButton *plus = [UIButton buttonWithType:UIButtonTypeCustom];
    plus.frame = CGRectMake(pw - 56, 120, 36, 36);
    [plus setTitle:@"+" forState:UIControlStateNormal];
    [plus setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    plus.titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightMedium];
    plus.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    plus.layer.cornerRadius = 18;
    [plus addTarget:self action:@selector(plusTapped) forControlEvents:UIControlEventTouchUpInside];
    self.plusButton = plus;
    [content addSubview:plus];

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(64, 120, pw - 128, 36)];
    slider.minimumValue = (float)kMPMinSemitones;
    slider.maximumValue = (float)kMPMaxSemitones;
    slider.continuous = YES;
    slider.minimumTrackTintColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    self.slider = slider;
    [content addSubview:slider];

    UILabel *minLabel = [[UILabel alloc] initWithFrame:CGRectMake(64, 158, 40, 14)];
    minLabel.text = @"−12";
    minLabel.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium];
    minLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:minLabel];

    UILabel *midLabel = [[UILabel alloc] initWithFrame:CGRectMake((pw - 40) * 0.5, 158, 40, 14)];
    midLabel.text = @"0";
    midLabel.textAlignment = NSTextAlignmentCenter;
    midLabel.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium];
    midLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:midLabel];

    UILabel *maxLabel = [[UILabel alloc] initWithFrame:CGRectMake(pw - 104, 158, 40, 14)];
    maxLabel.text = @"+12";
    maxLabel.textAlignment = NSTextAlignmentRight;
    maxLabel.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium];
    maxLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:maxLabel];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, 184, pw - 32, 16)];
    hint.text = @"滑动调节 · 升调 / 降调不变速 · 0 为原调";
    hint.textAlignment = NSTextAlignmentCenter;
    hint.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.36];
    [content addSubview:hint];

    [self refreshUI];
    MPLog(@"UI ready bounds=%.0fx%.0f initial=%d host=%@", bounds.size.width, bounds.size.height, self.semitones, NSStringFromClass([w class]));
    return YES;
}

- (void)applySemitones:(int)semis notify:(BOOL)shouldNotify {
    semis = MPClampSemitones(semis);
    self.semitones = semis;
    if (shouldNotify) {
        MPWriteSemitones(semis);
        MPLog(@"UI set semitones=%d", semis);
    }
    [self refreshUI];
}

- (void)refreshUI {
    int s = self.semitones;
    if (self.slider.value != (float)s) {
        self.slider.value = (float)s;
    }
    if (s == 0) {
        self.valueLabel.text = @"原调";
        self.detailLabel.text = @"未改变音高（听原声）";
        self.badgeLabel.hidden = YES;
        self.resetButton.alpha = 0.38;
        self.resetButton.userInteractionEnabled = NO;
        self.entryButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    } else {
        self.valueLabel.text = [NSString stringWithFormat:@"%+d 半音", s];
        NSString *dir = s > 0 ? @"升高" : @"降低";
        self.detailLabel.text = [NSString stringWithFormat:@"C → %@ · %@ %d 个半音",
                                 MPNoteNameForShift(s), dir, abs(s)];
        self.badgeLabel.text = [NSString stringWithFormat:@"%+d", s];
        self.badgeLabel.hidden = NO;
        self.resetButton.alpha = 1.0;
        self.resetButton.userInteractionEnabled = YES;
        self.entryButton.layer.borderColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:0.82].CGColor;
    }
    self.minusButton.enabled = (s > kMPMinSemitones);
    self.plusButton.enabled = (s < kMPMaxSemitones);
    self.minusButton.alpha = self.minusButton.enabled ? 1.0 : 0.35;
    self.plusButton.alpha = self.plusButton.enabled ? 1.0 : 0.35;
}

- (void)showPanel {
    self.panel.hidden = NO;
    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.panel.alpha = 1.0;
    } completion:nil];
}

- (void)hidePanel {
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.panel.alpha = 0.0;
    } completion:^(BOOL finished) {
        self.panel.hidden = YES;
    }];
}

- (void)togglePanel {
    if (self.panel.hidden) {
        [self showPanel];
    } else {
        [self hidePanel];
    }
}

- (void)resetTapped {
    [self applySemitones:0 notify:YES];
}

- (void)minusTapped {
    [self applySemitones:self.semitones - 1 notify:YES];
}

- (void)plusTapped {
    [self applySemitones:self.semitones + 1 notify:YES];
}

- (void)sliderChanged:(UISlider *)slider {
    int s = (int)lroundf(slider.value);
    [self applySemitones:s notify:YES];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *parent = v.superview;
    if (!parent) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:v];
    }
    CGPoint t = [pan translationInView:parent];
    CGPoint c = v.center;
    c.x += t.x;
    c.y += t.y;
    CGFloat halfW = v.bounds.size.width * 0.5;
    CGFloat halfH = v.bounds.size.height * 0.5;
    c.x = MAX(halfW + 6.0, MIN(parent.bounds.size.width - halfW - 6.0, c.x));
    c.y = MAX(halfH + 54.0, MIN(parent.bounds.size.height - halfH - 34.0, c.y));
    v.center = c;
    [pan setTranslation:CGPointZero inView:parent];
}

@end

static BOOL MPStartMusicUI(void) {
    if (gMPController) return YES;
    @try {
        MPFlutterController *c = [[MPFlutterController alloc] init];
        if ([c buildUI]) {
            gMPController = c;
            return YES;
        }
        if (c.overlayRoot) [c.overlayRoot removeFromSuperview];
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
        if ([proc isEqualToString:@"mediaserverd"] || [proc isEqualToString:@"mediaplaybackd"]) {
            gMPIsDaemon = YES;
            MPLog(@"loaded into %@", proc);
            MPDaemonStartControl();
        } else if ([proc isEqualToString:@"Music"]) {
            gMPIsMusic = YES;
            MPLog(@"loaded into Music");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MPTryStartMusicUI(0);
            });
        }
    }
}
