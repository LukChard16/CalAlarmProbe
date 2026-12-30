// CalAlarmProbe 0.1.6
//
// 0.1.5 实测：40 秒曲线完整跑完，稍后提醒也重新渐强；但两件事没解决：
//   1) 日志里的 vol 是「算出来的值」，不是 player.volume 的读回值 —— 无法证明设置真的生效
//   2) 稍后提醒再响，听感像从 30% 起步，不是 1%
//   3) 播放被停掉（snooze/来电/中断）后，定时器仍会对旧播放器空写 40 秒
//
// 0.1.6 改动：
//   A. 每 2 秒同时打印 set（要写的值）与 read（player.volume 真实读回值）
//   B. _initiate 原函数返回后复核：播放器被换掉 -> 重新接管；音量被冲掉 -> 重写并把 t 归零
//   C. 一停就收工：player paused / currentItem 消失 / 音频会话中断，立刻取消定时器
//   D. 外部 setVolume 分级：低于曲线值 40% 视为静音意图，放行并收工；高于曲线才挡
//
// 0.1.4 实测：从很轻开始，但升到约 30% 就停住不动。
//
// 根因（数字与两次实测都吻合）：
//   铃声素材 = 13.55 秒，原生 ramp 挂在单个音频条目上，条目播完就停在当时的增益。
//   40 秒 ramp -> 13.55 / 40 = 33.9%，正好是听到的「30% 停住」。
//   20 秒 ramp -> 13.55 / 20 = 67.8%，早已超过「听感正常」的 20%，所以 0.1.3 觉得 4 秒就到顶。
//   结论：原生 ramp 在循环铃声上天生跨不过条目边界，调时长治不好。
//
// 0.1.5：
//   1) 对闹钟把原生 ramp 时长返回 0，彻底关掉它，避免两套增益叠加。
//   2) 直接驱动 TLAlertQueuePlayerController 的 _queuePlayer.volume（播放器自身的软件增益）：
//      - 20ms 一拍，mach_absolute_time 计算真实经过时间，不累加、不漂移
//      - 等 dB 曲线：-40dB（振幅 1%）-> 0dB（振幅 100%），每拍约 0.02dB，听不出台阶
//      - 目标值取系统原本写进播放器的音量，绝不放大到用户设定之上
//      - 与音频条目循环完全无关，跨循环继续上升
//   3) 新增 -[AVPlayer setVolume:] 观察点：外部若改音量，记下数值并保持当前曲线值
//   4) 每 2 秒写一行 RAMP 日志，能直接看到 t 与 vol 的对应关系
//
// 安全阀不变：只有 type==13 且非预览才接管；计时器(14)、紧急(18)、SOS(22)、
// 通知、来电一律原样放行。不碰系统音量，不碰其他播放器。

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach/mach_time.h>
#import <math.h>
#import <stdio.h>
#import <stdarg.h>
#import <unistd.h>

static const NSInteger kCAPTypeAlarm = 13;   // TLAlertTypeAlarm
static const double kCAPDefaultRampSeconds = 40.0;

#pragma mark - 日志

static void CAPLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"[%@][pid %d] %@\n",
                      [NSDate date], getpid(), body];
    const char *utf8 = line.UTF8String;
    if (!utf8) return;

    const char *paths[] = {
        "/var/mobile/Library/CalAlarmProbe.log",
        "/var/mobile/Media/CalAlarmProbe.log",
    };
    for (int i = 0; i < 2; i++) {
        FILE *f = fopen(paths[i], "a");
        if (f) {
            fputs(utf8, f);
            fclose(f);
            return;
        }
    }
}

#pragma mark - 时间与曲线

static double CAPNow(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e9;
}

// 等 dB 曲线：t=0 时 -40dB（振幅 1%），t=T 时 0dB（振幅 100%）
static float CAPCurve(double t, double total) {
    if (t <= 0.0) return 0.01f;
    if (t >= total) return 1.0f;
    double db = -40.0 * (1.0 - t / total);
    return (float)pow(10.0, db / 20.0);
}

#pragma mark - 配置读取

// 每次响铃都重新读，用户改完 plist 下一次响铃即生效
static double CAPRampSeconds(void) {
    double v = kCAPDefaultRampSeconds;
    @try {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                           @"/var/mobile/Library/CalAlarmProbe.plist"];
        if ([d isKindOfClass:[NSDictionary class]]) {
            id x = d[@"RampSeconds"];
            if ([x isKindOfClass:[NSNumber class]]) {
                double n = [x doubleValue];
                if (n >= 1.0 && n <= 300.0) v = n;
            }
        }
    } @catch (__unused NSException *e) {}
    return v;
}

#pragma mark - 身份判定

static NSNumber *CAPTypeOf(id obj) {
    if (!obj) return nil;
    @try {
        id v = [obj valueForKey:@"type"];
        if ([v isKindOfClass:[NSNumber class]]) return v;
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL CAPIsAlarmType(NSNumber *type) {
    return (type != nil && type.integerValue == kCAPTypeAlarm);
}

static BOOL CAPIsPreview(id config) {
    @try {
        id v = [config valueForKey:@"forPreview"];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - 配置转储（仅首次闹钟播放）

static int gCAPDumpCount = 0;

static void CAPDumpConfiguration(id config) {
    if (!config || gCAPDumpCount >= 2) return;
    gCAPDumpCount++;
    CAPLog(@"---- config dump #%d class=%@ ----", gCAPDumpCount, NSStringFromClass([config class]));
    @try {
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList([config class], &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *name = property_getName(props[i]);
            NSString *val = @"?";
            @try {
                id v = [config valueForKey:[NSString stringWithUTF8String:name]];
                val = v ? [v description] : @"(nil)";
                if (val.length > 100) val = [[val substringToIndex:100] stringByAppendingString:@"..."];
            } @catch (__unused NSException *e) {
                val = @"<err>";
            }
            CAPLog(@"  %s = %@", name, val);
        }
        free(props);
    } @catch (__unused NSException *e) {}
    CAPLog(@"---- dump end ----");
}

#pragma mark - Hook 工具

static IMP CAPHookInstance(Class cls, SEL sel, IMP newImp) {
    if (!cls) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    IMP old = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(cls, sel, newImp, types)) {
        return old;
    }
    return method_setImplementation(m, newImp);
}

static IMP CAPHookClass(Class cls, SEL sel, IMP newImp) {
    if (!cls) return NULL;
    Class meta = object_getClass(cls);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NULL;
    IMP old = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(meta, sel, newImp, types)) {
        return old;
    }
    return method_setImplementation(m, newImp);
}

#pragma mark - 自己驱动的音量曲线

static AVPlayer *gCAPRampPlayer = nil;          // 当前被接管的播放器
static dispatch_source_t gCAPRampTimer = nil;   // 20ms 定时器
static dispatch_queue_t gCAPRampQueue = nil;    // 串行队列，所有曲线状态都在这里改
static double gCAPRampStart = 0.0;              // mach 时间（秒）
static double gCAPRampTotal = 40.0;             // 渐强总时长
static float  gCAPRampTarget = 1.0f;            // 系统原本写进播放器的目标音量
static float  gCAPRampLast = 0.0f;              // 上一次写入的曲线值
static BOOL   gCAPRampSetting = NO;             // 正在写自己的值，放过 setVolume:
static int    gCAPLastLoggedSecond = -1;

static double gCAPLastPlayAt = 0.0;             // 最近一次 TLAlert play 的时刻，用于量 initiate 延迟

static BOOL   gCAPAlarmArmed = NO;
static double gCAPArmedAt = 0.0;

static dispatch_queue_t CAPRampQueue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gCAPRampQueue = dispatch_queue_create("com.123bnb.calalarmprobe.ramp",
                                              DISPATCH_QUEUE_SERIAL);
    });
    return gCAPRampQueue;
}

// 收工：取消定时器、放开播放器，不再对它写任何东西。
// 必须在 CAPRampQueue 上调用（或在持有该队列的同步块里调用）。
static void CAPStopRampLocked(NSString *reason) {
    dispatch_source_t src = gCAPRampTimer;
    AVPlayer *player = gCAPRampPlayer;
    gCAPRampTimer = nil;
    gCAPRampPlayer = nil;
    float read = player ? player.volume : -1.0f;
    if (src) dispatch_source_cancel(src);
    CAPLog(@"RAMP stop (%@) read=%.4f", reason, read);
}

static void CAPRampTick(void) {
    dispatch_source_t src = gCAPRampTimer;
    AVPlayer *player = gCAPRampPlayer;
    if (!src || !player) return;

    double t = CAPNow() - gCAPRampStart;
    double total = gCAPRampTotal;

    // 一停就收工。给播放器 0.8 秒启动时间，避免刚 initiate 还没开播就误判。
    // waitingToPlayAtSpecifiedRate 不算停（那是在缓冲/等待会话激活），只认 paused。
    if (t > 0.8) {
        if (player.currentItem == nil) {
            CAPStopRampLocked(@"item gone");
            return;
        }
        if (player.timeControlStatus == AVPlayerTimeControlStatusPaused) {
            CAPStopRampLocked(@"paused");
            return;
        }
    }

    if (t >= total) {
        gCAPRampSetting = YES;
        player.volume = gCAPRampTarget;
        gCAPRampSetting = NO;
        gCAPRampLast = gCAPRampTarget;
        CAPLog(@"RAMP done t=%.2fs set=%.3f read=%.3f target=%.3f",
               t, gCAPRampTarget, player.volume, gCAPRampTarget);
        gCAPRampPlayer = nil;
        gCAPRampTimer = nil;
        dispatch_source_cancel(src);
        return;
    }

    float v = gCAPRampTarget * CAPCurve(t, total);
    gCAPRampSetting = YES;
    player.volume = v;
    gCAPRampSetting = NO;
    gCAPRampLast = v;

    int sec = (int)t;
    if (sec != gCAPLastLoggedSecond) {
        gCAPLastLoggedSecond = sec;
        if ((sec % 2) == 0) {
            double db = 20.0 * log10((double)v / (double)gCAPRampTarget);
            // read 是写完立刻读回来的值。若 read 明显偏离 set，说明设置没有真正落到播放器。
            CAPLog(@"RAMP t=%ds set=%.4f read=%.4f (%.1f dB)",
                   sec, v, player.volume, db);
        }
    }
}

static void CAPStartRamp(AVPlayer *player) {
    if (!player) return;

    // 先取系统原本的目标音量（正常应为 1.0；若策略给的是别的值，就跟它走，绝不越界）
    float target = player.volume;
    if (!(target > 0.05f)) {
        CAPLog(@"WARN player.volume=%.3f, fallback target=1.0", target);
        target = 1.0f;
    }
    double total = CAPRampSeconds();

    dispatch_sync(CAPRampQueue(), ^{
        if (gCAPRampTimer) {
            dispatch_source_cancel(gCAPRampTimer);
            gCAPRampTimer = nil;
        }

        gCAPRampPlayer = player;
        gCAPRampTotal = total;
        gCAPRampStart = CAPNow();
        gCAPRampTarget = target;
        gCAPRampLast = target * 0.01f;
        gCAPLastLoggedSecond = -1;

        gCAPRampSetting = YES;
        player.volume = gCAPRampLast;
        gCAPRampSetting = NO;

        CAPLog(@"RAMP start dur=%.1fs curve=-40dB..0dB target=%.3f startVol=%.4f hasItem=%d player=%@",
               total, target, gCAPRampLast, player.currentItem != nil, NSStringFromClass([player class]));

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                         CAPRampQueue());
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)),
                                  (uint64_t)(20 * NSEC_PER_MSEC),
                                  (uint64_t)(5 * NSEC_PER_MSEC));
        dispatch_source_set_event_handler(timer, ^{
            CAPRampTick();
        });
        gCAPRampTimer = timer;
        dispatch_resume(timer);
    });
}

// 找到控制器持有的 AVQueuePlayer。ivar 名已从 ToneLibrary 元数据确认：_queuePlayer
static AVPlayer *CAPFindPlayer(id controller) {
    Ivar iv = class_getInstanceVariable([controller class], "_queuePlayer");
    if (iv) {
        id v = object_getIvar(controller, iv);
        if ([v isKindOfClass:[AVPlayer class]]) {
            CAPLog(@"found _queuePlayer -> %@", NSStringFromClass([v class]));
            return (AVPlayer *)v;
        }
    }

    Class cls = [controller class];
    while (cls && cls != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *tn = ivar_getTypeEncoding(ivars[i]);
            if (!tn || tn[0] != '@') continue;
            id v = object_getIvar(controller, ivars[i]);
            if ([v isKindOfClass:[AVPlayer class]]) {
                CAPLog(@"found player ivar %s -> %@",
                       ivar_getName(ivars[i]), NSStringFromClass([v class]));
                free(ivars);
                return (AVPlayer *)v;
            }
        }
        if (ivars) free(ivars);
        cls = class_getSuperclass(cls);
    }
    return nil;
}

static void CAPArm(void) {
    gCAPAlarmArmed = YES;
    gCAPArmedAt = CAPNow();
}

#pragma mark - 挂点 A：响铃事件（仅日志）

typedef struct {
    Class cls;
    IMP   orig;
} CAPOrigEntry;

static CAPOrigEntry gCAPOrig[8];
static int gCAPOrigCount = 0;

static IMP CAPOrigFor(id self) {
    for (int i = 0; i < gCAPOrigCount; i++) {
        if ([self isKindOfClass:gCAPOrig[i].cls]) return gCAPOrig[i].orig;
    }
    return NULL;
}

static void cap_didFireAlarm(id self, SEL _cmd, id source, id alarm, unsigned long triggerType) {
    CAPLog(@"ALARM-FIRED class=%@ trigger=%lu alarm=%@",
           NSStringFromClass([self class]), (unsigned long)triggerType, alarm);
    IMP orig = CAPOrigFor(self);
    if (orig) ((void (*)(id, SEL, id, id, unsigned long))orig)(self, _cmd, source, alarm, triggerType);
}

static int CAPHookAlarmFire(void) {
    // 白名单：只碰 MobileTimer 自己的类。绝不遍历全部类——
    // class_getInstanceMethod 会触发 +initialize，UIKit 类在 dyld 阶段初始化必崩。
    NSArray<NSString *> *whitelist = @[@"MTAlarmScheduler", @"MTAlarmServer"];
    SEL sel = NSSelectorFromString(@"source:didFireAlarm:triggerType:");

    int hooked = 0;
    for (NSString *name in whitelist) {
        Class cls = objc_getClass(name.UTF8String);
        if (!cls) {
            CAPLog(@"MISS class %@", name);
            continue;
        }
        unsigned int mcount = 0;
        Method *methods = class_copyMethodList(cls, &mcount);
        BOOL owns = NO;
        for (unsigned int j = 0; j < mcount; j++) {
            if (method_getName(methods[j]) == sel) { owns = YES; break; }
        }
        if (methods) free(methods);
        if (!owns) {
            CAPLog(@"MISS %@ does not implement didFireAlarm", name);
            continue;
        }

        IMP old = CAPHookInstance(cls, sel, (IMP)cap_didFireAlarm);
        if (old) {
            if (gCAPOrigCount < 8) {
                gCAPOrig[gCAPOrigCount].cls = cls;
                gCAPOrig[gCAPOrigCount].orig = old;
                gCAPOrigCount++;
            }
            hooked++;
            CAPLog(@"hooked didFireAlarm on %@", name);
        }
    }
    return hooked;
}

#pragma mark - 挂点 B：播放入口（身份 + 布防）

static void (*cap_origPlay)(id, SEL, id);

static void cap_play(id self, SEL _cmd, id completion) {
    @try {
        id config = nil;
        @try { config = [self valueForKey:@"configuration"]; } @catch (__unused NSException *e) {}

        NSNumber *type = CAPTypeOf(self);
        if (!type && config) type = CAPTypeOf(config);

        if (CAPIsAlarmType(type)) {
            BOOL preview = CAPIsPreview(config);
            gCAPLastPlayAt = CAPNow();
            CAPDumpConfiguration(config);
            CAPLog(@"PLAY alarm type=%@ preview=%d", type, preview ? 1 : 0);
        } else {
            CAPLog(@"SKIP play type=%@", type ?: @"(nil)");
        }
    } @catch (NSException *e) {
        CAPLog(@"HOOK play exception: %@", e.reason);
    }
    if (cap_origPlay) cap_origPlay(self, _cmd, completion);
}

#pragma mark - 挂点 C：关掉原生 ramp，改为布防

static double (*cap_origRampDur)(id, SEL, id, id, double);

static double cap_rampDur(id self, SEL _cmd, id alert, id env, double toneDuration) {
    @try {
        id config = nil;
        @try { config = [alert valueForKey:@"configuration"]; } @catch (__unused NSException *e) {}

        NSNumber *type = CAPTypeOf(alert);
        if (!type && config) type = CAPTypeOf(config);
        BOOL preview = CAPIsPreview(config);

        if (CAPIsAlarmType(type) && !preview) {
            CAPArm();
            CAPLog(@"SET rampDuration type=%@ tone=%.2f -> 0.0 (native off, own ramp)",
                   type, toneDuration);
            return 0.0;
        }
        double orig = cap_origRampDur ? cap_origRampDur(self, _cmd, alert, env, toneDuration) : 0.0;
        CAPLog(@"SKIP rampDuration type=%@ preview=%d tone=%.2f -> orig %.3f",
               type ?: @"(nil)", preview ? 1 : 0, toneDuration, orig);
        return orig;
    } @catch (__unused NSException *e) {}
    return cap_origRampDur ? cap_origRampDur(self, _cmd, alert, env, toneDuration) : 0.0;
}

#pragma mark - 挂点 D：播放初始化前接管播放器

static void (*cap_origInitiate)(id, SEL, id, double);

static void cap_initiate(id self, SEL _cmd, id desc, double duration) {
    // rampDuration -> initiate 之间只隔毫秒级，5 秒窗口足够，且不会误伤别的提示音
    BOOL armed = gCAPAlarmArmed && (CAPNow() - gCAPArmedAt < 5.0);
    gCAPAlarmArmed = NO;

    double sincePlay = (gCAPLastPlayAt > 0.0) ? (CAPNow() - gCAPLastPlayAt) : -1.0;

    AVPlayer *player = nil;
    if (armed) {
        player = CAPFindPlayer(self);
        if (player) {
            CAPLog(@"OBS initiate duration=%.3f armed=1 playerVol=%.3f hasItem=%d play+%.2fs",
                   duration, player.volume, player.currentItem != nil, sincePlay);
            // 在 original 之前把音量压到 1%，避免 play 的那一瞬间满音量
            CAPStartRamp(player);
        } else {
            CAPLog(@"OBS initiate duration=%.3f armed=1, no player yet play+%.2fs",
                   duration, sincePlay);
        }
    } else {
        CAPLog(@"OBS initiate duration=%.3f armed=0 play+%.2fs", duration, sincePlay);
    }

    if (cap_origInitiate) cap_origInitiate(self, _cmd, desc, duration);

    // 原函数返回后复核：播放器可能被换掉，或音量在开播瞬间被冲回 1.0。
    // 这是「稍后提醒像从 30% 起步」的头号嫌疑，必须留下证据。
    if (armed) {
        AVPlayer *after = CAPFindPlayer(self);
        if (!after) {
            CAPLog(@"CHECK after initiate: no player");
        } else if (after != player) {
            CAPLog(@"REARM player replaced after initiate -> restart");
            CAPStartRamp(after);
        } else {
            float read = after.volume;
            float expect = gCAPRampLast;
            if (fabsf(read - expect) > 0.02f) {
                CAPLog(@"REARM volume drifted read=%.4f expect=%.4f -> rewrite, t reset",
                       read, expect);
                dispatch_sync(CAPRampQueue(), ^{
                    gCAPRampStart = CAPNow();
                    gCAPRampSetting = YES;
                    after.volume = gCAPRampLast;
                    gCAPRampSetting = NO;
                });
            } else {
                CAPLog(@"CHECK after initiate ok read=%.4f hasItem=%d",
                       read, after.currentItem != nil);
            }
        }
    }
}

#pragma mark - 挂点 E：观察原生 ramp（0.1.5 起闹钟不再走这里）

static void (*cap_origSetRate)(id, SEL, float, CMTime);

static void cap_setRate(id self, SEL _cmd, float rate, CMTime t) {
    @try {
        double secs = CMTimeGetSeconds(t);
        float vol = 0.0f;
        @try { vol = [(AVPlayer *)self volume]; } @catch (__unused NSException *e) {}
        CAPLog(@"OBS AVPlayer setRate=%.2f ramp=%.3fs volume=%.3f", rate, secs, vol);
    } @catch (__unused NSException *e) {}
    if (cap_origSetRate) cap_origSetRate(self, _cmd, rate, t);
}

#pragma mark - 挂点 F：外部改音量时保持曲线

static void (*cap_origSetVolume)(id, SEL, float);

static void cap_setVolume(id self, SEL _cmd, float v) {
    if (!gCAPRampSetting && self == gCAPRampPlayer && gCAPRampTimer) {
        if (v < gCAPRampLast * 0.4f) {
            // 明显低于曲线值：系统要静音或压低（来电、音频中断、系统级静音）。
            // 放行这次写入，并立刻收工，绝不在通话期间继续驱动音量。
            CAPLog(@"RAMP release external setVolume=%.4f << set=%.4f -> stop",
                   v, gCAPRampLast);
            dispatch_async(CAPRampQueue(), ^{
                if (self == gCAPRampPlayer && gCAPRampTimer) {
                    CAPStopRampLocked(@"external mute");
                }
            });
        } else {
            CAPLog(@"BLOCK external setVolume=%.4f -> keep %.4f", v, gCAPRampLast);
            v = gCAPRampLast;
        }
    }
    if (cap_origSetVolume) cap_origSetVolume(self, _cmd, v);
}

#pragma mark - 来电/音频中断监听

static id gCAPInterruptObserver = nil;

static void CAPInstallInterruptionObserver(void) {
    if (gCAPInterruptObserver) return;
    @try {
        gCAPInterruptObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
            if (type == AVAudioSessionInterruptionTypeBegan) {
                CAPLog(@"session interruption began");
                dispatch_async(CAPRampQueue(), ^{
                    if (gCAPRampTimer) CAPStopRampLocked(@"session interrupted");
                });
            }
        }];
        CAPLog(@"installed AVAudioSession interruption observer");
    } @catch (NSException *e) {
        CAPLog(@"MISS interruption observer: %@", e.reason);
    }
}

#pragma mark - 安装

static BOOL gCAPInstalled = NO;

static BOOL CAPInstall(void) {
    if (gCAPInstalled) return YES;

    BOOL core = YES;

    Class alertCls = objc_getClass("TLAlert");
    if (alertCls) {
        IMP old = CAPHookInstance(alertCls, @selector(playWithCompletionHandler:), (IMP)cap_play);
        if (old) {
            cap_origPlay = (void (*)(id, SEL, id))old;
            CAPLog(@"installed -[TLAlert playWithCompletionHandler:]");
        } else {
            core = NO;
            CAPLog(@"MISS -[TLAlert playWithCompletionHandler:]");
        }
    } else {
        core = NO;
        CAPLog(@"MISS class TLAlert");
    }

    Class ctrlCls = objc_getClass("TLAlertQueuePlayerController");
    if (ctrlCls) {
        SEL selDur = NSSelectorFromString(@"_audioVolumeRampingDurationForAlert:externalEnvironmentValues:toneAssetDuration:");
        IMP oldDur = CAPHookClass(ctrlCls, selDur, (IMP)cap_rampDur);
        if (oldDur) {
            cap_origRampDur = (double (*)(id, SEL, id, id, double))oldDur;
            CAPLog(@"installed +[TLAlertQueuePlayerController _audioVolumeRampingDurationForAlert:...]");
        } else {
            core = NO;
            CAPLog(@"MISS +[TLAlertQueuePlayerController _audioVolumeRampingDurationForAlert:...]");
        }

        SEL selInit = NSSelectorFromString(@"_initiateAudioPlaybackForStateDescriptor:audioVolumeRampingDuration:");
        IMP oldInit = CAPHookInstance(ctrlCls, selInit, (IMP)cap_initiate);
        if (oldInit) {
            cap_origInitiate = (void (*)(id, SEL, id, double))oldInit;
            CAPLog(@"installed -[TLAlertQueuePlayerController _initiateAudioPlaybackForStateDescriptor:...]");
        } else {
            core = NO;
            CAPLog(@"MISS -[TLAlertQueuePlayerController _initiateAudioPlaybackForStateDescriptor:...]");
        }
    } else {
        core = NO;
        CAPLog(@"MISS class TLAlertQueuePlayerController");
    }

    Class playerCls = objc_getClass("AVPlayer");
    if (playerCls) {
        SEL selRate = NSSelectorFromString(@"setRate:withVolumeRampDuration:");
        IMP oldRate = CAPHookInstance(playerCls, selRate, (IMP)cap_setRate);
        if (oldRate) {
            cap_origSetRate = (void (*)(id, SEL, float, CMTime))oldRate;
            CAPLog(@"installed -[AVPlayer setRate:withVolumeRampDuration:]");
        } else {
            CAPLog(@"MISS -[AVPlayer setRate:withVolumeRampDuration:]");
        }

        IMP oldVol = CAPHookInstance(playerCls, @selector(setVolume:), (IMP)cap_setVolume);
        if (oldVol) {
            cap_origSetVolume = (void (*)(id, SEL, float))oldVol;
            CAPLog(@"installed -[AVPlayer setVolume:]");
        } else {
            CAPLog(@"MISS -[AVPlayer setVolume:]");
        }
    }

    // 响铃事件：只做日志，不参与任何判定；只装一次
    static BOOL fireHooked = NO;
    if (!fireHooked) {
        int fired = CAPHookAlarmFire();
        CAPLog(@"didFireAlarm hooked classes=%d", fired);
        fireHooked = (fired > 0);
    }

    CAPInstallInterruptionObserver();

    gCAPInstalled = core;
    return core;
}

static void CAPRetry(int remain) {
    if (CAPInstall() || remain <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CAPRetry(remain - 1);
    });
}

__attribute__((constructor))
static void CAPInit(void) {
    @autoreleasepool {
        CAPLog(@"==== CalAlarmProbe 0.1.6 | %@ | pid %d ====",
               [[NSProcessInfo processInfo] processName], getpid());
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!CAPInstall()) {
                CAPRetry(10);
            }
        });
    }
}
