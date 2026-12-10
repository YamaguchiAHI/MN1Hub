// 外部ディスプレイ用のウィンドウを移す処理（docs/HOW_IT_WORKS.md）のテスト。iOS シミュレーターで動かす。
//
// Unity の iOS 側（Classes/Unity/DisplayManager.mm の -[DisplayConnection createView:showRightAway:]）と同じ順で
// 外部ディスプレイ用のウィンドウを作り、差し替え部品がそれをアプリのシーンの手前へ移すかを確かめる。
// iOS 27 の SDK ではシーンの作りが必須なので（Unity も 6000.0.68f1・6000.3.8f1 以降で対応）、アプリ本来のウィンドウは
// シーンの delegate で作る。外部ディスプレイ用のウィンドウは、Unity の今までの作り（initWithFrame: と setScreen:）で作る。
//
// 本体の有無は、tests/screenredirect/fake_relay.py（WATCH にだけ答えるテスト用の中継アプリ）が知らせる。実機は使わない。
// 環境変数：MN1_TEST_MODE = match（ELF-MN1 の画素数＝アプリの画面）| mismatch | off（MN1_SCREEN_REDIRECT=off と組み合わせる）
//          MN1_TEST_PORT = テスト用の中継アプリのポート

#import <ExternalAccessory/ExternalAccessory.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import "MN1EABridge.h"
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>

static int gPassed, gFailed;
static NSString *gMode;
static NSString *gFlow;  // unity6（既定：sceneForScreen:）| legacy（setScreen:）

static void Check(BOOL ok, NSString *what) {
    if (ok) gPassed++;
    else gFailed++;
    printf("%s %s\n", ok ? "✓" : "  ✗", what.UTF8String);
    fflush(stdout);
}

static NSString *SizeText(CGSize s) { return [NSString stringWithFormat:@"%.0f×%.0f", s.width, s.height]; }

/// Unity の UnityRenderingView と同じく、CAMetalLayer を持つビュー。
@interface TestMetalView : UIView
@end
@implementation TestMetalView
+ (Class)layerClass { return [CAMetalLayer class]; }
@end

/// Unity 6000.0.85f2 の Classes/Unity/DisplayManager.mm の DisplayConnection と同じ作り（外部ディスプレイの部分だけ）。
/// 差し替え部品は、クラス名 DisplayConnection と sceneForScreen: を見て差し替える。
@interface DisplayConnection : NSObject
@property (nonatomic, readonly) UIScreen *screen;
@property (nonatomic, readonly) UIWindow *window;
@property (nonatomic, readonly) UIView *view;
- (instancetype)initWithScreen:(UIScreen *)screen;
- (void)createView:(BOOL)useForRendering showRightAway:(BOOL)showRightAway;
- (void)shouldShowWindow:(BOOL)show;
@end

@implementation DisplayConnection {
    UIScreen *_screen;
    UIWindow *_window;
    UIView *_view;
}
- (instancetype)initWithScreen:(UIScreen *)screen {
    if ((self = [super init])) _screen = screen;
    return self;
}
- (UIWindowScene *)sceneForScreen:(UIScreen *)screen {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.screen == screen) return windowScene;
        }
    }
    return nil;
}
- (void)createView:(BOOL)useForRendering showRightAway:(BOOL)showRightAway {
    if (_view == nil) {
        UIWindow *window = [[UIWindow alloc] initWithFrame:_screen.bounds];
        UIWindowScene *scene = [self sceneForScreen:_screen];
        window.windowScene = scene;
        UIView *view = [[TestMetalView alloc] initWithFrame:_screen.bounds];
        view.contentScaleFactor = _screen.nativeScale;  // UnityScreenScaleFactor
        _window = window;
        _view = view;
        if (showRightAway) {
            [window addSubview:view];
            window.hidden = NO;
        }
    }
}
- (void)shouldShowWindow:(BOOL)show {
    if (_window.hidden != show) return;
    _window.hidden = !show;
    _window.windowScene = show ? [self sceneForScreen:_screen] : nil;
}
@end

@interface TestApp : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIWindow *externalWindow;
@property (nonatomic, strong) UIWindow *controlWindow;
@property (nonatomic, strong) TestMetalView *externalView;
@property (nonatomic, strong) id connection;
@property (nonatomic, strong) id<MTLDevice> device;
@end

@implementation TestApp

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    gMode = NSProcessInfo.processInfo.environment[@"MN1_TEST_MODE"] ?: @"match";
    gFlow = NSProcessInfo.processInfo.environment[@"MN1_TEST_FLOW"] ?: @"unity6";
    printf("== モード：%s（ウィンドウの作り：%s）\n", gMode.UTF8String, gFlow.UTF8String);
    return YES;
}

/// シーンの delegate から：アプリ本来の画面（Unity の Display 0 にあたる）：赤
- (void)sceneConnected:(UIWindowScene *)scene {
    self.window = [[UIWindow alloc] initWithWindowScene:scene];
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.redColor;
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self install]; });
}

- (void)install {
    UIWindowScene *scene = self.window.windowScene;
    Check(scene != nil, @"アプリ本来のウィンドウがシーンに入っている");
    CGSize hostPixels = CGSizeMake(round(scene.coordinateSpace.bounds.size.width * scene.screen.scale),
                                   round(scene.coordinateSpace.bounds.size.height * scene.screen.scale));
    CGSize panel = [gMode isEqualToString:@"mismatch"] ? CGSizeMake(3840, 2160) : hostPixels;
    printf("  アプリの画面：%s pt ×%.1f = %s 画素、ELF-MN1 として %s\n", SizeText(scene.coordinateSpace.bounds.size).UTF8String,
           scene.screen.scale, SizeText(hostPixels).UTF8String, SizeText(panel).UTF8String);

    NSString *port = NSProcessInfo.processInfo.environment[@"MN1_TEST_PORT"] ?: @"47299";
    NSDictionary *config = @{
        @"bridgeHost" : @"127.0.0.1",
        @"bridgePort" : @(port.intValue),
        @"displayWidth" : @(panel.width),
        @"displayHeight" : @(panel.height),
    };
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"MN1Accessory.json"];
    [[NSJSONSerialization dataWithJSONObject:config options:0 error:nil] writeToFile:path atomically:YES];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(screenConnected:) name:UIScreenDidConnectNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(screenDisconnected:) name:UIScreenDidDisconnectNotification object:nil];
    MN1EABridgeInstallForTesting(path);
    // Sony のランタイムと同じく管理役を起こす。起動時から本体があるとき、アクセサリは通知なしで最初から一覧にあるが、
    // 画面のほうは次の回で UIScreenDidConnectNotification が来る（Unity が Display.displays に入れられるように。2026-11-22）
    (void)[EAAccessoryManager sharedAccessoryManager];
    if (MN1EABridgeFakeScreen()) printf("  （起動時から本体あり：画面の通知を待つ）\n");

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Check(NO, @"8 秒で終わらない（仮想の外部ディスプレイがつながらない、または外れない）");
        [self finish];
    });
}

- (void)screenConnected:(NSNotification *)note {
    UIScreen *fake = note.object;
    if (fake != MN1EABridgeFakeScreen()) return;
    printf("== 仮想の外部ディスプレイがつながった\n");
    UIWindowScene *scene = self.window.windowScene;
    CGSize panel = [gMode isEqualToString:@"mismatch"] ? CGSizeMake(3840, 2160)
                                                       : CGSizeMake(round(scene.coordinateSpace.bounds.size.width * scene.screen.scale),
                                                                    round(scene.coordinateSpace.bounds.size.height * scene.screen.scale));
    Check(UIScreen.screens.count == 2 && UIScreen.screens.lastObject == fake, @"UIScreen.screens の 2 つ目が仮想の画面");
    Check(CGSizeEqualToSize(fake.nativeBounds.size, panel) && CGSizeEqualToSize(fake.currentMode.size, panel),
          [NSString stringWithFormat:@"移す前：画素数（nativeBounds・currentMode）が設定どおり %@", SizeText(fake.currentMode.size)]);
    Check(fake.scale == 1 && CGSizeEqualToSize(fake.bounds.size, panel),
          @"移す前：ポイントと倍率は今までどおり（倍率 1、ポイント＝画素）");

    // 比べるため：本物の画面へのウィンドウは、今までどおり元の処理を通る
    self.controlWindow = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    self.controlWindow.screen = UIScreen.mainScreen;
#pragma clang diagnostic pop
    Check(self.controlWindow.windowLevel == UIWindowLevelNormal && self.controlWindow.screen == UIScreen.mainScreen,
          @"本物の画面を渡したウィンドウは横取りしない");

    UIWindow *window;
    TestMetalView *view;
    if ([gFlow isEqualToString:@"legacy"]) {
        // 古い Unity の -[DisplayConnection createView:YES showRightAway:YES] と同じ順（setScreen:）
        window = [[UIWindow alloc] initWithFrame:fake.bounds];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        window.screen = fake;
#pragma clang diagnostic pop
        view = [[TestMetalView alloc] initWithFrame:fake.bounds];
        view.contentScaleFactor = fake.nativeScale;  // Unity の UnityScreenScaleFactor(_screen)
        [window addSubview:view];
        [window makeKeyAndVisible];
    } else {
        // Unity 6000.0.85f2 の DisplayConnection と同じ作り（sceneForScreen: と windowScene）
        DisplayConnection *conn = [[DisplayConnection alloc] initWithScreen:fake];
        [conn createView:YES showRightAway:YES];
        [conn shouldShowWindow:YES];  // UnityActivateScreenForRendering
        window = conn.window;
        view = (TestMetalView *)conn.view;
        self.connection = conn;
    }
    self.externalWindow = window;
    self.externalView = view;

    if ([gMode isEqualToString:@"off"]) {
        Check(window.windowScene == nil, @"MN1_SCREEN_REDIRECT=off：ウィンドウは移さない（シーンなし）");
        Check(UIScreen.screens.count == 2, @"MN1_SCREEN_REDIRECT=off でも、仮想の画面は見せたまま（ランタイムの Init 用）");
        [self finish];
        return;
    }

    CGRect host = scene.coordinateSpace.bounds;
    Check(window.windowScene == scene, @"外部ディスプレイ用のウィンドウが、アプリのシーンへ移った");
    Check(CGRectEqualToRect(window.frame, host), [NSString stringWithFormat:@"ウィンドウの大きさ＝アプリのシーン %@", SizeText(host.size)]);
    Check(window.windowLevel > self.window.windowLevel, @"アプリ本来のウィンドウより手前");
    Check(!window.hidden && ([gFlow isEqualToString:@"legacy"] ? window.isKeyWindow : YES), @"見えている");
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    CGSize drawable = CGSizeMake(round(layer.bounds.size.width * view.contentScaleFactor), round(layer.bounds.size.height * view.contentScaleFactor));
    Check(CGSizeEqualToSize(fake.nativeBounds.size, panel), @"移した後も、画素数は設定どおり");

    if ([gMode isEqualToString:@"match"]) {
        Check(CGSizeEqualToSize(fake.bounds.size, host.size) && fake.scale == scene.screen.scale,
              [NSString stringWithFormat:@"仮想の画面のポイントと倍率が、アプリの画面に合った（%@ pt ×%.1f）", SizeText(fake.bounds.size), fake.scale]);
        Check(CGRectEqualToRect(view.frame, window.bounds), @"仮想の画面の大きさで作ったビューが、ウィンドウにぴったり重なる");
        Check(CGSizeEqualToSize(drawable, panel), [NSString stringWithFormat:@"描画の画素数＝ELF-MN1 の画素数 %@", SizeText(drawable)]);
        [self drawGreen];
        printf("SCREENSHOT\n");
        fflush(stdout);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self askAbsent]; });
    } else {
        Check(fake.scale == 1 && CGSizeEqualToSize(fake.bounds.size, panel),
              @"画素数が違うときは、仮想の画面の大きさを変えない（注意をログに出す）");
        [self askAbsent];
    }
}

- (void)drawGreen {
    self.device = MTLCreateSystemDefaultDevice();
    CAMetalLayer *layer = (CAMetalLayer *)self.externalView.layer;
    layer.device = self.device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.drawableSize = CGSizeMake(layer.bounds.size.width * self.externalView.contentScaleFactor,
                                    layer.bounds.size.height * self.externalView.contentScaleFactor);
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    Check(drawable != nil, @"移したウィンドウの CAMetalLayer から描画先が取れる");
    if (!drawable) return;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 1, 0, 1);
    id<MTLCommandBuffer> buffer = [[self.device newCommandQueue] commandBuffer];
    [[buffer renderCommandEncoderWithDescriptor:pass] endEncoding];
    [buffer presentDrawable:drawable];
    [buffer commit];
}

/// テスト用の中継アプリに「本体が外れた」と言わせる。
- (void)askAbsent {
    printf("== 本体を外す\n");
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {0};
    a.sin_len = sizeof(a);
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)(NSProcessInfo.processInfo.environment[@"MN1_TEST_PORT"] ?: @"47299").intValue);
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) write(fd, "TEST ABSENT\n", 12);
    close(fd);
}

- (void)screenDisconnected:(NSNotification *)note {
    printf("== 仮想の外部ディスプレイが外れた\n");
    Check(UIScreen.screens.count == 1 && MN1EABridgeFakeScreen() == nil, @"UIScreen.screens から仮想の画面が消えた");
    Check(self.externalWindow.hidden, @"移したウィンドウは隠れた（止まった映像を手前に残さない）");
    Check(!self.window.hidden, @"アプリ本来のウィンドウはそのまま");
    [self finish];
}

- (void)finish {
    printf("合格 %d 件、不合格 %d 件\n", gPassed, gFailed);
    fflush(stdout);
    exit(gFailed == 0 && gPassed > 0 ? 0 : 1);
}

@end

@interface TestSceneDelegate : UIResponder <UIWindowSceneDelegate>
@end

@implementation TestSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    [(TestApp *)UIApplication.sharedApplication.delegate sceneConnected:(UIWindowScene *)scene];
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([TestApp class]));
    }
}
