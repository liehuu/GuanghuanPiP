#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <objc/runtime.h>
#import <substrate.h>

// ============================================================================
// 日志：同时写 NSLog 和**落文件**。
// ★ 为什么要落文件：用户不会敲 `log stream`。前几版 PiP 插件「装完没反应」
//   但是完全无从判断是没加载、没扫到、还是 PiP 启动失败 —— 三个原因的修法
//   完全不同。落文件后只要问一句「有没有这个文件」就能分层定位。
// ★ RootHide 有路径重映射，所以试多个候选路径，取第一个可写的缓存下来。
// ============================================================================
static NSString *NTSDiagPath = nil;

static BOOL NTSAppendFile(NSString *path, NSString *line) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [line writeToFile:path atomically:YES
                      encoding:NSUTF8StringEncoding error:NULL];
            return YES;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return NO;
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        } @finally {
            [fh closeFile];
        }
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

static void NTSDiag(NSString *fmt, ...) {
    @try {
        va_list ap;
        va_start(ap, fmt);
        NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        if (!line) return;
        // 带时间戳，好对齐事件顺序
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
        NSString *stamped = [NSString stringWithFormat:@"%@ %@\n",
                             [df stringFromDate:[NSDate date]], line];
        NSLog(@"%@", stamped);
        if (NTSDiagPath) {
            NTSAppendFile(NTSDiagPath, stamped);
        } else {
            // 首次调用：找可写路径
            NSArray *cands = @[
                @"/var/mobile/GuanghuanPiP.txt",
                @"/var/mobile/Documents/GuanghuanPiP.txt",
                @"/tmp/GuanghuanPiP.txt",
            ];
            for (NSString *c in cands) {
                if (stamped.length > 0) {
                    NSFileManager *fm = [NSFileManager defaultManager];
                    NSString *dir = [c stringByDeletingLastPathComponent];
                    BOOL ok = [fm isWritableFileAtPath:dir];
                    if (ok) {
                        if (NTSAppendFile(c, stamped)) {
                            NTSDiagPath = c;
                            break;
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {}
    // 用一个统一的宏名，替换原来的 NSLog
}
#define NTSLog(fmt, ...) NTSDiag((fmt), ##__VA_ARGS__)

// ★ 前向声明：下面的手势目标类会用到这两个符号，但它们的定义在后面。
//   没有声明就是「undeclared identifier」（编译器按出现顺序检查）。
static void NTSRestoreFromFloatWindow(void);
static UIWindow *gFloatWindow = nil;  // 悬浮窗，后面定义

// 悬浮窗手势目标类。
// ★ 不能用 target:nil + action:NULL（运行期崩），也不能指向不存在的方法。
//   单独一个类是唯一稳妥写法。
@interface NTSFloatWindowTarget : NSObject
@end
@implementation NTSFloatWindowTarget
+ (instancetype)shared {
    static NTSFloatWindowTarget *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NTSFloatWindowTarget new]; });
    return s;
}
- (void)handleTap:(UITapGestureRecognizer *)g {
    NTSLog(@"悬浮窗: 被点击，还原");
    NTSRestoreFromFloatWindow();
}
- (void)handlePan:(UIPanGestureRecognizer *)g {
    UIWindow *fw = gFloatWindow;
    if (!fw) return;
    static CGPoint start;
    if (g.state == UIGestureRecognizerStateBegan) {
        start = fw.frame.origin;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint d = [g translationInView:g.view];
        CGRect f = fw.frame;
        f.origin = CGPointMake(start.x + d.x, start.y + d.y);
        CGFloat sw = [UIScreen mainScreen].bounds.size.width;
        CGFloat sh = [UIScreen mainScreen].bounds.size.height;
        if (f.origin.x < 0) f.origin.x = 0;
        if (f.origin.y < 20) f.origin.y = 20;
        if (f.origin.x > sw - 60) f.origin.x = sw - 60;
        if (f.origin.y > sh - 100) f.origin.y = sh - 100;
        fw.frame = f;
    }
}
@end

// ---- 全局状态 ----
static NSMutableDictionary<NSValue *, AVPictureInPictureController *> *gPiPControllers = nil;
// gFloatWindow 在前面已前向声明
static UIView *gDetachedPlayerView = nil; // 被搬到悬浮窗的播放器视图
static UIView *gPlayerOriginSuper = nil;  // 原来在哪个父视图上（回前台要还回去）
static NSInteger gPlayerOriginIndex = -1;
static CGRect gPlayerOriginFrame;

// ============================================================================
// 诊断：把视图树打出来。这是定位「为什么没 PiP」的唯一手段。
// ============================================================================
static NSString *NTSDescribeLayerTree(UIView *v, NSInteger depth, NSInteger maxDepth) {
    if (!v || depth > maxDepth) return @"";
    NSMutableString *out = [NSMutableString string];
    NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2)
                                            withString:@" "
                                       startingAtIndex:0];
    NSString *cls = NSStringFromClass([v class]);
    NSString *extra = @"";
    if ([v isKindOfClass:[AVPlayerLayer class]] || [[v layer] isKindOfClass:[AVPlayerLayer class]]) {
        extra = @"  <<<< AVPlayerLayer!";
    } else if ([v.layer isKindOfClass:[CAMetalLayer class]]) {
        extra = @"  <<<< CAMetalLayer (可能是自渲染播放器)";
    } else if ([v.layer isKindOfClass:[CAEAGLLayer class]]) {
        extra = @"  <<<< CAEAGLLayer (可能是自渲染播放器)";
    }
    [out appendFormat:@"%@%@ f=%d,%d,%dx%d hidden=%d %@\n",
                   indent, cls,
                   (int)v.frame.origin.x, (int)v.frame.origin.y,
                   (int)v.frame.size.width, (int)v.frame.size.height,
                   (int)v.hidden, extra];
    for (UIView *sub in v.subviews) {
        [out appendString:NTSDescribeLayerTree(sub, depth + 1, maxDepth)];
    }
    return out;
}

// 递归找「最像播放器」的视图：
//   优先 AVPlayerLayer；否则取类名命中的、且面积最大的一个（播放器通常占满屏）
static UIView *NTSFindPlayerView(UIView *root, NSInteger depth) {
    if (!root || depth > 12) return nil;
    UIView *best = nil;
    CGFloat bestArea = 0;
    for (UIView *sub in root.subviews) {
        BOOL layerMatch = ([sub isKindOfClass:[AVPlayerLayer class]] ||
                           [[sub layer] isKindOfClass:[AVPlayerLayer class]]);
        BOOL nameMatch = NO;
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls containsString:@"Player"] || [cls containsString:@"Video"] ||
            [cls containsString:@"VOD"] || [cls containsString:@"Aliyun"] ||
            [cls containsString:@"Alivc"] || [cls containsString:@"VH"] ||
            [cls containsString:@"YG"] || [cls containsString:@"XE"]) {
            nameMatch = YES;
        }
        if (layerMatch) {
            return sub;                       // AVPlayerLayer 最优先
        }
        // 递归：深层优先（播放器包在很多容器里）
        UIView *deep = NTSFindPlayerView(sub, depth + 1);
        if (deep) return deep;
        if (nameMatch) {
            CGFloat a = sub.bounds.size.width * sub.bounds.size.height;
            if (a > bestArea) {
                bestArea = a;
                best = sub;
            }
        }
    }
    return best;
}

// 从视图/祖先链上取 AVPlayer（KVC，失败就 nil）
static AVPlayer *NTSGetPlayerFromView(UIView *view) {
    if (!view) return nil;
    if ([view isKindOfClass:[AVPlayerLayer class]]) {
        return [(AVPlayerLayer *)view player];
    }
    UIView *cur = view;
    @try {
        for (int i = 0; cur && i < 8; i++) {
            id p = [cur valueForKey:@"player"];
            if ([p isKindOfClass:[AVPlayer class]]) return p;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return nil;
}

// ============================================================================
// 方案 A：系统 PiP（需要 App 真的用 AVPlayerLayer）
// ============================================================================
static AVPictureInPictureController *NTSGetOrCreatePiPController(UIView *view) {
    if (!gPiPControllers) gPiPControllers = [NSMutableDictionary dictionary];
    NSValue *key = [NSValue valueWithPointer:(__bridge void *)view];
    AVPictureInPictureController *pip = gPiPControllers[key];
    if (pip) return pip;

    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        NTSLog(@"PiP: 系统不支持画中画（设置→通用→画中画 是否打开？）");
        return nil;
    }

    AVPlayerLayer *playerLayer = nil;
    if ([view isKindOfClass:[AVPlayerLayer class]]) {
        playerLayer = (AVPlayerLayer *)view;
    } else {
        [[view layer] sublayers];
        for (CALayer *l in [view layer].sublayers) {
            if ([l isKindOfClass:[AVPlayerLayer class]]) {
                playerLayer = (AVPlayerLayer *)l;
                break;
            }
        }
    }
    if (!playerLayer) {
        NTSLog(@"PiP: %@ 及其 layer.sublayers 里没有 AVPlayerLayer", NSStringFromClass([view class]));
        return nil;
    }

    pip = [[AVPictureInPictureController alloc] initWithPlayerLayer:playerLayer];
    if (!pip) {
        NTSLog(@"PiP: initWithPlayerLayer 返回 nil");
        return nil;
    }
    if (@available(iOS 14.2, *)) {
        pip.canStartPictureInPictureAutomaticallyFromInline = YES;
    }
    pip.requiresLinearPlayback = NO;
    gPiPControllers[key] = pip;
    NTSLog(@"PiP: controller 创建成功");
    return pip;
}

static void NTSTryStartPiP(UIView *view) {
    AVPictureInPictureController *pip = NTSGetOrCreatePiPController(view);
    if (!pip) return;
    NTSLog(@"PiP: isPossible=%d isActive=%d",
           (int)[pip isPictureInPicturePossible], (int)[pip isPictureInPictureActive]);
    if (![pip isPictureInPictureActive] && [pip isPictureInPicturePossible]) {
        [pip startPictureInPicture];
        NTSLog(@"PiP: startPictureInPicture 已调用");
    } else {
        NTSLog(@"PiP: 跳过启动（possible=%d active=%d）",
               (int)[pip isPictureInPicturePossible], (int)[pip isPictureInPictureActive]);
    }
}

// ============================================================================
// 方案 B：悬浮窗 —— 把播放器视图搬到一个新 window 里显示。
//   不依赖 PiP API，不要求 App 用 AVPlayerLayer。
//   这是越狱插件常用的土办法，画面一定在，可拖动。
// ============================================================================
static void NTSDetachToFloatWindow(UIView *playerView) {
    if (!playerView || gFloatWindow) return;
    @try {
        UIWindow *keyWindow = nil;
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (!w.hidden && w.windowLevel == UIWindowLevelNormal) {
                keyWindow = w;
                break;
            }
        }
        if (!keyWindow) keyWindow = [UIApplication sharedApplication].windows.firstObject;
        CGRect screen = [UIScreen mainScreen].bounds;
        if (!keyWindow) return;

        // 记住原位，回前台时还原
        gPlayerOriginSuper = playerView.superview;
        gPlayerOriginFrame = playerView.frame;
        gPlayerOriginIndex = -1;
        if (gPlayerOriginSuper) {
            NSUInteger idx = [gPlayerOriginSuper.subviews indexOfObject:playerView];
            if (idx != NSNotFound) gPlayerOriginIndex = (NSInteger)idx;
        }

        // 新 window，层级高于状态栏，低于 alert
        UIWindow *fw = [[UIWindow alloc] initWithFrame:CGRectMake(
                            screen.size.width - 200, 120, 180, 320)];
        fw.windowLevel = UIWindowLevelAlert - 1;
        fw.backgroundColor = [UIColor blackColor];
        fw.hidden = NO;
        UIView *host = [[UIView alloc] initWithFrame:fw.bounds];
        host.backgroundColor = [UIColor blackColor];
        host.clipsToBounds = YES;
        host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [fw addSubview:host];

        // 搬过去（保持画面继续渲染）
        playerView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:playerView];
        playerView.frame = host.bounds;

        // 拖动 + 点一下就还原（动作方法见 NTSFloatWindowTarget 类）
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:[NTSFloatWindowTarget shared]
                    action:@selector(handleTap:)];
        [host addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:[NTSFloatWindowTarget shared]
                    action:@selector(handlePan:)];
        pan.cancelsTouchesInView = NO;
        [host addGestureRecognizer:pan];

        gFloatWindow = fw;
        gDetachedPlayerView = playerView;
        NTSLog(@"悬浮窗: 已把 %@ 搬到新 window（原父 %@）",
               NSStringFromClass([playerView class]),
               NSStringFromClass([gPlayerOriginSuper class]));
    } @catch (NSException *e) {
        NTSLog(@"悬浮窗: 失败 %s", e.reason.UTF8String ?: "?");
    }
}

static void NTSRestoreFromFloatWindow(void) {
    if (!gFloatWindow) return;
    @try {
        UIView *v = gDetachedPlayerView;
        if (v && gPlayerOriginSuper) {
            [v removeFromSuperview];
            v.frame = gPlayerOriginFrame;
            if (gPlayerOriginIndex >= 0 &&
                gPlayerOriginIndex <= (NSInteger)gPlayerOriginSuper.subviews.count) {
                [gPlayerOriginSuper insertSubview:v
                                         atIndex:(NSUInteger)gPlayerOriginIndex];
            } else {
                [gPlayerOriginSuper addSubview:v];
            }
        } else if (v) {
            [v removeFromSuperview];
        }
        gFloatWindow.hidden = YES;
        gFloatWindow = nil;
        gDetachedPlayerView = nil;
        gPlayerOriginSuper = nil;
        NTSLog(@"悬浮窗: 已还原到原视图");
    } @catch (NSException *e) {
        NTSLog(@"悬浮窗还原失败 %s", e.reason.UTF8String ?: "?");
    }
}

// ============================================================================
// 主流程：进后台 → 找播放器 → 先试 PiP，失败用悬浮窗
// ============================================================================
static void NTSOnEnterBackground(void) {
    NTSLog(@"=== app 进入后台 ===");
    NTSLog(@"系统PiP支持=%d", (int)[AVPictureInPictureController isPictureInPictureSupported]);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            NSUInteger wcount = 0;
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (!w) continue;
                wcount++;
                NTSLog(@"窗口%lu: %@ level=%d hidden=%d frame=%d,%d,%dx%d",
                       (unsigned long)wcount, NSStringFromClass([w class]),
                       (int)w.windowLevel, (int)w.hidden,
                       (int)w.frame.origin.x, (int)w.frame.origin.y,
                       (int)w.frame.size.width, (int)w.frame.size.height);
                // 只 dump 前两层（全量太长），够看清有没有播放器
                NSString *tree = NTSDescribeLayerTree(w, 0, 2);
                if (tree.length > 0) {
                    NSArray *ls = [tree componentsSeparatedByString:@"\n"];
                    for (NSInteger i = 0; i < ls.count && i < 40; i++) {
                        NSString *ln = (NSString *)ls[i];
                        if (ln.length) NTSLog(@"  %@", ln);
                    }
                }
            }
            if (wcount == 0) NTSLog(@"!! 没有任何 window");

            // 找播放器
            UIView *player = nil;
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (!w || w.hidden) continue;
                player = NTSFindPlayerView(w, 0);
                if (player) break;
            }
            if (!player) {
                NTSLog(@"!! 没找到播放器视图 —— PiP 和悬浮窗都无从下手");
                NTSLog(@"   可能原因：App 用自渲染画面（OpenGL/Metal），或视图类名不含 Player/Video");
                return;
            }
            NTSLog(@"找到播放器视图: %@ frame=%d,%d,%dx%d",
                   NSStringFromClass([player class]),
                   (int)player.frame.origin.x, (int)player.frame.origin.y,
                   (int)player.frame.size.width, (int)player.frame.size.height);

            AVPlayer *p = NTSGetPlayerFromView(player);
            NTSLog(@"播放器状态: player=%@ time=%f rate=%f",
                   p ? NSStringFromClass([p class]) : @"nil",
                   p ? p.currentTime.value : 0,
                   p ? p.rate : 0);

            // 方案 A
            UIView *layerView = nil;
            if ([player isKindOfClass:[AVPlayerLayer class]]) {
                layerView = player;
            } else {
                for (CALayer *l in [player layer].sublayers) {
                    if ([l isKindOfClass:[AVPlayerLayer class]]) { layerView = player; break; }
                }
            }
            if (layerView) {
                NTSTryStartPiP(layerView);
            } else {
                NTSLog(@"没有 AVPlayerLayer → 系统 PiP 不可用，转悬浮窗");
            }

            // 方案 B：如果 PiP 没起来，用悬浮窗
            BOOL anyActive = NO;
            for (NSValue *k in gPiPControllers) {
                if ([gPiPControllers[k] isPictureInPictureActive]) anyActive = YES;
            }
            if (!anyActive) {
                NTSLog(@"PiP 未激活 → 启用悬浮窗兜底");
                NTSDetachToFloatWindow(player);
            } else {
                NTSLog(@"PiP 已激活，不用悬浮窗");
            }
        } @catch (NSException *e) {
            NTSLog(@"后台处理异常 %s", e.reason.UTF8String ?: "?");
        }
    });
}

// ---- hook：AVPlayerLayer.setPlayer  —— 播的时候也试一次（前台） ----
static void (*orig_playerLayer_setPlayer)(id, SEL, AVPlayer *);
static void hook_playerLayer_setPlayer(id self, SEL _cmd, AVPlayer *player) {
    if (orig_playerLayer_setPlayer) orig_playerLayer_setPlayer(self, _cmd, player);
    if (player && [AVPictureInPictureController isPictureInPictureSupported]) {
        NTSLog(@"AVPlayerLayer.setPlayer: 监听到 player 设置");
        UIView *v = (UIView *)self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if ([(UIView *)self superview]) NTSTryStartPiP(v);
        });
    }
}

// ---- hook：viewDidAppear —— 进播放页时登记（前台） ----
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void hook_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) orig_viewDidAppear(self, _cmd, animated);
    NSString *cls = NSStringFromClass([self class]);
    if ([cls containsString:@"Player"] || [cls containsString:@"Video"]) {
        NTSLog(@"viewDidAppear: %@", cls);
    }
}

%ctor {
    gPiPControllers = [NSMutableDictionary dictionary];

    // ★ 加载即证：constructor 第一句就写文件。
    //   文件存在 = 插件加载了；不存在 = 加载层问题（filter plist / 依赖 / 签名）。
    NTSLog(@"=== GuanghuanPiP 加载 (pid=%d) ===", getpid());
    NTSLog(@"诊断日志路径: %@", NTSDiagPath ?: @"(未能落盘，仅 NSLog)");

    // 进后台
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) {
        NTSLog(@"收到 UIApplicationDidEnterBackgroundNotification");
        NTSOnEnterBackground();
    }];

    // 回前台：还原悬浮窗 + 清理失效 controller
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) {
        NTSLog(@"回到前台，还原悬浮窗");
        NTSRestoreFromFloatWindow();
        NSMutableArray *dead = [NSMutableArray array];
        for (NSValue *key in [gPiPControllers allKeys]) {
            if (![gPiPControllers[key] isPictureInPictureActive]) [dead addObject:key];
        }
        [gPiPControllers removeObjectsForKeys:dead];
    }];

    Class plc = NSClassFromString(@"AVPlayerLayer");
    if (plc) {
        MSHookMessageEx(plc, @selector(setPlayer:),
                        (IMP)hook_playerLayer_setPlayer, (IMP *)&orig_playerLayer_setPlayer);
    }
    Class vcCls = [UIViewController class];
    MSHookMessageEx(vcCls, @selector(viewDidAppear:),
                    (IMP)hook_viewDidAppear, (IMP *)&orig_viewDidAppear);

    NTSLog(@"hook 安装完成，等待进入后台");
}
// ★ Logos 的 %ctor { } 用花括号闭合，**不需要** %end（多写会 dangling）。

#pragma mark - 已知播放器类

%group PlayerHooks

%hook AliyunPlayer
- (void)startAliPlay {
    %orig;
    NTSLog(@"AliyunPlayer.startAliPlay 触发");
}
%end

%hook VodPlayer
- (void)startAliPlay {
    %orig;
    NTSLog(@"VodPlayer.startAliPlay 触发");
}
%end

%hook AlivcNativePlayer
- (void)startAliPlay {
    %orig;
    NTSLog(@"AlivcNativePlayer.startAliPlay 触发");
}
%end
%end   /* 闭合 %group PlayerHooks */

%ctor {
    // ★ %init 必须在 %group 定义之后调用
    %init(PlayerHooks);
    NTSLog(@"PlayerHooks 组已初始化");
}