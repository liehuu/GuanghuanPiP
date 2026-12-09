#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <string.h>
#import <stdio.h>
#import <objc/message.h>

// ============================================================================
// 日志 + 加载自证
//
// ★★★ 背景（1.0.2 实测失败）：用户装完「搜不到 GuanghuanPiP.txt」。
//   原来用 NSFileManager / NSFileHandle 落盘 —— 这两者在 RootHide 的路径
//   重映射下行为不可靠，可能"没报错但什么都没写"。
//
//   改成**最底层的 fopen/fprintf**（C 标准 IO，走系统调用），并且：
//     ① 优先写 **App 自己的 Documents 目录**（沙盒内必然可写，
//        不依赖 /var/mobile 这类可能被重映射的路径）
//     ② 每个候选路径都记录尝试结果，失败也能从日志看出卡在哪
//     ③ 加一个**不依赖文件系统的信号**：启动后弹一次窗。
//        窗弹出来 = 加载成功；没弹 = 加载层问题（filter plist / 依赖 / 签名）。
//        这是唯一能让用户"一眼确认"的手段。
// ============================================================================
static NSString *NTSDiagPath = nil;
static BOOL gShownBanner = NO;

// 追加一行到文件（C IO，返回是否成功）
static BOOL NTSAppendFile(const char *path, const char *line) {
    if (!path || !line) return NO;
    FILE *f = fopen(path, "a");
    if (!f) return NO;
    fprintf(f, "%s\n", line);
    fclose(f);
    return YES;
}

static void NTSDiag(NSString *fmt, ...) {
    @try {
        va_list ap;
        va_start(ap, fmt);
        NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        if (!line) return;
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
        NSString *stamped = [NSString stringWithFormat:@"%@ %@",
                             [df stringFromDate:[NSDate date]], line];
        NSLog(@"%@", stamped);

        if (NTSDiagPath) {
            NTSAppendFile(NTSDiagPath.UTF8String, stamped.UTF8String);
        }
    } @catch (NSException *e) {}
}

// 初始化日志路径。返回第一个能写进去的路径（或 nil）。
// ★ 试的顺序有讲究：App 沙盒目录最可靠，放最前面。
static NSString *NTSInitDiagPath(void) {
    NSMutableArray *cands = [NSMutableArray array];

    // ① App 自己的 Documents / Library/Caches —— 沙盒内，必然可写
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    if (paths.count) {
        [cands addObject:[paths[0] stringByAppendingPathComponent:@"GuanghuanPiP.txt"]];
    }
    paths = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES);
    if (paths.count) {
        [cands addObject:[paths[0] stringByAppendingPathComponent:@"GuanghuanPiP.txt"]];
    }
    // ② 全局路径（RootHide 有重映射，可能失败，但值得一试）
    [cands addObject:@"/var/mobile/GuanghuanPiP.txt"];
    [cands addObject:@"/var/mobile/Documents/GuanghuanPiP.txt"];
    [cands addObject:@"/tmp/GuanghuanPiP.txt"];

    for (NSString *c in cands) {
        if (NTSAppendFile(c.UTF8String, "=== probe ===")) {
            return c;
        }
    }
    return nil;
}

#define NTSLog(fmt, ...) NTSDiag((fmt), ##__VA_ARGS__)

// ============================================================================
// hook 工具：纯 objc runtime，**不依赖 substrate**。
//
// ★ 1.0-4 之前 import <substrate.h> + MSHookMessageEx —— 但本插件零 Theos
//   编译，substrate.h 只在 Theos 安装目录里有，CI 上必然
//   "fatal error: 'substrate.h' file not found"（实测）。
//
//   AwemePipSwitch 的做法（在抖音上实测生效）：只用
//   `method_setImplementation`（libobjc 公开 API），配合一个
//   「类|selector」字符串幂等表。好处：
//     · 零第三方依赖，任何 clang 都能编
//     · 不会和宿主已装的 substrate / ellekit 抢同一张方法表
//     · 幂等闸挡住「重入替换导致 orig 指向自己」的自递归崩溃
//
// ★ orig 必须**按调用对象**转发：method_setImplementation 返回的 old IMP
//   就是原实现，存起来直接调即可，不存在"被后初始化的覆盖"问题
//   （那是多个类共用一个全局变量才会出的错）。
// ============================================================================
#define NTS_MAX_HOOKS 32
static char gHookKeys[NTS_MAX_HOOKS][256];
static int  gHookCount = 0;
static pthread_mutex_t gHookMutex = PTHREAD_MUTEX_INITIALIZER;

static void NTSInstallPlayerHooks(void);   // 定义在下面，先声明

static BOOL NTSHookup(Class cls, SEL sel, IMP newImp, IMP *outOld) {
    if (!cls || !sel || !newImp) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;

    char key[256];
    snprintf(key, sizeof(key), "%s|%s", class_getName(cls), sel_getName(sel));

    pthread_mutex_lock(&gHookMutex);
    for (int i = 0; i < gHookCount; i++) {
        if (strcmp(gHookKeys[i], key) == 0) {
            pthread_mutex_unlock(&gHookMutex);
            if (outOld) {
                *outOld = NULL;      // 已装过 → 不重复替换
            }
            return NO;
        }
    }
    BOOL registered = NO;
    if (gHookCount < NTS_MAX_HOOKS) {
        strncpy(gHookKeys[gHookCount], key, sizeof(gHookKeys[0]) - 1);
        gHookKeys[gHookCount][sizeof(gHookKeys[0]) - 1] = '\0';
        gHookCount++;
        registered = YES;
    }
    pthread_mutex_unlock(&gHookMutex);

    // ★ 表满了宁可不装 —— 绝不能装成自递归
    if (!registered) {
        if (outOld) {
            *outOld = NULL;
        }
        return NO;
    }

    IMP old = method_setImplementation(m, newImp);
    if (outOld) {
        *outOld = old;
    }
    return YES;
}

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

// ★ 零 Theos 编译，没有 Logos 预处理，%ctor 是未定义符号。
//   用标准 __attribute__((constructor))，clang 直接认。
__attribute__((constructor))
static void NTSInit(void) {
    gPiPControllers = [NSMutableDictionary dictionary];

    // ★★★ 加载即证：先落盘路径初始化，再写第一条日志。
    //   顺序不能反 —— 先调 NTSLog 时 NTSDiagPath 还是 nil，那条就只进 NSLog 不落盘。
    NTSDiagPath = NTSInitDiagPath();
    NTSLog(@"=== GuanghuanPiP 加载 (pid=%d) ===", getpid());
    NTSLog(@"诊断日志路径: %@", NTSDiagPath ?: @"(!! 所有路径都写不进去)");
    NTSLog(@"App 文档目录: %@",
           [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                NSUserDomainMask, YES) firstObject] ?: @"?");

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

        // ★★★ 一次性弹窗：**不依赖文件系统**的加载自证。
        //   1.0.2 用户搜不到日志文件，完全无法判断是"没加载"还是"加载了没写进去"。
        //   弹窗是最可靠的信号：看到 = 加载成功；看不到 = 加载层问题。
        //   日志路径一并显示，用户直接照着找文件。
        if (!gShownBanner) {
            gShownBanner = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    UIViewController *root = nil;
                    for (UIWindow *w in [UIApplication sharedApplication].windows) {
                        if (!w.hidden && w.rootViewController) { root = w.rootViewController; break; }
                    }
                    if (!root) return;
                    NSString *msg = [NSString stringWithFormat:
                        @"GuanghuanPiP 已加载\n\n"
                        @"日志文件:\n%@\n\n"
                        @"（找不到就在 Filza 里搜 GuanghuanPiP.txt）",
                        NTSDiagPath ?: @"(未能落盘)"];
                    UIAlertController *a = [UIAlertController
                        alertControllerWithTitle:@"PiP 插件诊断"
                                         message:msg
                                  preferredStyle:UIAlertControllerStyleAlert];
                    [a addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                        style:UIAlertActionStyleDefault
                                                      handler:nil]];
                    [root presentViewController:a animated:YES completion:nil];
                    NTSLog(@"诊断弹窗已显示");
                } @catch (NSException *e) {}
            });
        }
        NSMutableArray *dead = [NSMutableArray array];
        for (NSValue *key in [gPiPControllers allKeys]) {
            if (![gPiPControllers[key] isPictureInPictureActive]) [dead addObject:key];
        }
        [gPiPControllers removeObjectsForKeys:dead];
    }];

    Class plc = NSClassFromString(@"AVPlayerLayer");
    if (plc) {
        NTSHookup(plc, @selector(setPlayer:),
                  (IMP)hook_playerLayer_setPlayer, (IMP *)&orig_playerLayer_setPlayer);
    }
    Class vcCls = [UIViewController class];
    NTSHookup(vcCls, @selector(viewDidAppear:),
              (IMP)hook_viewDidAppear, (IMP *)&orig_viewDidAppear);

    NTSInstallPlayerHooks();

    NTSLog(@"hook 安装完成，等待进入后台");
}

// ---- 播放器类的 startAliPlay ----
// 裸 MSHookMessageEx，不用 Logos（本插件零 Theos 编译，无 logos 预处理）。
// orig 用单独静态变量：共用一个会被后初始化的覆盖，转发到错误原实现（踩过）。
static void (*gOrigStartAli)(id, SEL);
static void hook_startAliPlay(id self, SEL _cmd) {
    if (gOrigStartAli) gOrigStartAli(self, _cmd);
    NTSLog(@"startAliPlay 触发");
}
static void NTSInstallPlayerHooks(void) {
    NSArray *names = @[ @"AliyunPlayer", @"VodPlayer", @"AlivcNativePlayer" ];
    for (NSString *n in names) {
        Class c = NSClassFromString(n);
        if (c && [c instancesRespondToSelector:@selector(startAliPlay)]) {
            if (class_getInstanceMethod(c, @selector(startAliPlay))) {
                if (NTSHookup(c, @selector(startAliPlay),
                              (IMP)hook_startAliPlay, (IMP *)&gOrigStartAli)) {
                    NTSLog(@"hook 安装: %@.startAliPlay", n);
                }
            }
        }
    }
}
