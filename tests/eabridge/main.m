// 差し替え部品のテスト：Mac の普通のコマンドとして作り、本物の中継アプリ（mn1bridge）を pty の仮想ポートにつないで動かす。
// 実機は使わない。usage: eabridge-tests <mn1bridge のパス> <作業フォルダ>

#import <ExternalAccessory/ExternalAccessory.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <poll.h>
#include <signal.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>
#import "../../iOS/EABridge/MN1EABridge.h"
#import "Samples.h"

static int gPassed, gFailed;
#define CHECK(cond, ...)                                                                    \
    do {                                                                                    \
        if (cond) gPassed++;                                                                \
        else {                                                                              \
            gFailed++;                                                                      \
            printf("  ✗ %s (line %d)\n", [[NSString stringWithFormat:__VA_ARGS__] UTF8String], __LINE__); \
        }                                                                                   \
    } while (0)
#define SECTION(name) printf("== %s\n", name)

static BOOL Spin(NSTimeInterval timeout, BOOL (^condition)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        if (condition()) return YES;
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return condition();
}

static NSData *ReadFD(int fd, NSTimeInterval timeout, NSUInteger want) {
    NSMutableData *out = [NSMutableData data];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    uint8_t buffer[4096];
    while (out.length < want && [deadline timeIntervalSinceNow] > 0) {
        struct pollfd p = {fd, POLLIN, 0};
        if (poll(&p, 1, 20) != 1) continue;
        ssize_t n = read(fd, buffer, MIN(sizeof(buffer), want - out.length));
        if (n <= 0) break;
        [out appendBytes:buffer length:(NSUInteger)n];
    }
    return out;
}

// MARK: - 仮想のポートと中継アプリ

@interface FakePort : NSObject
@property (readonly) int master, slave;
@property (readonly) NSString *path;
- (void)closeAll;
@end

@implementation FakePort
- (instancetype)init {
    if ((self = [super init])) {
        char name[128];
        int m, s;
        if (openpty(&m, &s, name, NULL, NULL) != 0) abort();
        struct termios tio;
        tcgetattr(s, &tio);
        cfmakeraw(&tio);
        tcsetattr(s, TCSANOW, &tio);
        _master = m;
        _slave = s;
        _path = @(name);
    }
    return self;
}
- (void)closeAll {
    close(_master);
    close(_slave);
}
@end

@interface Relay : NSObject
@property (readonly) NSString *binary, *portsFile, *logFile;
@property (readonly) uint16_t port;
@property (nonatomic) NSTask *task;
@end

@implementation Relay
- (instancetype)initWithBinary:(NSString *)binary dir:(NSString *)dir port:(uint16_t)port {
    if ((self = [super init])) {
        _binary = binary;
        _port = port;
        _portsFile = [dir stringByAppendingPathComponent:@"ports"];
        _logFile = [dir stringByAppendingPathComponent:@"mn1bridge.log"];
    }
    return self;
}
- (void)plugCommand:(FakePort *)c notify:(FakePort *)n {
    NSString *text = [NSString stringWithFormat:@"id=pty-test\ncommand=%@\nnotify=%@\n", c.path, n.path];
    [text writeToFile:_portsFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
- (void)unplug {
    [@"" writeToFile:_portsFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
- (void)start {
    [[NSFileManager defaultManager] createFileAtPath:_logFile contents:nil attributes:nil];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:_binary];
    task.arguments = @[ @"--port", [NSString stringWithFormat:@"%u", _port], @"--quiet", @"--ports-file", _portsFile ];
    // 出力はファイルに、標準エラーは捨てる（子プロセスがパイプを握ってテストが止まらないように）
    task.standardOutput = [NSFileHandle fileHandleForWritingAtPath:_logFile];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    [task launchAndReturnError:nil];
    _task = task;
    Spin(3, ^BOOL { return [self.log containsString:@"待っています"]; });
}
- (void)stop {
    [_task terminate];
    [_task waitUntilExit];
    _task = nil;
}
- (NSString *)log {
    return [NSString stringWithContentsOfFile:_logFile encoding:NSUTF8StringEncoding error:nil] ?: @"";
}
- (NSUInteger)count:(NSString *)text {
    return [self.log componentsSeparatedByString:text].count - 1;
}
@end

// MARK: - 記録係

@interface Recorder : NSObject <EAAccessoryDelegate, NSStreamDelegate>
@property NSMutableArray<NSNotification *> *notifications;
@property NSMutableArray<NSNumber *> *notificationsOnMain;
@property NSMutableArray<EAAccessory *> *disconnectedDelegates;
@property NSMutableData *received;
@property NSMutableArray<NSNumber *> *events;
@end

@implementation Recorder
- (instancetype)init {
    if ((self = [super init])) {
        _notifications = [NSMutableArray array];
        _notificationsOnMain = [NSMutableArray array];
        _disconnectedDelegates = [NSMutableArray array];
        _received = [NSMutableData data];
        _events = [NSMutableArray array];
    }
    return self;
}
- (void)note:(NSNotification *)n {
    [_notifications addObject:n];
    [_notificationsOnMain addObject:@([NSThread isMainThread])];
}
- (NSArray<NSNotification *> *)named:(NSNotificationName)name {
    return [_notifications filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name == %@", name]];
}
- (void)accessoryDidDisconnect:(EAAccessory *)accessory {
    [_disconnectedDelegates addObject:accessory];
}
- (void)stream:(NSStream *)stream handleEvent:(NSStreamEvent)event {
    [_events addObject:@(event)];
    if (event == NSStreamEventHasBytesAvailable) {
        uint8_t buffer[4096];
        NSInteger n = [(NSInputStream *)stream read:buffer maxLength:sizeof(buffer)];
        if (n > 0) [_received appendBytes:buffer length:(NSUInteger)n];
    }
}
- (BOOL)saw:(NSStreamEvent)event {
    return [_events containsObject:@(event)];
}
@end

static void OpenStreams(EASession *session, Recorder *r) {
    if (!session) return;
    for (NSStream *s in @[ session.inputStream, session.outputStream ]) {
        s.delegate = r;
        [s scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        [s open];
    }
}

static void CloseStreams(EASession *session) {
    if (!session) return;
    for (NSStream *s in @[ session.inputStream, session.outputStream ]) {
        [s close];
        [s removeFromRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        s.delegate = nil;
    }
}

static BOOL WriteAll(NSOutputStream *out, NSData *data) {
    __block NSUInteger sent = 0;
    Spin(2, ^BOOL {
        if (out.hasSpaceAvailable) {
            NSInteger n = [out write:(const uint8_t *)data.bytes + sent maxLength:data.length - sent];
            if (n > 0) sent += (NSUInteger)n;
        }
        return sent == data.length;
    });
    return sent == data.length;
}

// MARK: - テスト

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        setvbuf(stdout, NULL, _IOLBF, 0);
        if (argc < 3) {
            printf("usage: eabridge-tests <mn1bridge> <作業フォルダ>\n");
            return 2;
        }
        NSString *relayBinary = @(argv[1]);
        NSString *dir = @(argv[2]);
        NSFileManager *fm = [NSFileManager defaultManager];

        SECTION("入り方");
        CHECK(!MN1EABridgeIsInstalled(), @"普通の Mac のコマンドでは +load で差し替えない（isiOSAppOnMac が NO）");
        {
            NSURL *a = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"cfgA"] isDirectory:YES];
            NSURL *b = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"cfgB"] isDirectory:YES];
            [fm createDirectoryAtURL:[a URLByAppendingPathComponent:@"Data/Raw"] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtURL:b withIntermediateDirectories:YES attributes:nil error:nil];
            CHECK(MN1EABridgeFindConfig(@[ a, b ]) == nil, @"設定ファイルが無ければ nil");
            [@"{}" writeToURL:[a URLByAppendingPathComponent:@"Data/Raw/MN1Accessory.json"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
            CHECK([MN1EABridgeFindConfig(@[ a ]).path hasSuffix:@"cfgA/Data/Raw/MN1Accessory.json"], @"Data/Raw（StreamingAssets）も見る");
            [@"{}" writeToURL:[b URLByAppendingPathComponent:@"MN1Accessory.json"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [@"{}" writeToURL:[a URLByAppendingPathComponent:@"Data/Raw/MN1Accessory.local.json"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
            CHECK([MN1EABridgeFindConfig(@[ a, b ]).lastPathComponent isEqualToString:@"MN1Accessory.local.json"], @".local.json を先に使う");
            CHECK(MN1EABridgeIsLoopbackHost(@"127.0.0.1") && MN1EABridgeIsLoopbackHost(@"127.9.8.7"), @"中継の相手：同じ Mac の番地は使える");
            BOOL outside = NO;
            for (NSString *host in @[ @"192.168.1.10", @"10.0.0.1", @"8.8.8.8", @"0.0.0.0", @"128.0.0.1", @"localhost", @"example.com", @"", @"127.0.0.1.evil" ])
                outside = outside || MN1EABridgeIsLoopbackHost(host);
            CHECK(!outside, @"中継の相手：ほかの機械の番地や名前は使えない");
        }

        uint16_t port = (uint16_t)(47300 + getpid() % 600);
        Relay *relay = [[Relay alloc] initWithBinary:relayBinary dir:dir port:port];
        FakePort *command = [FakePort new], *notify = [FakePort new];
        [relay plugCommand:command notify:notify];
        [relay start];
        CHECK([relay.log containsString:@"本体：あり"], @"中継アプリが仮想ポートの本体を見つける");

        NSString *configPath = [dir stringByAppendingPathComponent:@"MN1Accessory.json"];
        NSDictionary *config = @{
            @"placeholder" : @NO, @"name" : @"ELF-MN1 Test", @"manufacturer" : @"Sony", @"modelNumber" : @"ELF-MN1",
            @"serialNumber" : @"TEST-0001", @"firmwareRevision" : @"1.2.3", @"hardwareRevision" : @"4.5",
            @"protocolStrings" : @[ @"jp.co.sony.srd", @"jp.co.sony.srd.extra" ], @"bridgeHost" : @"127.0.0.1", @"bridgePort" : @(port)
        };
        [[NSJSONSerialization dataWithJSONObject:config options:0 error:nil] writeToFile:configPath atomically:YES];
        MN1EABridgeInstallForTesting(configPath);
        CHECK(MN1EABridgeIsInstalled(), @"テスト用の入口で差し替わる");

        SECTION("管理役と、起動時からつながっている本体");
        EAAccessoryManager *manager = [EAAccessoryManager sharedAccessoryManager];
        CHECK([NSStringFromClass([manager class]) isEqualToString:@"MN1FakeAccessoryManager"], @"仮想の管理役が返る");
        CHECK([manager isKindOfClass:[EAAccessoryManager class]], @"EAAccessoryManager の下位クラス");
        CHECK(manager == [EAAccessoryManager sharedAccessoryManager], @"単一のインスタンス");
        Recorder *rec = [Recorder new];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:rec selector:@selector(note:) name:EAAccessoryDidConnectNotification object:nil];
        [nc addObserver:rec selector:@selector(note:) name:EAAccessoryDidDisconnectNotification object:nil];
        [manager registerForLocalNotifications];

        CHECK(manager.connectedAccessories.count == 1, @"最初から 1 台（%lu）", (unsigned long)manager.connectedAccessories.count);
        Spin(0.3, ^BOOL { return NO; });
        CHECK(rec.notifications.count == 0, @"最初からつながっている本体には通知を出さない");
        EAAccessory *accessory = manager.connectedAccessories.firstObject;
        CHECK(accessory.isConnected, @"connected");
        CHECK(accessory.connectionID == 0x4D4E0001, @"connectionID 0x%lx", (unsigned long)accessory.connectionID);
        CHECK([accessory.name isEqualToString:@"ELF-MN1 Test"] && [accessory.manufacturer isEqualToString:@"Sony"] &&
                  [accessory.modelNumber isEqualToString:@"ELF-MN1"] && [accessory.serialNumber isEqualToString:@"TEST-0001"] &&
                  [accessory.firmwareRevision isEqualToString:@"1.2.3"] && [accessory.hardwareRevision isEqualToString:@"4.5"],
              @"名乗りが設定ファイルどおり");
        CHECK([accessory.protocolStrings isEqualToArray:(@[ @"jp.co.sony.srd", @"jp.co.sony.srd.extra" ])], @"protocolStrings");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CHECK([accessory.dockType isEqualToString:@""], @"dockType は空文字");
#pragma clang diagnostic pop
        CHECK([accessory isEqual:manager.connectedAccessories.firstObject] && accessory.hash == accessory.connectionID, @"isEqual / hash");
        accessory.delegate = rec;
        CHECK(accessory.delegate == rec, @"delegate");
        {
            Recorder *temporary = [Recorder new];
            accessory.delegate = temporary;
            temporary = nil;
            CHECK(accessory.delegate == nil, @"delegate は弱い参照");
            accessory.delegate = rec;
        }

        SECTION("セッションとストリーム");
        CHECK([[EASession alloc] initWithAccessory:accessory forProtocol:@"com.example.other"] == nil, @"対応していないプロトコルは nil");
        CHECK([[EASession alloc] initWithAccessory:accessory forProtocol:@"jp.co.sony.srd.extra"] == nil, @"Info.plist に無いプロトコルは nil");

        // 捨てる仮の EASession の解放でファイル番号 0 が閉じられないこと。0 番を空けて、ソケットが 0 番になるようにする
        close(0);
        EASession *session = [[EASession alloc] initWithAccessory:accessory forProtocol:@"jp.co.sony.srd"];
        CHECK(session != nil, @"セッションが開く");
        CHECK([session isKindOfClass:[EASession class]], @"EASession の下位クラス");
        CHECK([session.accessory isEqual:accessory] && [session.protocolString isEqualToString:@"jp.co.sony.srd"], @"accessory / protocolString");
        NSData *handle = CFBridgingRelease(CFReadStreamCopyProperty((__bridge CFReadStreamRef)session.inputStream, kCFStreamPropertySocketNativeHandle));
        Recorder *streams = [Recorder new];
        OpenStreams(session, streams);
        // ブロックにはセッションではなくストリームを渡す（ブロックがセッションをつかむと main の終わりまで解放されない）
        NSInputStream *in1 = session.inputStream;
        NSOutputStream *out1 = session.outputStream;
        CHECK(Spin(2, ^BOOL { return in1.streamStatus == NSStreamStatusOpen && out1.streamStatus == NSStreamStatusOpen; }),
              @"ストリームが開く");
        handle = CFBridgingRelease(CFReadStreamCopyProperty((__bridge CFReadStreamRef)session.inputStream, kCFStreamPropertySocketNativeHandle));
        int socketNumber = -1;
        if (handle.length == sizeof(int)) [handle getBytes:&socketNumber length:sizeof(int)];
        printf("  （ソケットの番号：%d）\n", socketNumber);
        CHECK(socketNumber == 0, @"ソケットが 0 番になった（この確かめの前提）");
        CHECK([[EASession alloc] initWithAccessory:accessory forProtocol:@"jp.co.sony.srd"] == nil, @"同じプロトコルの 2 つ目は nil");

        NSData *allowed = SampleAllowed();
        NSData *blocked = SampleBlocked();
        CHECK(WriteAll(session.outputStream, allowed), @"書ける（0 番のソケットが生きている）");
        CHECK([ReadFD(command.master, 2, allowed.length) isEqualToData:allowed], @"書いたバイト列が仮想ポートまで届く");
        CHECK(WriteAll(session.outputStream, blocked), @"2 つ目も書ける");
        if (kRelayInspects) {
            CHECK(ReadFD(command.master, 0.3, 64).length == 0, @"上りの関門で止められたものは届かない");
        } else {
            CHECK([ReadFD(command.master, 2, blocked.length) isEqualToData:blocked], @"2 つ目もそのまま届く");
        }
        uint8_t note[40];
        for (int i = 0; i < 40; i++) note[i] = (uint8_t)(0xC0 + i);
        write(notify.master, note, sizeof(note));
        CHECK(Spin(2, ^BOOL { return streams.received.length >= sizeof(note); }), @"通知用ポートのバイトが届く");
        CHECK([streams.received isEqualToData:[NSData dataWithBytes:note length:sizeof(note)]], @"中身がそのまま");

        SECTION("抜く");
        [notify closeAll];
        [relay unplug];
        CHECK(Spin(3, ^BOOL { return [rec named:EAAccessoryDidDisconnectNotification].count == 1; }), @"切断の通知");
        NSNotification *gone = [rec named:EAAccessoryDidDisconnectNotification].firstObject;
        CHECK(gone.object == manager, @"通知の object は管理役");
        CHECK([gone.userInfo[EAAccessoryKey] isEqual:accessory], @"userInfo[EAAccessoryKey] はそのアクセサリ");
        CHECK([rec.notificationsOnMain.lastObject boolValue], @"通知はメインスレッド");
        CHECK(!accessory.isConnected, @"connected が NO に");
        CHECK(rec.disconnectedDelegates.count == 1 && rec.disconnectedDelegates.firstObject == accessory, @"delegate の accessoryDidDisconnect:");
        CHECK(manager.connectedAccessories.count == 0, @"一覧から消える");
        CHECK(Spin(2, ^BOOL { return [streams saw:NSStreamEventEndEncountered]; }), @"ストリームが終わり（EndEncountered）になる");
        CHECK([[EASession alloc] initWithAccessory:accessory forProtocol:@"jp.co.sony.srd"] == nil, @"外れたアクセサリは nil");
        CloseStreams(session);
        session = nil;

        SECTION("差し直す");
        notify = [FakePort new];
        [relay plugCommand:command notify:notify];
        CHECK(Spin(3, ^BOOL { return [rec named:EAAccessoryDidConnectNotification].count == 1; }), @"接続の通知");
        EAAccessory *second = manager.connectedAccessories.firstObject;
        CHECK(second && second.connectionID != accessory.connectionID && second.connectionID != 0, @"差し直すと新しい connectionID（0x%lx）",
              (unsigned long)second.connectionID);
        CHECK([[rec named:EAAccessoryDidConnectNotification].firstObject.userInfo[EAAccessoryKey] isEqual:second], @"通知のアクセサリ");

        NSUInteger endedBefore = [relay count:@"中継を終えました：アプリが切断"];
        session = [[EASession alloc] initWithAccessory:second forProtocol:@"jp.co.sony.srd"];
        CHECK(session != nil, @"新しいアクセサリでセッションが開く");
        Recorder *streams2 = [Recorder new];
        OpenStreams(session, streams2);
        NSOutputStream *out2 = session.outputStream;
        Spin(2, ^BOOL { return out2.streamStatus == NSStreamStatusOpen; });
        NSData *again = SampleAgain();
        CHECK(WriteAll(session.outputStream, again) && [ReadFD(command.master, 2, again.length) isEqualToData:again], @"差し直したあとも届く");
        CloseStreams(session);
        CHECK(Spin(3, ^BOOL { return [relay count:@"中継を終えました：アプリが切断"] == endedBefore + 1; }), @"2 本とも閉じると TCP も閉じる");
        session = nil;
        session = [[EASession alloc] initWithAccessory:second forProtocol:@"jp.co.sony.srd"];
        CHECK(session != nil, @"閉じたあと、開き直せる（busy ならやり直す）");
        OpenStreams(session, [Recorder new]);
        CloseStreams(session);
        session = nil;

        SECTION("通知の登録の解除");
        [manager unregisterForLocalNotifications];
        NSUInteger before = rec.notifications.count;
        [relay unplug];
        CHECK(Spin(3, ^BOOL { return manager.connectedAccessories.count == 0; }), @"登録していなくても一覧は変わる");
        [relay plugCommand:command notify:notify];
        CHECK(Spin(3, ^BOOL { return manager.connectedAccessories.count == 1; }), @"差し直すと一覧に戻る");
        Spin(0.3, ^BOOL { return NO; });
        CHECK(rec.notifications.count == before, @"登録していない間は通知を出さない");
        [manager registerForLocalNotifications];

        SECTION("中継アプリが止まる・戻る");
        EAAccessory *third = manager.connectedAccessories.firstObject;
        [relay stop];
        CHECK(Spin(3, ^BOOL { return manager.connectedAccessories.count == 0; }), @"中継アプリが止まると本体なし");
        CHECK([rec named:EAAccessoryDidDisconnectNotification].count == 2, @"切断の通知");
        CHECK([[EASession alloc] initWithAccessory:third forProtocol:@"jp.co.sony.srd"] == nil, @"中継アプリが無いとセッションは nil");
        [relay start];
        CHECK(Spin(4, ^BOOL { return manager.connectedAccessories.count == 1; }), @"中継アプリが戻ると、つなぎ直して本体あり");
        CHECK([rec named:EAAccessoryDidConnectNotification].count == 2, @"接続の通知");

        [relay stop];
        [command closeAll];
        [notify closeAll];
        printf("\n合格 %d 件、不合格 %d 件\n", gPassed, gFailed);
        return gFailed == 0 ? 0 : 1;
    }
}
