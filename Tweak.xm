#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <objc/runtime.h>
#import <substrate.h>

// 日志宏。统一走 NSLog，方便 `log stream --predicate 'process == "LNVideo"'` 过滤。
// ★ 之前只在代码里用了 NTSLog 却忘了定义 → 编译报 "undeclared identifier"。
#define NTSLog(fmt, ...) NSLog((@"[GuanghuanPiP] " fmt), ##__VA_ARGS__)



// 全局PiP控制器缓存
// ★ key 用 NSValue 包 UIView* —— ObjC 字典不接受裸对象指针作 key
static NSMutableDictionary<NSValue*, AVPictureInPictureController*> *gPiPControllers = nil;

// 判断一个视图是否为视频播放器层
static BOOL NTSIsVideoPlayerLayer(UIView *view) {
    if (!view) return NO;
    NSString *className = NSStringFromClass([view class]);
    // 匹配已知的播放器层类名
    if ([className containsString:@"Player"] || [className containsString:@"Video"] ||
        [className containsString:@"VOD"] || [className containsString:@"Aliyun"] ||
        [className containsString:@"Alivc"] || [className containsString:@"VH"] ||
        [className containsString:@"YG"] || [className containsString:@"XE"] ||
        [className containsString:@"Layer"]) {
        return YES;
    }
    // 如果是AVPlayerLayer或子类
    if ([view isKindOfClass:[AVPlayerLayer class]]) {
        return YES;
    }
    return NO;
}

// 获取视图关联的AVPlayer
static AVPlayer *NTSGetPlayerFromView(UIView *view) {
    if (!view) return nil;

    // 如果是AVPlayerLayer，直接取player
    if ([view isKindOfClass:[AVPlayerLayer class]]) {
        return [(AVPlayerLayer *)view player];
    }

    // 尝试通过KVC获取player属性
    @try {
        id player = [view valueForKey:@"player"];
        if ([player isKindOfClass:[AVPlayer class]]) {
            return player;
        }
    } @catch (NSException *e) {}

    // 向上查找父视图
    UIView *superview = view.superview;
    while (superview) {
        @try {
            id player = [superview valueForKey:@"player"];
            if ([player isKindOfClass:[AVPlayer class]]) {
                return player;
            }
        } @catch (NSException *e) {}
        superview = superview.superview;
    }

    return nil;
}

// 为视图创建/获取PiP控制器
static AVPictureInPictureController *NTSGetOrCreatePiPController(UIView *view) {
    if (!gPiPControllers) {
        gPiPControllers = [NSMutableDictionary dictionary];
    }

    AVPictureInPictureController *pip = gPiPControllers[[NSValue valueWithPointer:(__bridge void *)view]];
    if (pip) return pip;

    AVPlayer *player = NTSGetPlayerFromView(view);
    if (!player) return nil;

    AVPlayerLayer *playerLayer = nil;
    if ([view isKindOfClass:[AVPlayerLayer class]]) {
        playerLayer = (AVPlayerLayer *)view;
    } else {
        // 查找子视图中的AVPlayerLayer
        for (UIView *sub in view.subviews) {
            if ([sub isKindOfClass:[AVPlayerLayer class]]) {
                playerLayer = (AVPlayerLayer *)sub;
                break;
            }
        }
    }

    if (!playerLayer) return nil;

    // 检查是否支持PiP
    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        return nil;
    }

    pip = [[AVPictureInPictureController alloc] initWithPlayerLayer:playerLayer];
    if (!pip) return nil;

    // ★ canStartPictureInPictureAutomaticallyFromInline 是 iOS 14.2+ 的 API，
    //   而部署目标是 14.0 —— 必须包在 @available 里，否则 -Werror 直接编译失败。
    if (@available(iOS 14.2, *)) {
        pip.canStartPictureInPictureAutomaticallyFromInline = YES;
    }
    pip.requiresLinearPlayback = NO;

    gPiPControllers[[NSValue valueWithPointer:(__bridge void *)view]] = pip;
    return pip;
}

// 尝试启动PiP
static void NTSTryStartPiP(UIView *view) {
    AVPictureInPictureController *pip = NTSGetOrCreatePiPController(view);
    if (pip && ![pip isPictureInPictureActive] && [pip isPictureInPicturePossible]) {
        [pip startPictureInPicture];
        NSLog(@"GuanghuanPiP: Started PiP for %@", view);
    }
}

// 遍历所有窗口，寻找视频播放器并尝试启动PiP
static void NTSTryStartPiPForAllWindows(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            if (!window || window.hidden) continue;
            for (UIView *sub in window.subviews) {
                if (NTSIsVideoPlayerLayer(sub)) {
                    NTSTryStartPiP(sub);
                }
            }
        }
    });
}

// Hook AVPlayerLayer - 当layer准备好时自动配置PiP
static void (*orig_playerLayer_setPlayer)(id, SEL, AVPlayer*);
static void hook_playerLayer_setPlayer(id self, SEL _cmd, AVPlayer *player) {
    if (orig_playerLayer_setPlayer) {
        orig_playerLayer_setPlayer(self, _cmd, player);
    }

    if (player && [AVPictureInPictureController isPictureInPictureSupported]) {
        // 延迟一下确保layer已添加到视图层级
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if ([(UIView *)self superview]) {
                NTSTryStartPiP((UIView *)self);
            }
        });
    }
}

// Hook UIViewController - 视图控制器出现时检查
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void hook_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) {
        orig_viewDidAppear(self, _cmd, animated);
    }

    // 检查当前VC的view中是否有视频播放器
    UIViewController *vc = (UIViewController *)self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        for (UIView *sub in vc.view.subviews) {
            if (NTSIsVideoPlayerLayer(sub)) {
                NTSTryStartPiP(sub);
            }
        }
    });
}

// 构造函数入口
%ctor {
    // 初始化全局字典
    gPiPControllers = [NSMutableDictionary dictionary];

    // ★ 应用进入后台 → 尝试启动 PiP。
    //   ★ 用**通知**而不是 hook UIApplication 的 applicationDidEnterBackground:：
    //     那个方法在 UIApplication 类上不存在（属于各 AppDelegate），
    //     MSHookMessageEx 找不到方法会静默失败甚至崩。
    //     UIApplicationDidEnterBackgroundNotification 是系统事件，最可靠。
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        NTSLog(@"app did enter background");
        NTSTryStartPiPForAllWindows();
    }];

    // ★ 回到前台时清理已失效的 PiP 控制器（播放器可能已销毁）
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        // key 是 NSValue（包 UIView*），先收集再删，避免边遍历边改
        NSMutableArray *dead = [NSMutableArray array];
        for (NSValue *key in [gPiPControllers allKeys]) {
            AVPictureInPictureController *pip = gPiPControllers[key];
            if (![pip isPictureInPictureActive]) {
                [dead addObject:key];
            }
        }
        [gPiPControllers removeObjectsForKeys:dead];
    }];

    // Hook AVPlayerLayer - setPlayer:
    Class playerLayerClass = NSClassFromString(@"AVPlayerLayer");
    if (playerLayerClass) {
        MSHookMessageEx(playerLayerClass, @selector(setPlayer:),
                        (IMP)hook_playerLayer_setPlayer, (IMP *)&orig_playerLayer_setPlayer);
    }

    // Hook UIViewController - viewDidAppear:
    Class vcClass = [UIViewController class];
    MSHookMessageEx(vcClass, @selector(viewDidAppear:),
                    (IMP)hook_viewDidAppear, (IMP *)&orig_viewDidAppear);

    // 播放器类的 hook 见下方 %group PlayerHooks，%init 在文件末尾的
    // 独立 %ctor 里调用 —— 必须在 %group 定义之后。

    NTSLog(@"GuanghuanPiP: Tweak loaded successfully for 光环 (com.fmi.newClass, v6.9.7)");
}
// ★ Logos 的 %ctor { } 用花括号闭合，**不需要** %end。
//   多写一个 %end 会报 "dangling %end"（实测踩过）。

#pragma mark - 已知播放器类

// ★ helper 已在上面定义，group 里可直接调用。
%group PlayerHooks

%hook AliyunPlayer
- (void)startAliPlay {
    %orig;
    NTSLog(@"AliyunPlayer.startAliPlay");
    NTSTryStartPiPForAllWindows();
}
%end

%hook VodPlayer
- (void)startAliPlay {
    %orig;
    NTSLog(@"VodPlayer.startAliPlay");
    NTSTryStartPiPForAllWindows();
}
%end

%hook AlivcNativePlayer
- (void)startAliPlay {
    %orig;
    NTSLog(@"AlivcNativePlayer.startAliPlay");
    NTSTryStartPiPForAllWindows();
}
%end
%end   /* 闭合 %group PlayerHooks */

%ctor {
    // ★ %init 必须在 %group **定义之后**调用。
    //   放在这个独立 ctor 里（Logos 允许多个 ctor，都会执行）。
    %init(PlayerHooks);
}
