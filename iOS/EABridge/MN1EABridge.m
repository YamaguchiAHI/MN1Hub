// MN1EABridge：EA の公開 API の差し替え（説明は MN1EABridge.h と docs/HOW_IT_WORKS.md）。

#import "MN1EABridge.h"
#import <ExternalAccessory/ExternalAccessory.h>
#import <objc/message.h>
#import <objc/runtime.h>
#if TARGET_OS_IOS
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#endif
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#if !__has_feature(objc_arc)
#error MN1EABridge.m は ARC でコンパイルしてください（-fobjc-arc）
#endif

#include <dlfcn.h>
#include <os/log.h>

/// ログ。NSLog だと、デバッガー無しで起動したとき系統のログで <private> に伏せられるので、公開の形で出す。
static void MN1LogLine(NSString *line) {
    os_log(OS_LOG_DEFAULT, "%{public}s", line.UTF8String ?: "");
    fprintf(stderr, "%s\n", line.UTF8String ?: "");
}
#define MN1Log(fmt, ...) MN1LogLine([NSString stringWithFormat:@"[MN1EABridge] " fmt, ##__VA_ARGS__])

static NSString *const kMN1ProtocolsKey = @"UISupportedExternalAccessoryProtocols";
static const NSUInteger kMN1FirstConnectionID = 0x4D4E0001;
static const NSTimeInterval kMN1InitialWait = 0.5;
static char kMN1DiscardedSessionKey;

// MARK: - 名乗りの設定

@interface MN1Config : NSObject
@property (nonatomic, copy) NSString *name, *manufacturer, *modelNumber, *serialNumber, *firmwareRevision, *hardwareRevision;
@property (nonatomic, copy) NSArray<NSString *> *protocolStrings;
@property (nonatomic, copy) NSString *bridgeHost;
@property (nonatomic) uint16_t bridgePort;
@property (nonatomic) BOOL placeholder;
/// 仮想の外部ディスプレイの画素数（iPhone では ELF-MN1 が外部ディスプレイとしてつながる）
@property (nonatomic) uint32_t displayWidth, displayHeight;
/// アプリが仮想の画面に置こうとしたウィンドウを、アプリのシーンへ移すか（既定 YES）
@property (nonatomic) BOOL redirectExternalWindows;
@end

/// 同じ Mac を指す IPv4 の番地（127.0.0.0/8）か。名前（localhost など）は受け付けない。
BOOL MN1EABridgeIsLoopbackHost(NSString *host) {
    struct in_addr address;
    return inet_pton(AF_INET, host.UTF8String, &address) == 1 && (ntohl(address.s_addr) >> 24) == 127;
}

/// 調べる用の記録を出すか（MN1_DEBUG=1）。ふだんは出さない。
static BOOL MN1DebugEnabled(void) {
    const char *env = getenv("MN1_DEBUG");
    return env && strcmp(env, "1") == 0;
}

@implementation MN1Config

+ (instancetype)configWithURL:(nullable NSURL *)url {
    MN1Config *c = [MN1Config new];
    c.placeholder = YES;
    c.name = @"ELF-MN1";
    c.manufacturer = @"Sony";
    c.modelNumber = @"ELF-MN1";
    c.serialNumber = c.firmwareRevision = c.hardwareRevision = @"TODO";
    c.protocolStrings = @[ @"jp.co.sony.srd" ];
    c.bridgeHost = @"127.0.0.1";
    c.bridgePort = 47231;
    c.displayWidth = 3840;
    c.displayHeight = 2160;
    c.redirectExternalWindows = YES;
    if (!url) {
        MN1Log(@"名乗りの設定ファイル（MN1Accessory.json）が見つかりません。仮の値を使います");
        return c;
    }
    NSData *data = [NSData dataWithContentsOfURL:url];
    NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:[NSDictionary class]]) {
        MN1Log(@"%@ を読めません。仮の値を使います", url.lastPathComponent);
        return c;
    }
    NSString * (^text)(NSString *, NSString *) = ^NSString *(NSString *key, NSString *fallback) {
        id v = json[key];
        return [v isKindOfClass:[NSString class]] ? v : fallback;
    };
    c.name = text(@"name", c.name);
    c.manufacturer = text(@"manufacturer", c.manufacturer);
    c.modelNumber = text(@"modelNumber", c.modelNumber);
    c.serialNumber = text(@"serialNumber", c.serialNumber);
    c.firmwareRevision = text(@"firmwareRevision", c.firmwareRevision);
    c.hardwareRevision = text(@"hardwareRevision", c.hardwareRevision);
    // 中継の相手は、同じ Mac（127.0.0.0/8）だけ。設定ファイルにほかの機械の番地が書いてあっても、
    // ELF-MN1 との通信を Mac の外へ送らない
    NSString *host = text(@"bridgeHost", c.bridgeHost);
    if (MN1EABridgeIsLoopbackHost(host)) c.bridgeHost = host;
    else MN1Log(@"bridgeHost（%@）は同じ Mac の番地ではないので使いません。127.0.0.1 につなぎます", host);
    if ([json[@"bridgePort"] isKindOfClass:[NSNumber class]]) c.bridgePort = [json[@"bridgePort"] unsignedShortValue];
    if ([json[@"displayWidth"] isKindOfClass:[NSNumber class]]) c.displayWidth = [json[@"displayWidth"] unsignedIntValue];
    if ([json[@"displayHeight"] isKindOfClass:[NSNumber class]]) c.displayHeight = [json[@"displayHeight"] unsignedIntValue];
    if ([json[@"placeholder"] isKindOfClass:[NSNumber class]]) c.placeholder = [json[@"placeholder"] boolValue];
    if ([json[@"redirectExternalWindows"] isKindOfClass:[NSNumber class]])
        c.redirectExternalWindows = [json[@"redirectExternalWindows"] boolValue];
    NSArray *protocols = json[@"protocolStrings"];
    if ([protocols isKindOfClass:[NSArray class]] && protocols.count > 0) {
        NSMutableArray *strings = [NSMutableArray array];
        for (id p in protocols) if ([p isKindOfClass:[NSString class]]) [strings addObject:p];
        if (strings.count > 0) c.protocolStrings = strings;
    }
    MN1Log(@"名乗りの設定：%@", url.lastPathComponent);
    return c;
}

@end

NSURL *MN1EABridgeFindConfig(NSArray<NSURL *> *directories) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *file in @[ @"MN1Accessory.local.json", @"MN1Accessory.json" ]) {
        for (NSURL *dir in directories) {
            for (NSURL *base in @[ dir, [dir URLByAppendingPathComponent:@"Data/Raw" isDirectory:YES] ]) {
                NSURL *url = [base URLByAppendingPathComponent:file];
                if ([fm fileExistsAtPath:url.path]) return url;
            }
        }
    }
    return nil;
}

// MARK: - 中継アプリとの TCP

static int MN1Connect(NSString *host, uint16_t port, int timeoutMs) {
    struct sockaddr_in address = {0};
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    if (inet_pton(AF_INET, host.UTF8String, &address.sin_addr) != 1) return -1;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    int flags = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int r = connect(fd, (struct sockaddr *)&address, sizeof(address));
    if (r != 0 && errno == EINPROGRESS) {
        struct pollfd p = {fd, POLLOUT, 0};
        int error = 0;
        socklen_t length = sizeof(error);
        if (poll(&p, 1, timeoutMs) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0) r = 0;
    }
    if (r != 0) {
        close(fd);
        return -1;
    }
    fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
    return fd;
}

static BOOL MN1SendLine(int fd, NSString *line) {
    NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = data.bytes;
    size_t sent = 0;
    while (sent < data.length) {
        ssize_t n = send(fd, bytes + sent, data.length - sent, 0);
        if (n > 0) sent += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else return NO;
    }
    return YES;
}

/// 1 行を 1 バイトずつ読む（あいさつの後ろのバイトを先に読みすぎない）。timeoutMs < 0 は待ち続ける。
static NSString *_Nullable MN1ReadLine(int fd, int timeoutMs) {
    NSMutableData *line = [NSMutableData data];
    while (line.length < 200) {
        if (timeoutMs >= 0) {
            struct pollfd p = {fd, POLLIN, 0};
            if (poll(&p, 1, timeoutMs) != 1) return nil;
        }
        uint8_t byte;
        ssize_t n = recv(fd, &byte, 1, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n != 1) return nil;
        if (byte == '\n') {
            NSString *s = [[NSString alloc] initWithData:line encoding:NSUTF8StringEncoding];
            return [s stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\r"]];
        }
        [line appendBytes:&byte length:1];
    }
    return nil;
}

// MARK: - 見張り（WATCH）

/// 中継アプリへの見張り用の接続を 1 本持ち、本体の有無を受け取る。切れたら 1 秒ごとにつなぎ直す。
@interface MN1Watcher : NSObject
@property (atomic, copy, readonly, nullable) NSString *deviceID;
- (instancetype)initWithConfig:(MN1Config *)config onChange:(void (^)(NSString *_Nullable deviceID))onChange;
- (void)start;
/// 最初の状態が分かるまで、最大 timeout 秒待つ。
- (void)waitForFirstState:(NSTimeInterval)timeout;
@end

@implementation MN1Watcher {
    MN1Config *_config;
    void (^_onChange)(NSString *_Nullable);
    dispatch_semaphore_t _first;
    BOOL _knowsFirst;
    NSLock *_lock;
    NSString *_deviceID;
}

- (instancetype)initWithConfig:(MN1Config *)config onChange:(void (^)(NSString *_Nullable))onChange {
    if ((self = [super init])) {
        _config = config;
        _onChange = [onChange copy];
        _first = dispatch_semaphore_create(0);
        _lock = [NSLock new];
    }
    return self;
}

- (NSString *)deviceID {
    [_lock lock];
    NSString *value = _deviceID;
    [_lock unlock];
    return value;
}

- (void)start {
    NSThread *thread = [[NSThread alloc] initWithTarget:self selector:@selector(run) object:nil];
    thread.name = @"MN1EABridge.watch";
    [thread start];
}

- (void)waitForFirstState:(NSTimeInterval)timeout {
    [_lock lock];
    BOOL known = _knowsFirst;
    [_lock unlock];
    if (!known) dispatch_semaphore_wait(_first, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
}

- (void)setDevice:(nullable NSString *)deviceID {
    [_lock lock];
    BOOL changed = !(deviceID == _deviceID || [deviceID isEqualToString:_deviceID]);
    _deviceID = [deviceID copy];
    BOOL first = !_knowsFirst;
    _knowsFirst = YES;
    [_lock unlock];
    if (first) dispatch_semaphore_signal(_first);
    if (changed) _onChange(deviceID);
}

- (void)run {
    BOOL reportedUnreachable = NO;
    for (;;) {
        @autoreleasepool {
            int fd = MN1Connect(_config.bridgeHost, _config.bridgePort, 500);
            if (fd >= 0 && MN1SendLine(fd, @"MN1BRIDGE/1 WATCH")) {
                reportedUnreachable = NO;
                NSString *line;
                while ((line = MN1ReadLine(fd, -1))) {
                    if ([line hasPrefix:@"PRESENT "]) [self setDevice:[line substringFromIndex:8]];
                    else if ([line isEqualToString:@"ABSENT"]) [self setDevice:nil];
                }
            } else if (!reportedUnreachable) {
                MN1Log(@"中継アプリ（%@:%u）につながりません。起動するとつながります", _config.bridgeHost, _config.bridgePort);
                reportedUnreachable = YES;
            }
            if (fd >= 0) close(fd);
            [self setDevice:nil];
        }
        sleep(1);
    }
}

@end

// MARK: - 仮想のアクセサリ

static BOOL MN1InfoPlistAllows(NSString *protocol) {
    NSArray *declared = [[NSBundle mainBundle] objectForInfoDictionaryKey:kMN1ProtocolsKey];
    return [declared isKindOfClass:[NSArray class]] && [declared containsObject:protocol];
}

/// EAAccessory / EAAccessoryManager / EASession の init を通さずに作る（本物の初期化を走らせない）。
static id MN1InitAsNSObject(id self) {
    struct objc_super sup = {self, [NSObject class]};
    return ((id(*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, @selector(init));
}

@interface MN1FakeAccessory : EAAccessory
- (instancetype)initMN1WithConfig:(MN1Config *)config connectionID:(NSUInteger)connectionID;
- (void)mn1MarkDisconnected;
@end

@implementation MN1FakeAccessory {
    MN1Config *_config;
    NSUInteger _connectionID;
    BOOL _connected;
    __weak id<EAAccessoryDelegate> _delegate;
}

- (instancetype)initMN1WithConfig:(MN1Config *)config connectionID:(NSUInteger)connectionID {
    self = MN1InitAsNSObject(self);
    if (self) {
        _config = config;
        _connectionID = connectionID;
        _connected = YES;
    }
    return self;
}

- (BOOL)isConnected { return _connected; }
- (NSUInteger)connectionID { return _connectionID; }
- (NSString *)name { return _config.name; }
- (NSString *)manufacturer { return _config.manufacturer; }
- (NSString *)modelNumber { return _config.modelNumber; }
- (NSString *)serialNumber { return _config.serialNumber; }
- (NSString *)firmwareRevision { return _config.firmwareRevision; }
- (NSString *)hardwareRevision { return _config.hardwareRevision; }
// 廃止済み（iOS 13 で廃止）。EAAccessory のふりをするので残す。Unity の Xcode は -Wdeprecated-implementations で警告するので止める
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-implementations"
- (NSString *)dockType { return @""; }
#pragma clang diagnostic pop
- (NSArray<NSString *> *)protocolStrings { return _config.protocolStrings; }
- (id<EAAccessoryDelegate>)delegate { return _delegate; }
- (void)setDelegate:(id<EAAccessoryDelegate>)delegate { _delegate = delegate; }

- (void)mn1MarkDisconnected {
    _connected = NO;
    id<EAAccessoryDelegate> delegate = _delegate;
    if ([delegate respondsToSelector:@selector(accessoryDidDisconnect:)]) [delegate accessoryDidDisconnect:self];
}

- (BOOL)isEqual:(id)object {
    return [object isKindOfClass:[MN1FakeAccessory class]] && ((MN1FakeAccessory *)object)->_connectionID == _connectionID;
}
- (NSUInteger)hash { return _connectionID; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<MN1FakeAccessory %@ id=0x%lx %@>", _config.name, (unsigned long)_connectionID,
                                      _connected ? @"connected" : @"disconnected"];
}

@end

// MARK: - 仮想のセッション

@interface MN1FakeSession : EASession
/// new で始まるので +1 で返す（自動解放プールに残さない。残ると閉じたあとも「2 つ目」と判定される）。
+ (nullable instancetype)newMN1SessionWithAccessory:(MN1FakeAccessory *)accessory protocol:(NSString *)protocol;
- (void)mn1EndStreams;
@end

static NSHashTable<MN1FakeSession *> *gSessions;  // 弱い参照
static NSLock *gSessionsLock;
static MN1Config *gConfig;

@implementation MN1FakeSession {
    MN1FakeAccessory *_accessory;
    NSString *_protocolString;
    NSInputStream *_inputStream;
    NSOutputStream *_outputStream;
}

+ (nullable instancetype)newMN1SessionWithAccessory:(MN1FakeAccessory *)accessory protocol:(NSString *)protocol {
    if (!accessory.isConnected) {
        MN1Log(@"セッションを開けません：アクセサリが外れています");
        return nil;
    }
    if (![accessory.protocolStrings containsObject:protocol]) {
        MN1Log(@"セッションを開けません：アクセサリが %@ に対応していません", protocol);
        return nil;
    }
    if (!MN1InfoPlistAllows(protocol)) {
        MN1Log(@"セッションを開けません：Info.plist の %@ に %@ がありません", kMN1ProtocolsKey, protocol);
        return nil;
    }
    BOOL duplicate = NO;
    @autoreleasepool {  // 弱い参照から取り出した分を、ここで手放す
        [gSessionsLock lock];
        for (MN1FakeSession *s in gSessions)
            if ([s.accessory isEqual:accessory] && [s.protocolString isEqualToString:protocol]) duplicate = YES;
        [gSessionsLock unlock];
    }
    if (duplicate) {
        MN1Log(@"セッションを開けません：%@ のセッションがすでにあります", protocol);
        return nil;
    }

    int fd = -1;
    NSString *why = nil;
    for (int attempt = 0; attempt < 20 && fd < 0; attempt++) {
        int s = MN1Connect(gConfig.bridgeHost, gConfig.bridgePort, 1000);
        if (s < 0) {
            why = [NSString stringWithFormat:@"中継アプリ（%@:%u）につながりません", gConfig.bridgeHost, gConfig.bridgePort];
            break;
        }
        NSString *reply = MN1SendLine(s, [@"MN1BRIDGE/1 SESSION " stringByAppendingString:protocol]) ? MN1ReadLine(s, 2000) : nil;
        if ([reply isEqualToString:@"OK"]) {
            fd = s;
            break;
        }
        close(s);
        why = reply ? [NSString stringWithFormat:@"中継アプリの返事：%@", reply] : @"中継アプリから返事がありません";
        if (![reply isEqualToString:@"ERR busy"]) break;
        usleep(50 * 1000);  // 前のセッションの後片付け（約 100 ms）を待つ
    }
    if (fd < 0) {
        MN1Log(@"セッションを開けません：%@", why);
        return nil;
    }

    MN1FakeSession *session = [[self alloc] initMN1WithAccessory:accessory protocol:protocol socket:fd];
    [gSessionsLock lock];
    [gSessions addObject:session];
    [gSessionsLock unlock];
    return session;
}

- (instancetype)initMN1WithAccessory:(MN1FakeAccessory *)accessory protocol:(NSString *)protocol socket:(int)fd {
    self = MN1InitAsNSObject(self);
    if (self) {
        _accessory = accessory;
        _protocolString = [protocol copy];
        CFReadStreamRef readStream = NULL;
        CFWriteStreamRef writeStream = NULL;
        CFStreamCreatePairWithSocket(kCFAllocatorDefault, fd, &readStream, &writeStream);
        // 2 本とも閉じたら、ソケットも閉じる
        CFReadStreamSetProperty(readStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanTrue);
        CFWriteStreamSetProperty(writeStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanTrue);
        _inputStream = (__bridge_transfer NSInputStream *)readStream;
        _outputStream = (__bridge_transfer NSOutputStream *)writeStream;
    }
    return self;
}

- (EAAccessory *)accessory { return _accessory; }
- (NSString *)protocolString { return _protocolString; }
- (NSInputStream *)inputStream { return _inputStream; }
- (NSOutputStream *)outputStream { return _outputStream; }

/// 本体が外れた：ストリームを終わり（EndEncountered）にする。どちらかがまだ閉じていなければソケットは生きている。
- (void)mn1EndStreams {
    NSStream *open = nil;
    if (_inputStream.streamStatus != NSStreamStatusClosed && _inputStream.streamStatus != NSStreamStatusNotOpen) open = _inputStream;
    else if (_outputStream.streamStatus != NSStreamStatusClosed && _outputStream.streamStatus != NSStreamStatusNotOpen) open = _outputStream;
    NSData *handle = [open propertyForKey:(__bridge NSString *)kCFStreamPropertySocketNativeHandle];
    if (handle.length == sizeof(CFSocketNativeHandle)) {
        CFSocketNativeHandle fd;
        [handle getBytes:&fd length:sizeof(fd)];
        shutdown(fd, SHUT_RDWR);
    }
}

@end

// MARK: - 仮想の外部ディスプレイ（iOS だけ）
//
// iPhone では ELF-MN1 が外部ディスプレイとしてつながり、Sony のランタイムは Init のときにその解像度を読む
// （公開 API に解像度を渡す関数は無い。公式の Unity プラグインも 2 つ目のディスプレイを前提にしている）。
// Mac 上の iOS アプリには外部ディスプレイが見えないので、本体がつながっている間だけ、UIScreen の公開 API を
// ドキュメントどおりに作った仮想の画面を 2 つ目として見せる。
//
// 仮想の画面そのものは描画先にならない。そこで、アプリが仮想の画面にウィンドウを置こうとしたら
// （-[UIWindow setScreen:]。Unity の iOS 側は外部ディスプレイ用のウィンドウをこう作る）、
// そのウィンドウをアプリ自身のシーン（ELF-MN1 の画面で全画面にしたウィンドウ）の一番手前へ移す（docs/HOW_IT_WORKS.md）。

#if TARGET_OS_IOS

/// 仮想の画面の大きさ。画素数（nativeBounds・currentMode）は設定ファイルの値で固定。
/// ポイントと倍率は、ウィンドウを移すときに、移し先のシーンの画素数が同じなら、そのシーンに合わせる。
typedef struct {
    CGSize pixels;
    CGRect bounds;
    CGFloat scale, nativeScale;
} MN1ScreenGeometry;

static MN1ScreenGeometry gFakeGeometry;
static NSLock *gFakeGeometryLock;

static MN1ScreenGeometry MN1GetFakeGeometry(void) {
    [gFakeGeometryLock lock];
    MN1ScreenGeometry g = gFakeGeometry;
    [gFakeGeometryLock unlock];
    return g;
}

static void MN1SetFakeGeometry(MN1ScreenGeometry g) {
    [gFakeGeometryLock lock];
    gFakeGeometry = g;
    [gFakeGeometryLock unlock];
}

@interface MN1FakeScreenMode : UIScreenMode
- (instancetype)initMN1WithSize:(CGSize)size;
@end

@implementation MN1FakeScreenMode {
    CGSize _size;
}
- (instancetype)initMN1WithSize:(CGSize)size {
    self = MN1InitAsNSObject(self);
    if (self) _size = size;
    return self;
}
- (CGSize)size { return _size; }
- (CGFloat)pixelAspectRatio { return 1; }
- (NSString *)description { return [NSString stringWithFormat:@"<MN1FakeScreenMode %.0fx%.0f>", _size.width, _size.height]; }
@end

/// 仮想の画面の座標空間（原点 0,0。大きさは仮想の画面のポイント）。
@interface MN1FakeCoordinateSpace : NSObject <UICoordinateSpace>
@end

@implementation MN1FakeCoordinateSpace
- (CGRect)bounds { return MN1GetFakeGeometry().bounds; }
- (CGPoint)convertPoint:(CGPoint)point toCoordinateSpace:(id<UICoordinateSpace>)coordinateSpace { return point; }
- (CGPoint)convertPoint:(CGPoint)point fromCoordinateSpace:(id<UICoordinateSpace>)coordinateSpace { return point; }
- (CGRect)convertRect:(CGRect)rect toCoordinateSpace:(id<UICoordinateSpace>)coordinateSpace { return rect; }
- (CGRect)convertRect:(CGRect)rect fromCoordinateSpace:(id<UICoordinateSpace>)coordinateSpace { return rect; }
@end

@interface MN1FakeScreen : UIScreen
- (instancetype)initMN1WithSize:(CGSize)size;
@end

@implementation MN1FakeScreen {
    MN1FakeScreenMode *_mode;
    MN1FakeCoordinateSpace *_space;
}
- (instancetype)initMN1WithSize:(CGSize)size {
    self = MN1InitAsNSObject(self);
    if (self) {
        _mode = [[MN1FakeScreenMode alloc] initMN1WithSize:size];
        _space = [MN1FakeCoordinateSpace new];
    }
    return self;
}
- (CGRect)bounds { return MN1GetFakeGeometry().bounds; }
- (CGRect)nativeBounds {
    CGSize p = MN1GetFakeGeometry().pixels;
    return CGRectMake(0, 0, p.width, p.height);
}
- (CGFloat)scale { return MN1GetFakeGeometry().scale; }
- (CGFloat)nativeScale { return MN1GetFakeGeometry().nativeScale; }
- (UIScreenMode *)currentMode { return _mode; }
- (void)setCurrentMode:(UIScreenMode *)currentMode {}
- (UIScreenMode *)preferredMode { return _mode; }
- (NSArray<UIScreenMode *> *)availableModes { return @[ _mode ]; }
- (UIScreen *)mirroredScreen { return nil; }
- (NSInteger)maximumFramesPerSecond { return 60; }
// Unity 6000.3 は、メイン以外の画面について HDR の明るさの余裕を毎フレーム読む。UIScreen の初期化を通していないので、
// UIKit の実装に任せず、ここで「余裕なし（1.0）」と答える
- (CGFloat)potentialEDRHeadroom { return 1; }
- (CGFloat)currentEDRHeadroom { return 1; }
- (CGFloat)brightness { return 1; }
- (void)setBrightness:(CGFloat)brightness {}
- (BOOL)wantsSoftwareDimming { return NO; }
- (void)setWantsSoftwareDimming:(BOOL)wantsSoftwareDimming {}
- (UIScreenOverscanCompensation)overscanCompensation { return UIScreenOverscanCompensationNone; }
- (void)setOverscanCompensation:(UIScreenOverscanCompensation)overscanCompensation {}
- (UIEdgeInsets)overscanCompensationInsets { return UIEdgeInsetsZero; }
- (BOOL)isCaptured { return NO; }
- (id<UICoordinateSpace>)coordinateSpace { return _space; }
- (id<UICoordinateSpace>)fixedCoordinateSpace { return _space; }
- (UITraitCollection *)traitCollection { return [UITraitCollection traitCollectionWithDisplayScale:MN1GetFakeGeometry().scale]; }
- (NSString *)description {
    MN1ScreenGeometry g = MN1GetFakeGeometry();
    return [NSString stringWithFormat:@"<MN1FakeScreen %.0fx%.0f px, %.0fx%.0f pt x%.2f>", g.pixels.width, g.pixels.height,
                                      g.bounds.size.width, g.bounds.size.height, g.scale];
}
@end

static MN1FakeScreen *gFakeScreen;
static BOOL gFakeScreenConnected;

// MARK: 外部ディスプレイ用のウィンドウを、アプリのシーンへ移す

// 2 画面の形（Mac の標準）：設定などの画面（Unity の Display 0）はアプリのふつうのウィンドウのまま、
// 立体の映像（Display 1）は、ELF-MN1 の画面いっぱいに出す専用のウィンドウに出す。あとの「Mac の画面選び」で用意する。
static BOOL gTwoScreens;
static CGFloat gTargetScale = 2;
static void MN1HostStereoView(UIView *view);
static void MN1HideStereoWindow(void);

static BOOL gRedirectEnabled;
static NSHashTable<UIWindow *> *gRedirectedWindows;  // 移したウィンドウ（弱い参照）
static NSHashTable<UIWindow *> *gPendingWindows;     // シーンがまだ無くて、移すのを待っているウィンドウ
/// Unity 6 の sceneForScreen: で、仮想の画面に対してアプリのシーンを返した直後だけ入る（次の setWindowScene: で整える）
static __weak UIWindowScene *gExpectedScene;

/// 移し先：アプリのウィンドウシーン（前面で動いているものを優先）。
static UIWindowScene *_Nullable MN1HostScene(void) {
    UIWindowScene *best = nil;
    NSInteger bestRank = -1;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        NSInteger rank = 0;
        switch (scene.activationState) {
            case UISceneActivationStateForegroundActive: rank = 3; break;
            case UISceneActivationStateForegroundInactive: rank = 2; break;
            case UISceneActivationStateBackground: rank = 1; break;
            default: rank = 0; break;
        }
        if (rank > bestRank) {
            best = (UIWindowScene *)scene;
            bestRank = rank;
        }
    }
    return best;
}

/// シーンの大きさ（ポイント）。
static CGRect MN1SceneBounds(UIWindowScene *scene) {
    if (@available(iOS 26.0, *)) return scene.effectiveGeometry.coordinateSpace.bounds;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return scene.coordinateSpace.bounds;
#pragma clang diagnostic pop
}

/// 移し先のシーンの画素数が ELF-MN1 と同じなら、仮想の画面のポイントと倍率をそのシーンに合わせる。
/// こうすると、仮想の画面の大きさで作られたビュー（Unity は _screen.bounds と倍率で作る）が、移し先にぴったり重なる。
static void MN1FollowHostGeometry(UIWindowScene *scene) {
    MN1ScreenGeometry g = MN1GetFakeGeometry();
    CGRect hostBounds = MN1SceneBounds(scene);
    CGFloat hostScale = scene.screen.scale;
    CGSize hostPixels = CGSizeMake(round(hostBounds.size.width * hostScale), round(hostBounds.size.height * hostScale));
    if (CGSizeEqualToSize(hostPixels, g.pixels)) {
        if (!CGRectEqualToRect(g.bounds, hostBounds) || g.scale != hostScale) {
            g.bounds = CGRectMake(0, 0, hostBounds.size.width, hostBounds.size.height);
            g.scale = hostScale;
            g.nativeScale = scene.screen.nativeScale;
            MN1SetFakeGeometry(g);
            MN1Log(@"仮想の外部ディスプレイを、アプリの画面（%.0f×%.0f pt ×%.2f）に合わせました", hostBounds.size.width,
                   hostBounds.size.height, hostScale);
        }
    } else {
        MN1Log(@"注意：アプリの画面が %.0f×%.0f 画素で、ELF-MN1（%.0f×%.0f）と違います。"
               @"ELF-MN1 の画面がアクティブな状態で起動し、全画面にしてください（このままでは立体に見えません）",
               hostPixels.width, hostPixels.height, g.pixels.width, g.pixels.height);
    }
}

/// 移したウィンドウに付ける、何もしない rootViewController（どの向きにも従う）。
@interface MN1PassiveViewController : UIViewController
@end
@implementation MN1PassiveViewController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

/// 移したウィンドウの中の Metal の描画先（CAMetalLayer.drawableSize）を、画素数（ポイント×倍率）に合わせる。
/// Unity は外部ディスプレイ用のビューを作るとき drawableSize をポイントの大きさにする（DisplayManager.mm の createWithWindow:andView:）。
/// 本物の外部ディスプレイは倍率 1 なのでそれで合うが、仮想の画面を倍率 2 の Mac の画面に合わせると、
/// Unity が描く 3840×2160 と描画先の 1920×1080 が食い違い、何も映らない（2026-11-22）。
static void MN1FixDrawableSizes(UIWindow *window) {
    for (UIView *view in window.subviews) {
        if (![view.layer isKindOfClass:[CAMetalLayer class]]) continue;
        CAMetalLayer *layer = (CAMetalLayer *)view.layer;
        CGSize want = CGSizeMake(round(view.bounds.size.width * view.contentScaleFactor), round(view.bounds.size.height * view.contentScaleFactor));
        if (want.width < 1 || want.height < 1 || CGSizeEqualToSize(layer.drawableSize, want)) continue;
        MN1Log(@"移したウィンドウの描画先を %.0f×%.0f → %.0f×%.0f 画素に合わせました", layer.drawableSize.width, layer.drawableSize.height,
               want.width, want.height);
        layer.drawableSize = want;
    }
}

/// 移したウィンドウを、シーンいっぱいにして、アプリ本来の画面（Unity の Display 0）より手前に出す。
static void MN1PlaceRedirectedWindow(UIWindow *window, UIWindowScene *scene) {
    if (!window.rootViewController) {
        // Unity の外部ディスプレイ用のウィンドウには rootViewController が無い。UIKit はそういうウィンドウを縦向き専用として扱い、
        // 横向きのシーン（Mac 上の iPad アプリ）の中では 90 度回して置く（2026-11-22、映像が回って 840 画素ずれた）。
        // 何もしない透明の rootViewController を付けて、シーンの向きに従わせる。Unity のビューはこの後に手前へ足される
        MN1PassiveViewController *root = [MN1PassiveViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        root.view.userInteractionEnabled = NO;
        // rootViewController を入れると、UIKit はウィンドウにあったビューを外す。先に足されていたビュー
        // （古い Unity は、画面を渡す前にビューを足すことがある）は、元の順で手前に戻す
        NSArray<UIView *> *existing = [window.subviews copy];
        window.rootViewController = root;
        for (UIView *view in existing) [window addSubview:view];
    }
    window.frame = MN1SceneBounds(scene);
    window.windowLevel = UIWindowLevelNormal + 1;  // ELF-MN1 に出すのはこちらの映像
    [gRedirectedWindows addObject:window];
    // ビューはこの直後に作られる（Unity 6）ので、次の回と、念のため少し後にも合わせる
    __weak UIWindow *weakPlaced = window;
    dispatch_async(dispatch_get_main_queue(), ^{ if (weakPlaced) MN1FixDrawableSizes(weakPlaced); });
    for (NSNumber *delay in @[ @0.2, @1, @3 ]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakPlaced) MN1FixDrawableSizes(weakPlaced);
        });
    }
    MN1Log(@"外部ディスプレイ用のウィンドウを、アプリのウィンドウ（%.0f×%.0f pt）の手前へ移しました",
           window.frame.size.width, window.frame.size.height);
    // 調べるとき（MN1_DEBUG=1）だけ、移した後のようすを残す（見えないときの手がかり：隠れている／大きさ／重なり順／中身の層）
    __weak UIWindow *weakWindow = window;
    for (NSNumber *delay in MN1DebugEnabled() ? @[ @3 ] : @[]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIWindow *w = weakWindow;
            if (!w) { MN1Log(@"移したウィンドウ（%@ 秒後）：もうありません", delay); return; }
            NSMutableArray *order = [NSMutableArray array];
            for (UIWindow *other in w.windowScene.windows)
                [order addObject:[NSString stringWithFormat:@"%@%@(level %.0f%@)", other == w ? @"★" : @"", NSStringFromClass(other.class),
                                                            other.windowLevel, other.hidden ? @", 隠れ" : @""]];
            NSMutableArray *views = [NSMutableArray array];
            for (UIView *v in w.subviews) {
                CALayer *l = v.layer;
                NSString *metal = @"";
                if ([l isKindOfClass:[CAMetalLayer class]]) {
                    CAMetalLayer *m = (CAMetalLayer *)l;
                    metal = [NSString stringWithFormat:@" drawable=%.0f×%.0f fmt=%lu", m.drawableSize.width, m.drawableSize.height,
                                                       (unsigned long)m.pixelFormat];
                }
                [views addObject:[NSString stringWithFormat:@"%@ frame=%@ scale=%.2f hidden=%d layer=%@ opaque=%d%@", NSStringFromClass(v.class),
                                                            NSStringFromCGRect(v.frame), v.contentScaleFactor, v.hidden,
                                                            NSStringFromClass(l.class), l.opaque, metal]];
            }
            MN1Log(@"移したウィンドウ（%@ 秒後）：hidden=%d alpha=%.2f frame=%@ 中身=[%@] 重なり=%@", delay, w.hidden, w.alpha,
                   NSStringFromCGRect(w.frame), [views componentsJoinedByString:@" | "], [order componentsJoinedByString:@" < "]);
        });
    }
}

static void MN1MoveWindowToHost(UIWindow *window, UIWindowScene *scene) {
    MN1FollowHostGeometry(scene);
    window.windowScene = scene;
    MN1PlaceRedirectedWindow(window, scene);
}

static void MN1MovePendingWindows(void) {
    UIWindowScene *scene = MN1HostScene();
    if (!scene) return;
    for (UIWindow *window in gPendingWindows.allObjects) {
        BOOL visible = !window.hidden;
        MN1MoveWindowToHost(window, scene);
        if (visible) window.hidden = NO;
    }
    [gPendingWindows removeAllObjects];
}

/// Unity 6（6000.0.68f1 以降の UIScene 対応版）の外部ディスプレイへの対応。
/// Unity の iOS 側（Classes/Unity/DisplayManager.mm）は、外部ディスプレイ用のウィンドウを
///   window = [[UIWindow alloc] initWithFrame:_screen.bounds];
///   window.windowScene = [self sceneForScreen:_screen];   // その画面を持つシーンを connectedScenes から探す
/// の順で作る（setScreen: は使わない）。仮想の画面にはシーンが無いので、そのままではウィンドウがどこにも出ない。
/// そこで DisplayConnection の sceneForScreen: を、仮想の画面のときだけアプリのシーンを返すようにし、
/// 直後の setWindowScene: でウィンドウをシーンいっぱい・手前に整える。Unity のファイルには手を入れない（実行時の差し替え）。
static void MN1InstallUnitySceneLookup(void) {
    Class cls = NSClassFromString(@"DisplayConnection");
    SEL lookup = NSSelectorFromString(@"sceneForScreen:");
    Method lookupMethod = cls ? class_getInstanceMethod(cls, lookup) : NULL;
    if (!lookupMethod) return;  // Unity でない、または sceneForScreen: の無い古い Unity（setScreen: の差し替えで足りる）
    IMP originalLookup = method_getImplementation(lookupMethod);
    method_setImplementation(lookupMethod, imp_implementationWithBlock(^UIWindowScene *(__unsafe_unretained id conn, UIScreen *screen) {
        if (gFakeScreen && screen == gFakeScreen) {
            if (!gRedirectEnabled) return nil;  // 本来どおり（仮想の画面にシーンは無い）
            if (gTwoScreens) return nil;        // 2 画面：UIKit のシーンには入れない。映像の層を、専用のウィンドウへ移す
            UIWindowScene *scene = MN1HostScene();
            if (!scene) {
                MN1Log(@"アプリのシーンがまだ無いので、外部ディスプレイ用のウィンドウを移せません");
                return nil;
            }
            MN1FollowHostGeometry(scene);
            gExpectedScene = scene;
            dispatch_async(dispatch_get_main_queue(), ^{ gExpectedScene = nil; });  // 直後に使われなければ忘れる
            return scene;
        }
        return ((UIWindowScene * (*)(id, SEL, UIScreen *)) originalLookup)(conn, lookup, screen);
    }));

    // 描画先の大きさ（CAMetalLayer.drawableSize）を、Unity がビューを受け取ったその場で画素数に直す。
    // Unity は createWithWindow:andView: の中で drawableSize をポイントの大きさにし、同じ呼び出しの続きで描画用のバッファーを作る。
    // Unity 6000.3 は、そのときの drawableSize でバッファーの大きさを決める（6000.0 は別に持つ）ので、
    // あとから直すと、3840×2160 の描画先に 1920×1080 の分しか描かれない（左上の 4 分の 1 だけ映る。2026-11-22、実機）。
    SEL adopt = NSSelectorFromString(@"createWithWindow:andView:");
    Method adoptMethod = class_getInstanceMethod(cls, adopt);
    if (adoptMethod) {
        IMP originalAdopt = method_getImplementation(adoptMethod);
        method_setImplementation(adoptMethod, imp_implementationWithBlock(^(__unsafe_unretained id conn, UIWindow *window, UIView *view) {
            ((void (*)(id, SEL, UIWindow *, UIView *))originalAdopt)(conn, adopt, window, view);
            if (![view.layer isKindOfClass:[CAMetalLayer class]]) return;
            // 仮想の外部ディスプレイ用のものだけ
            SEL screenSel = NSSelectorFromString(@"screen");
            BOOL forFake = [conn respondsToSelector:screenSel] && gFakeScreen
                           && ((id (*)(id, SEL))objc_msgSend)(conn, screenSel) == gFakeScreen;
            if (!forFake && ![gRedirectedWindows containsObject:window]) return;
            CAMetalLayer *layer = (CAMetalLayer *)view.layer;
            CGSize want = CGSizeMake(round(view.bounds.size.width * view.contentScaleFactor), round(view.bounds.size.height * view.contentScaleFactor));
            if (want.width >= 1 && want.height >= 1 && !CGSizeEqualToSize(layer.drawableSize, want)) {
                MN1Log(@"外部ディスプレイ用の描画先を、作られたその場で %.0f×%.0f → %.0f×%.0f 画素に合わせました", layer.drawableSize.width,
                       layer.drawableSize.height, want.width, want.height);
                layer.drawableSize = want;
            }
            if (gTwoScreens && gRedirectEnabled) {
                // Unity はこの直後にビューをウィンドウへ足す（層がそちらへ付く）。その後で、専用のウィンドウへ移す
                __weak UIView *weakView = view;
                for (NSNumber *delay in @[ @0, @0.3, @1, @3 ]) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (weakView) MN1HostStereoView(weakView);
                    });
                }
            }
        }));
    }

    SEL setScene = @selector(setWindowScene:);
    Method setSceneMethod = class_getInstanceMethod([UIWindow class], setScene);
    IMP originalSetScene = method_getImplementation(setSceneMethod);
    method_setImplementation(setSceneMethod, imp_implementationWithBlock(^(__unsafe_unretained UIWindow *window, UIWindowScene *scene) {
        ((void (*)(id, SEL, UIWindowScene *))originalSetScene)(window, setScene, scene);
        UIWindowScene *expected = gExpectedScene;
        if (expected && scene == expected) {
            gExpectedScene = nil;
            MN1PlaceRedirectedWindow(window, scene);
        }
    }));
    MN1Log(@"Unity の外部ディスプレイ（DisplayConnection の sceneForScreen:）に合わせました");
}

/// -[UIWindow setScreen:] の差し替え。仮想の画面のときだけ横取りし、それ以外は元の処理。
static void MN1InstallWindowRedirect(void) {
    gRedirectedWindows = [NSHashTable weakObjectsHashTable];
    gPendingWindows = [NSHashTable weakObjectsHashTable];
    SEL sel = @selector(setScreen:);
    Method method = class_getInstanceMethod([UIWindow class], sel);
    if (!method) {
        MN1Log(@"注意：-[UIWindow setScreen:] が無いので、外部ディスプレイ用のウィンドウは移せません");
        return;
    }
    IMP original = method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(__unsafe_unretained UIWindow *window, UIScreen *screen) {
        if (gFakeScreen && screen == gFakeScreen) {
            if (!gRedirectEnabled) {
                MN1Log(@"仮想の外部ディスプレイへのウィンドウは移しません（MN1_SCREEN_REDIRECT=off）");
                return;  // 仮想の画面は UIKit に渡さない
            }
            UIWindowScene *scene = MN1HostScene();
            if (scene) {
                MN1MoveWindowToHost(window, scene);
            } else {
                [gPendingWindows addObject:window];
                MN1Log(@"アプリのシーンがまだ無いので、外部ディスプレイ用のウィンドウはシーンができてから移します");
            }
            return;
        }
        ((void (*)(id, SEL, UIScreen *))original)(window, sel, screen);
    }));
    [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) { MN1MovePendingWindows(); }];
    MN1InstallUnitySceneLookup();
}

static void MN1InstallFakeScreen(MN1Config *config) {
    gFakeGeometryLock = [NSLock new];
    CGSize pixels = CGSizeMake(config.displayWidth, config.displayHeight);
    if (gTwoScreens && gTargetScale > 0) {
        // Unity は、仮想の画面のポイントと倍率でビューを作る。ELF-MN1 の画面と同じ（3840×2160 画素＝1920×1080 pt ×2）にしておく
        MN1SetFakeGeometry((MN1ScreenGeometry){pixels, CGRectMake(0, 0, pixels.width / gTargetScale, pixels.height / gTargetScale),
                                               gTargetScale, gTargetScale});
    } else {
        MN1SetFakeGeometry((MN1ScreenGeometry){pixels, CGRectMake(0, 0, pixels.width, pixels.height), 1, 1});
    }
    gFakeScreen = [[MN1FakeScreen alloc] initMN1WithSize:pixels];
    Method method = class_getClassMethod([UIScreen class], @selector(screens));
    IMP original = method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^NSArray<UIScreen *> *(__unsafe_unretained id cls) {
        NSArray *screens = ((NSArray * (*)(id, SEL)) original)(cls, @selector(screens));
        return gFakeScreenConnected ? [screens arrayByAddingObject:gFakeScreen] : screens;
    }));
    const char *env = getenv("MN1_SCREEN_REDIRECT");
    gRedirectEnabled = config.redirectExternalWindows && !(env && strcmp(env, "off") == 0);
    MN1InstallWindowRedirect();
    MN1Log(@"仮想の外部ディスプレイ：%u×%u（ウィンドウを%@）", config.displayWidth, config.displayHeight,
           !gRedirectEnabled ? @"移さない" : gTwoScreens ? @"ELF-MN1 の専用のウィンドウへ移す" : @"アプリのシーンへ移す");
}

static BOOL gPlacementEnabled;
static void MN1ChooseTargetByName(void);

/// 本体の有無に合わせて、仮想の画面を出し入れする（メインスレッド）。
static void MN1SetFakeScreenConnected(BOOL connected, BOOL notify) {
    if (!gFakeScreen || gFakeScreenConnected == connected) return;
    if (connected && gPlacementEnabled) MN1ChooseTargetByName();   // Unity が仮想の画面の大きさを読む前に決める
    gFakeScreenConnected = connected;
    if (!connected) {
        // 外れたら、移したウィンドウを隠す（止まった映像が手前に残らないように）。片付けはアプリに任せる
        MN1HideStereoWindow();
        for (UIWindow *window in gRedirectedWindows.allObjects) window.hidden = YES;
        [gRedirectedWindows removeAllObjects];
        [gPendingWindows removeAllObjects];
    }
    void (^post)(void) = ^{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // iOS 16 で廃止予定だが、外部ディスプレイの公開 API として残っている
        [[NSNotificationCenter defaultCenter] postNotificationName:connected ? UIScreenDidConnectNotification : UIScreenDidDisconnectNotification
                                                            object:gFakeScreen];
#pragma clang diagnostic pop
    };
    if (notify) {
        post();
    } else if (connected) {
        // 本体は「起動時からつながっていた」として通知なしで一覧に入れる（EA の本物と同じ）が、画面は別に知らせる。
        // Unity は起動時に [UIScreen screens] を一度読み、あとは UIScreenDidConnectNotification だけを見る。
        // Sony のランタイムが EA を初めて問い合わせるのはその後なので、通知が無いと Display.displays に仮想の画面が入らない
        // （2026-11-22、Unity 6000.0.85f2 で「Device not found」）。問い合わせの途中で Unity を動かさないよう、次の回で送る
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gFakeScreenConnected) post();
        });
    }
}

UIScreen *_Nullable MN1EABridgeFakeScreen(void) { return gFakeScreenConnected ? gFakeScreen : nil; }

// MARK: Mac の画面選び（Mac 上の iOS アプリを ELF-MN1 の画面で全画面にする）
//
// 分かっていること（2026-11-22、macOS 26・Mac mini M4 で確かめた）：
// - 描画の大きさ（シーンのポイントと倍率）は、アプリのプロセスが始まった瞬間に macOS が「いま使っている画面」
//   （キーウィンドウのある画面）を見て決め、あとでウィンドウを移しても変わらない。アプリの中からは変えられない
//   （差し替え部品が読み込まれる前に決まっている）。→ 起動の前に、補助の mn1front が ELF-MN1 の画面にキーウィンドウを出す。
// - ウィンドウ自体は、それでもメインディスプレイ側に開くことがある。→ ここで ELF-MN1 の画面へ移して全画面にする
//   （AppKit の公開 API の NSScreen・NSWindow を、名前で探して呼ぶ）。
// - ウィンドウの位置の記憶（NSWindow の frame autosave）を書き換える手と、+[NSScreen mainScreen] を差し替える手は効かなかった。
// 止めるとき：MN1_SCREEN_PLACEMENT=off

static uint32_t gTargetDisplayID;     // ELF-MN1 の CGDirectDisplayID（0＝見つからない）

static id MN1Msg(id obj, NSString *sel) { return ((id (*)(id, SEL))objc_msgSend)(obj, NSSelectorFromString(sel)); }
static CGRect MN1RectMsg(id obj, NSString *sel) { return ((CGRect (*)(id, SEL))objc_msgSend)(obj, NSSelectorFromString(sel)); }

/// ELF-MN1 と同じ画素数の画面（メイン以外）。ふつうは 1 つだけ。
static struct { uint32_t displayID; CGFloat scale; } gCandidates[16];
static int gCandidateCount;

/// 同じ画素数の画面が 2 つ以上あるとき（ほかの 4K モニターがある、など）は、名前で ELF-MN1 を選び直す。
/// 名前は AppKit に聞くので、+load では調べられない。メインスレッドで、最初に画面を使う前に 1 回だけ行う。
static void MN1ChooseTargetByName(void) {
    static BOOL done;
    if (done || gCandidateCount < 2) return;
    Class cls = NSClassFromString(@"NSScreen");
    if (!cls || ![cls instancesRespondToSelector:NSSelectorFromString(@"localizedName")]) return;
    done = YES;
    for (id screen in (NSArray *)MN1Msg(cls, @"screens")) {
        NSString *name = MN1Msg(screen, @"localizedName");
        if ([name rangeOfString:@"SR Display" options:NSCaseInsensitiveSearch].location == NSNotFound
            && [name rangeOfString:@"ELF-MN" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
        uint32_t displayID = [MN1Msg(screen, @"deviceDescription")[@"NSScreenNumber"] unsignedIntValue];
        for (int i = 0; i < gCandidateCount; i++) {
            if (gCandidates[i].displayID != displayID) continue;
            if (displayID != gTargetDisplayID) {
                gTargetDisplayID = displayID;
                gTargetScale = gCandidates[i].scale;
                if (gTwoScreens && gTargetScale > 0) {
                    CGSize pixels = CGSizeMake(gConfig.displayWidth, gConfig.displayHeight);
                    MN1SetFakeGeometry((MN1ScreenGeometry){pixels, CGRectMake(0, 0, pixels.width / gTargetScale, pixels.height / gTargetScale),
                                                           gTargetScale, gTargetScale});
                }
            }
            MN1Log(@"画面選び：同じ画素数の画面が %d つあるので、名前で選びました：%@（画面 %u）", gCandidateCount, name, displayID);
            return;
        }
    }
    MN1Log(@"画面選び：同じ画素数の画面が %d つあり、名前では ELF-MN1 を見分けられません。画面 %u を使います", gCandidateCount, gTargetDisplayID);
}

static id _Nullable MN1TargetNSScreen(void) {
    if (!gTargetDisplayID) return nil;
    MN1ChooseTargetByName();
    Class cls = NSClassFromString(@"NSScreen");
    for (id screen in (NSArray *)MN1Msg(cls, @"screens")) {
        NSDictionary *desc = MN1Msg(screen, @"deviceDescription");
        if ([desc[@"NSScreenNumber"] unsignedIntValue] == gTargetDisplayID) return screen;
    }
    return nil;
}

/// +load から呼ぶ。AppKit・UIKit には触れず、CoreGraphics（dlsym）と NSUserDefaults だけを使う。
static void MN1PrepareMacPlacement(MN1Config *config) {
    const char *env = getenv("MN1_SCREEN_PLACEMENT");
    if (env && strcmp(env, "off") == 0) return;
    typedef int32_t (*ListFn)(uint32_t, uint32_t *, uint32_t *);
    typedef CGRect (*BoundsFn)(uint32_t);
    typedef uint32_t (*MainFn)(void);
    typedef void *(*ModeFn)(uint32_t);
    typedef size_t (*ModeSizeFn)(void *);
    typedef void (*ModeReleaseFn)(void *);
    // 画面が眠っている間は「動いている画面」の一覧が空になるので、つながっている画面の一覧を使う（2026-11-22）
    ListFn list = (ListFn)dlsym(RTLD_DEFAULT, "CGGetOnlineDisplayList");
    BoundsFn bounds = (BoundsFn)dlsym(RTLD_DEFAULT, "CGDisplayBounds");
    MainFn mainID = (MainFn)dlsym(RTLD_DEFAULT, "CGMainDisplayID");
    ModeFn copyMode = (ModeFn)dlsym(RTLD_DEFAULT, "CGDisplayCopyDisplayMode");
    ModeSizeFn modeW = (ModeSizeFn)dlsym(RTLD_DEFAULT, "CGDisplayModeGetPixelWidth");
    ModeSizeFn modeH = (ModeSizeFn)dlsym(RTLD_DEFAULT, "CGDisplayModeGetPixelHeight");
    ModeReleaseFn modeRelease = (ModeReleaseFn)dlsym(RTLD_DEFAULT, "CGDisplayModeRelease");
    if (!list || !bounds || !mainID || !copyMode || !modeW || !modeH || !modeRelease) {
        MN1Log(@"画面選び：CoreGraphics の関数が見つからないので、何もしません");
        return;
    }
    uint32_t ids[16], count = 0;
    if (list(16, ids, &count) != 0) return;
    uint32_t mainDisplay = mainID();
    CGRect targetBounds = CGRectZero;
    for (uint32_t i = 0; i < count; i++) {
        void *mode = copyMode(ids[i]);
        size_t w = mode ? modeW(mode) : 0, h = mode ? modeH(mode) : 0;
        if (mode) modeRelease(mode);
        CGRect b = bounds(ids[i]);
        MN1Log(@"画面選び：画面 %u%@ %zu×%zu 画素、%@", ids[i], ids[i] == mainDisplay ? @"（メイン）" : @"", w, h, NSStringFromCGRect(b));
        // メインディスプレイでない、ELF-MN1 と同じ画素数の画面を選ぶ
        if (ids[i] != mainDisplay && w == config.displayWidth && h == config.displayHeight) {
            CGFloat scale = b.size.width > 0 ? round((CGFloat)w / b.size.width) : 0;
            gCandidates[gCandidateCount].displayID = ids[i];
            gCandidates[gCandidateCount++].scale = scale;
            if (gTargetDisplayID) continue;   // 2 つ目からは候補として覚えておき、あとで名前で選び直す
            gTargetDisplayID = ids[i];
            targetBounds = b;
            if (scale > 0) gTargetScale = scale;
        }
    }
    if (!gTargetDisplayID) {
        MN1Log(@"画面選び：%u×%u 画素の画面（メイン以外）が無いので、何もしません", config.displayWidth, config.displayHeight);
        return;
    }
    gPlacementEnabled = YES;
    // 2 画面が標準。MN1_STEREO_WINDOW=off で、1 枚のウィンドウに重ねる前の形（アプリを ELF-MN1 の画面で全画面にする）
    const char *stereo = getenv("MN1_STEREO_WINDOW");
    gTwoScreens = !(stereo && strcmp(stereo, "off") == 0);
    MN1Log(@"画面選び：ELF-MN1 は画面 %u（%@、×%.0f）。%@", gTargetDisplayID, NSStringFromCGRect(targetBounds), gTargetScale,
           gTwoScreens ? @"2 画面：立体の映像は ELF-MN1 の専用のウィンドウへ、アプリのウィンドウはメインディスプレイへ"
                       : @"1 画面：アプリを ELF-MN1 の画面で全画面にする");
}

/// アプリのシーンが ELF-MN1 と同じ画素数になったか（なっていれば、立体の映像を画素 1 対 1 で出せる）。
BOOL MN1EABridgeIsHostReady(void) {
    if (!gConfig) return YES;
    if (gTwoScreens) return MN1TargetNSScreen() != nil;  // 2 画面：ELF-MN1 の画面があればよい（アプリのウィンドウの大きさは関係ない）
    UIWindowScene *scene = MN1HostScene();
    if (!scene) return NO;
    CGRect b = MN1SceneBounds(scene);
    CGFloat scale = scene.screen.scale;
    return round(b.size.width * scale) == gConfig.displayWidth && round(b.size.height * scale) == gConfig.displayHeight;
}

// MARK: 2 画面：立体の映像を出す専用のウィンドウ
//
// AppKit の NSWindow を ELF-MN1 の画面いっぱいに 1 枚作り、Unity が Display 1 用に作ったビューの層（CAMetalLayer）をそこへ移す。
// 層の描画先は 3840×2160 画素、ウィンドウは 1920×1080 pt ×2 なので、画素が 1 対 1 になる。
// アプリのウィンドウ（Display 0。設定などの画面）とは別なので、アプリの描画の大きさや、どの画面で起動したかに左右されない。
// マウスは受けない（下にあるものへ通す）。

static id gStereoWindow;              // NSWindow
static CALayer *gStereoHostLayer;     // その contentView の層
static __weak UIView *gStereoView;

static void MN1HideStereoWindow(void) {
    if (gStereoWindow) ((void (*)(id, SEL, id))objc_msgSend)(gStereoWindow, NSSelectorFromString(@"orderOut:"), nil);
    // 移してあった層を外す。つなぎ直すと Unity が新しいビューと層を作るので、外さないと、つなぎ直すたびに 1 枚ずつ残り、
    // 次にウィンドウを出したとき、前の止まった絵が見える
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *old in [gStereoHostLayer.sublayers copy]) [old removeFromSuperlayer];
    [CATransaction commit];
    gStereoView = nil;
}

static BOOL MN1EnsureStereoWindow(void) {
    id screen = MN1TargetNSScreen();
    if (!screen) {
        MN1Log(@"2 画面：ELF-MN1 の画面が見つからないので、立体の映像を出せません");
        return NO;
    }
    CGRect frame = MN1RectMsg(screen, @"frame");
    if (!gStereoWindow) {
        Class cls = NSClassFromString(@"NSWindow");
        if (!cls) return NO;
        id window = ((id (*)(id, SEL, CGRect, NSUInteger, NSUInteger, BOOL))objc_msgSend)(
            [cls alloc], NSSelectorFromString(@"initWithContentRect:styleMask:backing:defer:"), frame, 0 /* 枠なし */, 2 /* buffered */, NO);
        if (!window) return NO;
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, NSSelectorFromString(@"setReleasedWhenClosed:"), NO);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, NSSelectorFromString(@"setOpaque:"), YES);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, NSSelectorFromString(@"setHasShadow:"), NO);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, NSSelectorFromString(@"setIgnoresMouseEvents:"), YES);
        ((void (*)(id, SEL, id))objc_msgSend)(window, NSSelectorFromString(@"setBackgroundColor:"), MN1Msg(NSClassFromString(@"NSColor"), @"blackColor"));
        // メニューバーより上。どの操作スペースにも出て、ウィンドウの切り替えには出ない
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(window, NSSelectorFromString(@"setLevel:"), 25);
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(window, NSSelectorFromString(@"setCollectionBehavior:"),
                                                      (1UL << 0) | (1UL << 4) | (1UL << 6) | (1UL << 8));
        id content = MN1Msg(window, @"contentView");
        ((void (*)(id, SEL, BOOL))objc_msgSend)(content, NSSelectorFromString(@"setWantsLayer:"), YES);
        CALayer *host = MN1Msg(content, @"layer");
        host.backgroundColor = UIColor.blackColor.CGColor;
        host.masksToBounds = YES;
        gStereoWindow = window;
        gStereoHostLayer = host;
        MN1Log(@"2 画面：立体の映像用のウィンドウを作りました（%@、%@）", MN1Msg(screen, @"localizedName"), NSStringFromCGRect(frame));
    }
    ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(gStereoWindow, NSSelectorFromString(@"setFrame:display:"), frame, YES);
    ((void (*)(id, SEL))objc_msgSend)(gStereoWindow, NSSelectorFromString(@"orderFrontRegardless"));
    return YES;
}

/// 調べる用（MN1_DRAWABLE_TRACE=1）：描画先を取る呼び出し（-[CAMetalLayer nextDrawable]）が、どの層で何ミリ秒待っているかを 5 秒ごとに出す。
static void MN1InstallDrawableTrace(void) {
    const char *env = getenv("MN1_DRAWABLE_TRACE");
    if (!(env && strcmp(env, "1") == 0)) return;
    SEL sel = @selector(nextDrawable);
    Method method = class_getInstanceMethod([CAMetalLayer class], sel);
    IMP original = method_getImplementation(method);
    static double sum[2], worst[2];
    static int count[2];
    static CFAbsoluteTime last;
    static NSLock *lock;
    lock = [NSLock new];
    last = CFAbsoluteTimeGetCurrent();
    method_setImplementation(method, imp_implementationWithBlock(^id(__unsafe_unretained CAMetalLayer *layer) {
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        id drawable = ((id (*)(id, SEL))original)(layer, sel);
        double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000;
        int i = (gStereoView && layer == gStereoView.layer) ? 1 : 0;
        [lock lock];
        sum[i] += ms; count[i]++; if (ms > worst[i]) worst[i] = ms;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - last > 5) {
            MN1Log(@"描画先を取る待ち：アプリのウィンドウ 平均 %.1f ms（最大 %.1f、%d 回）／ELF-MN1 平均 %.1f ms（最大 %.1f、%d 回）",
                   count[0] ? sum[0] / count[0] : 0, worst[0], count[0], count[1] ? sum[1] / count[1] : 0, worst[1], count[1]);
            sum[0] = sum[1] = worst[0] = worst[1] = 0; count[0] = count[1] = 0; last = now;
        }
        [lock unlock];
        return drawable;
    }));
}

/// Unity のフレームの刻みを、ELF-MN1 の画面の垂直同期に合わせる（2 画面のとき）。
/// Unity は、アプリのウィンドウがある画面（メインディスプレイ。たとえば 144 Hz）の刻みでフレームを進める。
/// ELF-MN1 は 60 Hz なので、そのままだと描いた絵が順番待ちになり（描画スレッドが毎フレーム 15 ミリ秒ほど待つ）、操作が遅れて見える
/// （2026-11-22、実機）。Unity の CADisplayLink を、ELF-MN1 の画面から作ったもの（-[NSScreen displayLinkWithTarget:selector:]）に入れ替える。
/// 止めるとき：MN1_FRAME_SYNC=off
static void MN1DriveFramesFromTargetScreen(int attempt) {
    static BOOL done;
    if (done || attempt > 10) return;
    const char *env = getenv("MN1_FRAME_SYNC");
    if (env && strcmp(env, "off") == 0) return;
    id screen = MN1TargetNSScreen();
    id delegate = UIApplication.sharedApplication.delegate;
    SEL repaint = NSSelectorFromString(@"repaintDisplayLink");
    SEL make = NSSelectorFromString(@"displayLinkWithTarget:selector:");
    Ivar ivar = delegate ? class_getInstanceVariable([delegate class], "_displayLink") : NULL;
    if (!screen || !ivar || ![screen respondsToSelector:make] || ![delegate respondsToSelector:repaint]) {
        if (attempt == 0) MN1Log(@"2 画面：フレームの刻みは入れ替えません（Unity のアプリでない、または画面から刻みを作れない）");
        done = YES;
        return;
    }
    // Unity が CAMetalDisplayLink（アプリのウィンドウの層に結び付いた刻み）を使っていたら、先に CADisplayLink へ戻してもらう
    SEL usesMetal = NSSelectorFromString(@"unityUsesMetalDisplayLink");
    SEL toPlain = NSSelectorFromString(@"switchToCADisplayLinkImpl");
    if ([delegate respondsToSelector:usesMetal] && ((BOOL (*)(id, SEL))objc_msgSend)(delegate, usesMetal) && [delegate respondsToSelector:toPlain]) {
        ((void (*)(id, SEL))objc_msgSend)(delegate, toPlain);
    }
    CADisplayLink *old = object_getIvar(delegate, ivar);
    if (![old isKindOfClass:[CADisplayLink class]]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ MN1DriveFramesFromTargetScreen(attempt + 1); });
        return;
    }
    CADisplayLink *link = ((id (*)(id, SEL, id, SEL))objc_msgSend)(screen, make, delegate, repaint);
    if (![link isKindOfClass:[CADisplayLink class]]) { done = YES; return; }
    link.preferredFrameRateRange = old.preferredFrameRateRange;
    link.paused = old.paused;
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [old invalidate];
    object_setIvarWithStrongDefault(delegate, ivar, link);
    done = YES;
    MN1Log(@"2 画面：Unity のフレームの刻みを、ELF-MN1 の画面の垂直同期に合わせました（%.0f〜%.0f fps）", link.preferredFrameRateRange.minimum,
           link.preferredFrameRateRange.maximum);
    // アプリのウィンドウ（Display 0）の描画も、その画面（メインディスプレイ。たとえば 144 Hz）の垂直同期を待たずに出す。
    // 待つままだと、フレームの間隔がメインディスプレイの刻み（144 Hz なら 13.9 ms か 20.8 ms）に引っぱられて、60 fps が 48〜68 fps の間で揺れる
    const char *sync = getenv("MN1_DISPLAY_SYNC");
    SEL viewSel = NSSelectorFromString(@"unityView");
    if (!(sync && strcmp(sync, "on") == 0) && [delegate respondsToSelector:viewSel]) {
        UIView *mainView = ((id (*)(id, SEL))objc_msgSend)(delegate, viewSel);
        CALayer *mainLayer = mainView.layer;
        SEL setSync = NSSelectorFromString(@"setDisplaySyncEnabled:");
        if ([mainLayer isKindOfClass:[CAMetalLayer class]] && [mainLayer respondsToSelector:setSync]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(mainLayer, setSync, NO);
            MN1Log(@"2 画面：アプリのウィンドウの描画も、垂直同期を待たずに出します（フレームの間隔を ELF-MN1 の 60 Hz にそろえる）");
        }
    }
    for (NSNumber *delay in MN1DebugEnabled() ? @[ @6 ] : @[]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            CADisplayLink *current = object_getIvar(delegate, ivar);
            MN1Log(@"2 画面：刻みのようす（%@ 秒後）：同じもの=%d 画面の 1 コマ=%.2f ms 次までの間隔=%.2f ms 範囲=%.0f〜%.0f（望み %.0f）止まっている=%d", delay,
                   current == link, current.duration * 1000, (current.targetTimestamp - current.timestamp) * 1000,
                   current.preferredFrameRateRange.minimum, current.preferredFrameRateRange.maximum, current.preferredFrameRateRange.preferred,
                   current.paused);
        });
    }
}

/// Unity が Display 1 用に作ったビューの層を、専用のウィンドウへ移す（もう移してあれば何もしない）。
static void MN1HostStereoView(UIView *view) {
    if (!gTwoScreens || !gFakeScreenConnected || !gRedirectEnabled) return;
    if (!MN1EnsureStereoWindow()) return;
    gStereoView = view;
    CALayer *layer = view.layer;
    CGRect bounds = gStereoHostLayer.bounds;
    BOOL moved = layer.superlayer != gStereoHostLayer;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (moved) {
        for (CALayer *old in [gStereoHostLayer.sublayers copy]) [old removeFromSuperlayer];  // 前の接続の層が残っていたら外す
        [gStereoHostLayer addSublayer:layer];
    }
    layer.anchorPoint = CGPointMake(0.5, 0.5);
    layer.bounds = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
    layer.position = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    layer.contentsScale = gTargetScale;
    layer.hidden = NO;
    [CATransaction commit];
    // 描いた絵を先にためる枚数（CAMetalLayer.maximumDrawableCount）は、既定の 3 のままにする。
    // 2 にすると、次の描画先が空くのを 1 回おきに待つことになり、60 fps が 33 fps に落ちた（2026-11-22、実機）。
    // 試すとき用：MN1_DRAWABLES=2
    // 描いた絵を、垂直同期を待たずにすぐ出す（CAMetalLayer.displaySyncEnabled = NO。Mac の QuartzCore にある設定）。
    // 待つ設定のままだと、描画先が 3 枚とも埋まった状態が続き、次の描画先を取るのに毎フレーム 12〜15 ms 待つ（その分だけ表示が遅れる）。
    // フレームの刻みは ELF-MN1 の垂直同期に合わせてあるので、出すのは 1 回の表示につき 1 枚のまま。MN1_DISPLAY_SYNC=on で元に戻せる
    const char *sync = getenv("MN1_DISPLAY_SYNC");
    BOOL waitForSync = sync && strcmp(sync, "on") == 0;
    if (!waitForSync && [layer respondsToSelector:NSSelectorFromString(@"setDisplaySyncEnabled:")]) {
        BOOL now = ((BOOL (*)(id, SEL))objc_msgSend)(layer, NSSelectorFromString(@"displaySyncEnabled"));
        if (now) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, NSSelectorFromString(@"setDisplaySyncEnabled:"), NO);
            MN1Log(@"2 画面：立体の映像は、垂直同期を待たずにすぐ出します（表示の遅れを減らす）");
        }
    }
    const char *drawables = getenv("MN1_DRAWABLES");
    if (drawables && strcmp(drawables, "2") == 0 && [layer isKindOfClass:[CAMetalLayer class]]) ((CAMetalLayer *)layer).maximumDrawableCount = 2;
    if (moved) {
        static dispatch_once_t traceOnce;
        dispatch_once(&traceOnce, ^{ MN1InstallDrawableTrace(); });
        MN1DriveFramesFromTargetScreen(0);
        CGSize drawable = [layer isKindOfClass:[CAMetalLayer class]] ? ((CAMetalLayer *)layer).drawableSize : CGSizeZero;
        MN1Log(@"2 画面：立体の映像を、ELF-MN1 のウィンドウへ出しました（%.0f×%.0f pt ×%.0f、描画先 %.0f×%.0f 画素）", bounds.size.width,
               bounds.size.height, gTargetScale, drawable.width, drawable.height);
    }
}

/// 2 画面のとき：アプリのウィンドウ（設定などの画面）を、メインディスプレイの上の、ふつうのウィンドウにする。
static void MN1PlacePanelNSWindow(int attempt) {
    if (attempt > 12) return;
    void (^again)(void) = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ MN1PlacePanelNSWindow(attempt + 1); });
    };
    id app = MN1Msg(NSClassFromString(@"NSApplication"), @"sharedApplication");
    id mainScreen = [(NSArray *)MN1Msg(NSClassFromString(@"NSScreen"), @"screens") firstObject];
    id best = nil;
    CGFloat bestArea = 0;
    for (id w in (NSArray *)MN1Msg(app, @"windows")) {
        BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(w, NSSelectorFromString(@"isVisible"));
        CGRect f = MN1RectMsg(w, @"frame");
        if (visible && w != gStereoWindow && [NSStringFromClass([w class]) hasPrefix:@"UINS"] && f.size.width * f.size.height > bestArea) {
            best = w;
            bestArea = f.size.width * f.size.height;
        }
    }
    if (!best || !mainScreen) { again(); return; }
    NSUInteger style = ((NSUInteger (*)(id, SEL))objc_msgSend)(best, NSSelectorFromString(@"styleMask"));
    BOOL fullScreen = (style & (1UL << 14)) != 0;
    BOOL onMain = MN1Msg(best, @"screen") == mainScreen;
    if (fullScreen) {
        // 「起動時に全画面」の設定で全画面になっていたら、解く
        ((void (*)(id, SEL, id))objc_msgSend)(best, NSSelectorFromString(@"toggleFullScreen:"), nil);
        again();
        return;
    }
    if (!onMain) {
        CGRect visible = MN1RectMsg(mainScreen, @"visibleFrame");
        CGRect f = MN1RectMsg(best, @"frame");
        CGFloat w = MIN(f.size.width, visible.size.width * 0.8), h = MIN(f.size.height, visible.size.height * 0.8);
        CGRect to = CGRectMake(CGRectGetMidX(visible) - w / 2, CGRectGetMidY(visible) - h / 2, w, h);
        ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(best, NSSelectorFromString(@"setFrame:display:"), to, YES);
        again();
        return;
    }
    MN1Log(@"2 画面：アプリのウィンドウはメインディスプレイにあります（%@、%@）", MN1Msg(mainScreen, @"localizedName"),
           NSStringFromCGRect(MN1RectMsg(best, @"frame")));
}

/// 3. 起動後：ウィンドウが ELF-MN1 の画面で全画面になるまで、1 秒ごとに 1 手ずつ進める（メインスレッド）。
static void MN1PlaceHostNSWindow(int attempt) {
    if (!gPlacementEnabled || attempt > 20) return;
    if (gTwoScreens) { MN1PlacePanelNSWindow(attempt); return; }
    void (^again)(void) = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ MN1PlaceHostNSWindow(attempt + 1); });
    };
    id target = MN1TargetNSScreen();
    id app = MN1Msg(NSClassFromString(@"NSApplication"), @"sharedApplication");
    id best = nil;
    CGFloat bestArea = 0;
    for (id w in (NSArray *)MN1Msg(app, @"windows")) {
        BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(w, NSSelectorFromString(@"isVisible"));
        CGRect f = MN1RectMsg(w, @"frame");
        if (visible && [NSStringFromClass([w class]) hasPrefix:@"UINS"] && f.size.width * f.size.height > bestArea) {
            best = w;
            bestArea = f.size.width * f.size.height;
        }
    }
    if (!target || !best) {
        if (attempt % 5 == 0) MN1Log(@"画面選び：%@ がまだありません（%d 回目）", target ? @"アプリのウィンドウ" : @"ELF-MN1 の画面", attempt);
        again();
        return;
    }
    BOOL onTarget = MN1Msg(best, @"screen") == target;
    NSUInteger style = ((NSUInteger (*)(id, SEL))objc_msgSend)(best, NSSelectorFromString(@"styleMask"));
    BOOL fullScreen = (style & (1UL << 14)) != 0;  // NSWindowStyleMaskFullScreen
    UIWindowScene *scene = MN1HostScene();
    CGRect sb = scene ? MN1SceneBounds(scene) : CGRectZero;
    MN1Log(@"画面選び（%d 回目）：ウィンドウ %@ %@、画面=%@、全画面=%d、シーン=%.0f×%.0f pt ×%.2f", attempt, NSStringFromClass([best class]),
           NSStringFromCGRect(MN1RectMsg(best, @"frame")), MN1Msg(MN1Msg(best, @"screen"), @"localizedName"), fullScreen, sb.size.width,
           sb.size.height, scene.screen.scale);
    if (onTarget && fullScreen) {
        if (MN1EABridgeIsHostReady()) {
            MN1Log(@"画面選び：ELF-MN1 の画面で全画面になりました（%u×%u 画素）", gConfig.displayWidth, gConfig.displayHeight);
            return;
        }
        if (attempt == 6)
            MN1Log(@"画面選び：注意：ELF-MN1 の画面で全画面にしましたが、描画の大きさが %.0f×%.0f pt ×%.2f のままです。"
                   @"起動した瞬間に ELF-MN1 が「いま使っている画面」でなかったためです。tools/run_unity_on_mac.sh（mn1front）から起動し直してください",
                   sb.size.width, sb.size.height, scene.screen.scale);
        again();  // 全画面への切り替えの途中かもしれないので、もう少し待つ
        return;
    }
    if (fullScreen || onTarget) {
        // ほかの画面で全画面 → いったん解く。ELF-MN1 の画面でウィンドウ → 全画面にする
        ((void (*)(id, SEL, id))objc_msgSend)(best, NSSelectorFromString(@"toggleFullScreen:"), nil);
    } else {
        ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(best, NSSelectorFromString(@"setFrame:display:"), MN1RectMsg(target, @"frame"), YES);
    }
    again();
}

/// アプリから見えているゲームコントローラーとキーボードを、記録に残す（入力が重なっていないかの手がかり）。
static void MN1LogInputDevices(NSString *when) {
    Class controllerClass = NSClassFromString(@"GCController");
    NSMutableArray *names = [NSMutableArray array];
    for (id c in (NSArray *)MN1Msg(controllerClass, @"controllers")) {
        NSString *vendor = MN1Msg(c, @"vendorName") ?: @"(名前なし)";
        NSString *category = [c respondsToSelector:NSSelectorFromString(@"productCategory")] ? MN1Msg(c, @"productCategory") : @"?";
        [names addObject:[NSString stringWithFormat:@"%@（%@）", vendor, category]];
    }
    id keyboard = MN1Msg(NSClassFromString(@"GCKeyboard"), @"coalescedKeyboard");
    MN1Log(@"入力機器（%@）：コントローラー %lu 個 [%@]、キーボード %@", when, (unsigned long)names.count, [names componentsJoinedByString:@"、"],
           keyboard ? @"あり" : @"なし");
}

static void MN1StartMacPlacement(void) {
    // つないである入力機器の名前は、調べるとき（MN1_DEBUG=1）だけ記録に残す
    for (NSNumber *delay in MN1DebugEnabled() ? @[ @4, @15 ] : @[]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MN1LogInputDevices([NSString stringWithFormat:@"起動 %@ 秒後", delay]);
        });
    }
    if (!gPlacementEnabled) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ MN1PlaceHostNSWindow(1); });
}

#else
static void MN1SetFakeScreenConnected(BOOL connected, BOOL notify) {}
BOOL MN1EABridgeIsHostReady(void) { return YES; }
#endif

// MARK: - 仮想の管理役

@interface MN1FakeAccessoryManager : EAAccessoryManager
- (instancetype)initMN1;
- (void)mn1ApplyDeviceID:(nullable NSString *)deviceID notify:(BOOL)notify;
@end

@implementation MN1FakeAccessoryManager {
    NSLock *_lock;
    NSArray<EAAccessory *> *_accessories;
    MN1FakeAccessory *_current;
    NSString *_currentDeviceID;
    NSInteger _registrations;
    NSUInteger _nextConnectionID;
}

- (instancetype)initMN1 {
    self = MN1InitAsNSObject(self);
    if (self) {
        _lock = [NSLock new];
        _accessories = @[];
        _nextConnectionID = kMN1FirstConnectionID;
    }
    return self;
}

- (NSArray<EAAccessory *> *)connectedAccessories {
    [_lock lock];
    NSArray *list = _accessories;
    [_lock unlock];
    return list;
}

- (void)registerForLocalNotifications {
    [_lock lock];
    _registrations++;
    [_lock unlock];
}

- (void)unregisterForLocalNotifications {
    [_lock lock];
    if (_registrations > 0) _registrations--;
    [_lock unlock];
}

#if TARGET_OS_IOS
- (void)showBluetoothAccessoryPickerWithNameFilter:(NSPredicate *)predicate completion:(EABluetoothAccessoryPickerCompletion)completion {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion([NSError errorWithDomain:EABluetoothAccessoryPickerErrorDomain code:EABluetoothAccessoryPickerResultFailed userInfo:nil]);
    });
}
#endif

- (void)post:(NSNotificationName)name accessory:(EAAccessory *)accessory {
    [_lock lock];
    BOOL registered = _registrations > 0;
    [_lock unlock];
    if (registered) {
        [[NSNotificationCenter defaultCenter] postNotificationName:name object:self userInfo:@{EAAccessoryKey : accessory}];
    }
}

/// 本体の有無を一覧に映す。notify が YES のとき（起動後の変化）はメインスレッドで呼ぶ。
- (void)mn1ApplyDeviceID:(nullable NSString *)deviceID notify:(BOOL)notify {
    [_lock lock];
    BOOL same = (deviceID == _currentDeviceID || [deviceID isEqualToString:_currentDeviceID]);
    [_lock unlock];
    if (same) return;

    MN1FakeAccessory *old = _current;
    if (old) {
        [_lock lock];
        _current = nil;
        _accessories = @[];
        [_lock unlock];
        @autoreleasepool {  // 弱い参照から取り出した分を、ここで手放す
            [gSessionsLock lock];
            NSArray *sessions = gSessions.allObjects;
            [gSessionsLock unlock];
            for (MN1FakeSession *s in sessions)
                if ([s.accessory isEqual:old]) [s mn1EndStreams];
        }
        [old mn1MarkDisconnected];
        if (notify) [self post:EAAccessoryDidDisconnectNotification accessory:old];
        MN1SetFakeScreenConnected(NO, notify);
        MN1Log(@"本体が外れました");
    }

    [_lock lock];
    _currentDeviceID = [deviceID copy];
    [_lock unlock];
    if (!deviceID) return;

    BOOL visible = NO;
    for (NSString *p in gConfig.protocolStrings) visible = visible || MN1InfoPlistAllows(p);
    if (!visible) {
        MN1Log(@"Info.plist の %@ に本体のプロトコル（%@）が無いので、本体を見せません", kMN1ProtocolsKey,
               [gConfig.protocolStrings componentsJoinedByString:@", "]);
        return;
    }
    MN1FakeAccessory *accessory = [[MN1FakeAccessory alloc] initMN1WithConfig:gConfig connectionID:_nextConnectionID++];
    [_lock lock];
    _current = accessory;
    _accessories = @[ accessory ];
    [_lock unlock];
    MN1SetFakeScreenConnected(YES, notify);
    if (notify) [self post:EAAccessoryDidConnectNotification accessory:accessory];
    MN1Log(@"本体がつながりました（%@）", deviceID);
}

@end

// MARK: - 差し替え

static BOOL gInstalled;
static MN1Watcher *gWatcher;

static MN1FakeAccessoryManager *MN1SharedManager(void) {
    static MN1FakeAccessoryManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MN1FakeAccessoryManager *m = [[MN1FakeAccessoryManager alloc] initMN1];
        // 起動時からつながっていれば、通知なしで最初から一覧に入っている（本物と同じ）
        [gWatcher waitForFirstState:kMN1InitialWait];
        [m mn1ApplyDeviceID:gWatcher.deviceID notify:NO];
        manager = m;
    });
    return manager;
}

@implementation EASession (MN1EABridge)

// method_exchangeImplementations で -initWithAccessory:forProtocol: と入れ替える。
// 名前が init で始まるので、ARC は init と同じ扱い（self を消費して +1 を返す）をする。
- (nullable instancetype)initMN1WithAccessory:(EAAccessory *)accessory forProtocol:(NSString *)protocolString {
    if (![accessory isKindOfClass:[MN1FakeAccessory class]]) {
        return [self initMN1WithAccessory:accessory forProtocol:protocolString];  // 入れ替え済み：本物の処理
    }
    // 捨てる仮の EASession。本物の dealloc を通さないよう印を付ける（ファイル番号 0 を閉じる問題）
    objc_setAssociatedObject(self, &kMN1DiscardedSessionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return (id)[MN1FakeSession newMN1SessionWithAccessory:(MN1FakeAccessory *)accessory protocol:protocolString];
}

@end

/// cls の dealloc を、仮想のもの（と印付きの仮のもの）だけ NSObject の dealloc に回す形にする。本物は元の dealloc のまま。
static void MN1GuardDealloc(Class cls, BOOL (^isFake)(__unsafe_unretained id)) {
    SEL sel = sel_registerName("dealloc");
    Method method = class_getInstanceMethod(cls, sel);
    IMP original = method_getImplementation(method);
    IMP guard = imp_implementationWithBlock(^(__unsafe_unretained id self) {
        if (isFake(self)) {
            struct objc_super sup = {self, [NSObject class]};
            ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, sel);
        } else {
            ((void (*)(id, SEL))original)(self, sel);
        }
    });
    // そのクラス自身が dealloc を持っていれば置き換え、無ければ足す（NSObject の dealloc は上書きしない）
    BOOL own = NO;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) own = own || method_getName(methods[i]) == sel;
    free(methods);
    if (own) method_setImplementation(method, guard);
    else class_addMethod(cls, sel, guard, method_getTypeEncoding(method));
}

static void MN1Install(NSString *_Nullable configPath, BOOL deferUIKit) {
    if (gInstalled) return;
    gInstalled = YES;

    NSBundle *bundle = [NSBundle mainBundle];
    NSURL *configURL = configPath ? [NSURL fileURLWithPath:configPath]
                                  : MN1EABridgeFindConfig(@[ bundle.resourceURL ?: bundle.bundleURL ]);
    gConfig = [MN1Config configWithURL:configURL];
    if (gConfig.placeholder) {
        MN1Log(@"注意：名乗りが仮の値です。iPhone で読んだ値を MN1Accessory.local.json として置いてください");
    }
    gSessions = [NSHashTable weakObjectsHashTable];
    gSessionsLock = [NSLock new];

    Method shared = class_getClassMethod([EAAccessoryManager class], @selector(sharedAccessoryManager));
    method_setImplementation(shared, imp_implementationWithBlock(^id(__unsafe_unretained id cls) { return MN1SharedManager(); }));

    method_exchangeImplementations(class_getInstanceMethod([EASession class], @selector(initWithAccessory:forProtocol:)),
                                   class_getInstanceMethod([EASession class], @selector(initMN1WithAccessory:forProtocol:)));

    MN1GuardDealloc([EASession class], ^BOOL(__unsafe_unretained id obj) {
        return [obj isKindOfClass:[MN1FakeSession class]] || objc_getAssociatedObject(obj, &kMN1DiscardedSessionKey) != nil;
    });
    MN1GuardDealloc([EAAccessory class], ^BOOL(__unsafe_unretained id obj) { return [obj isKindOfClass:[MN1FakeAccessory class]]; });
    MN1GuardDealloc([EAAccessoryManager class], ^BOOL(__unsafe_unretained id obj) {
        return [obj isKindOfClass:[MN1FakeAccessoryManager class]];
    });

#if TARGET_OS_IOS
    if (deferUIKit) {
        // +load の中で UIScreen・UIWindow に触ると、+[UIScreen initialize] が UIKit の裏の初期化
        // （-[UINSWorkspace usableDisplaySizeHint]）と待ち合って止まることがある（2026-11-22、Unity のアプリで起動直後に固まった）。
        // UIKit が動き出してから（メインキューの最初の回で）入れる。本体の接続もメインキューで扱うので、この後になる。
        MN1PrepareMacPlacement(gConfig);
        dispatch_async(dispatch_get_main_queue(), ^{
            MN1InstallFakeScreen(gConfig);
            MN1StartMacPlacement();
        });
    } else {
        MN1InstallFakeScreen(gConfig);
    }
#endif
    gWatcher = [[MN1Watcher alloc] initWithConfig:gConfig onChange:^(NSString *deviceID) {
        dispatch_async(dispatch_get_main_queue(), ^{ [MN1SharedManager() mn1ApplyDeviceID:deviceID notify:YES]; });
    }];
    [gWatcher start];
    MN1Log(@"EA を差し替えました（中継アプリ %@:%u）", gConfig.bridgeHost, gConfig.bridgePort);
}

BOOL MN1EABridgeIsInstalled(void) { return gInstalled; }

/// Unity のログを、[Unity] を付けてシステムログ（log show／Console.app）に出す。Unity 側は MN1AutoConnect.cs が呼ぶ。
/// Unity 自身もログをシステムログへ出すが、日本語が文字化けして読めない。確かめやすいよう、読める形でもう 1 行出す。
/// ログを出したスレッドから呼ばれるので（自動解放プールの無いスレッドもある）、ここでプールを作る。
void MN1EABridgeUnityLog(const char *_Nullable message) {
    if (!message) return;
    @autoreleasepool {
        NSString *text = [NSString stringWithUTF8String:message] ?: @"(UTF-8 でない文字列)";
        MN1LogLine([@"[Unity] " stringByAppendingString:text]);
    }
}

void MN1EABridgeInstallForTesting(NSString *configPath) { MN1Install(configPath, NO); }

@interface MN1EABridgeLoader : NSObject
@end

@implementation MN1EABridgeLoader

+ (void)load {
    if (@available(iOS 14.0, macOS 11.0, *)) {
        if (!NSProcessInfo.processInfo.isiOSAppOnMac) return;  // iPhone・iPad・シミュレーター・普通の Mac アプリでは何もしない
    } else {
        return;
    }
    const char *env = getenv("MN1_EA_BRIDGE");
    if (env && strcmp(env, "off") == 0) {
        MN1Log(@"MN1_EA_BRIDGE=off なので差し替えません");
        return;
    }
    MN1Install(nil, YES);
}

@end
