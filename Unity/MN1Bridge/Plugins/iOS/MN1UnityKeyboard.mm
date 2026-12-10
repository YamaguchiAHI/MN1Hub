// Mac 上で動かしたとき、キーボードの「押した／離した」を、そのまま Unity に渡す。
//
// Unity の iOS 用のキーボード処理（Classes/UI/UnityView+Keyboard.mm）は、キーボードショートカット（UIKeyCommand）で作られている。
// ショートカットには「離した」の通知が無いので、Unity は「押された」キーを 0.5 秒たつまで押しっぱなしとして扱う
// （kKeyTimeoutInSeconds = 0.5）。短く 1 回押しても 0.5 秒ぶん動くので、ゲームでは細かい操作ができない
// （2026-11-22、Runner で 1 回押すと 2 レーン動いた）。
//
// UIKit は、ショートカットより先に、キーの押下（UIPress）を最初の応答者（UnityView）へ届ける。そこで UnityView に
// pressesBegan / pressesEnded / pressesCancelled を足し、押下をここで受けて、Unity のキーの状態（UnitySetKeyboardKeyState）を
// 本当の「押した／離した」で更新する。ここで受けたキーは、ショートカットの処理には回らない。
//
// Mac の上で動いているとき（差し替え部品が入っているとき）だけ働く。iPhone・iPad では何もしない。止めるとき：MN1_KEYBOARD=off
// Unity のファイルにも Sony のファイルにも手は入れない（実行時にメソッドを足す）。

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <os/log.h>

extern "C" {
void UnitySetKeyboardKeyState(int key, int state);  // Unity（UnityInterface.h）
int UnityStringToKey(const char* name);             // Unity（UnityInterface.h）
BOOL MN1EABridgeIsInstalled(void);                  // 差し替え部品（MN1EABridge.h）
}

static NSMutableDictionary<NSNumber*, NSNumber*>* gDown;  // 押されているキー：HID の番号 → Unity のキーの番号
static int gLogged;
static BOOL gDebug;  // 調べるとき（MN1_DEBUG=1）だけ、最初のいくつかのキーを記録に残す

static void MN1KeyLog(NSString* line)
{
    os_log(OS_LOG_DEFAULT, "%{public}s", [@"[MN1Keyboard] " stringByAppendingString: line].UTF8String);
}

/// HID のキーの番号（UIKeyboardHIDUsage）を、Unity のキーの番号にする。Unity は、文字のキーを ASCII、そのほかを名前で扱う。分からないキーは 0。
static int MN1UnityKey(long usage)
{
    if (usage >= 0x04 && usage <= 0x1D) return 'a' + (int)(usage - 0x04);  // A〜Z
    if (usage >= 0x1E && usage <= 0x26) return '1' + (int)(usage - 0x1E);  // 1〜9
    if (usage >= 0x3A && usage <= 0x45) return UnityStringToKey([NSString stringWithFormat: @"f%ld", usage - 0x3A + 1].UTF8String);  // F1〜F12
    if (usage >= 0x59 && usage <= 0x61) return UnityStringToKey([NSString stringWithFormat: @"[%ld]", usage - 0x59 + 1].UTF8String);  // テンキー 1〜9
    switch (usage)
    {
        case 0x27: return '0';
        case 0x28: return '\r';
        case 0x29: return UnityStringToKey("escape");
        case 0x2A: return '\b';
        case 0x2B: return '\t';
        case 0x2C: return ' ';
        case 0x2D: return '-';
        case 0x2E: return '=';
        case 0x2F: return '[';
        case 0x30: return ']';
        case 0x31: return '\\';
        case 0x33: return ';';
        case 0x34: return '\'';
        case 0x35: return '`';
        case 0x36: return ',';
        case 0x37: return '.';
        case 0x38: return '/';
        case 0x39: return UnityStringToKey("caps lock");
        case 0x4A: return UnityStringToKey("home");
        case 0x4B: return UnityStringToKey("page up");
        case 0x4C: return UnityStringToKey("delete");
        case 0x4D: return UnityStringToKey("end");
        case 0x4E: return UnityStringToKey("page down");
        case 0x4F: return UnityStringToKey("right");
        case 0x50: return UnityStringToKey("left");
        case 0x51: return UnityStringToKey("down");
        case 0x52: return UnityStringToKey("up");
        case 0x54: return UnityStringToKey("[/]");
        case 0x55: return UnityStringToKey("[*]");
        case 0x56: return UnityStringToKey("[-]");
        case 0x57: return UnityStringToKey("[+]");
        case 0x58: return UnityStringToKey("enter");
        case 0x62: return UnityStringToKey("[0]");
        case 0x63: return UnityStringToKey("[.]");
        case 0xE0: return UnityStringToKey("left ctrl");
        case 0xE1: return UnityStringToKey("left shift");
        case 0xE2: return UnityStringToKey("left alt");
        case 0xE3: return UnityStringToKey("left cmd");
        case 0xE4: return UnityStringToKey("right ctrl");
        case 0xE5: return UnityStringToKey("right shift");
        case 0xE6: return UnityStringToKey("right alt");
        case 0xE7: return UnityStringToKey("right cmd");
        default: return 0;
    }
}

/// 押下を受ける。全部がここで扱えるキーなら YES（上へは回さない）。
static BOOL MN1HandlePresses(NSSet<UIPress*>* presses, BOOL down)
{
    BOOL all = presses.count > 0;
    for (UIPress* press in presses)
    {
        UIKey* key = press.key;
        long usage = key ? (long)key.keyCode : 0;
        // Command を押しながらのキー（⌘Q など）は、Mac のメニューに任せる
        BOOL command = key && (key.modifierFlags & UIKeyModifierCommand) != 0 && usage != 0xE3 && usage != 0xE7;
        int code = (key && !command) ? MN1UnityKey(usage) : 0;
        if (code <= 0)
        {
            // 押したときに扱ったキーの「離した」は、番号が分からなくても必ず戻す
            NSNumber* was = down ? nil : gDown[@(usage)];
            if (was)
            {
                UnitySetKeyboardKeyState(was.intValue, 0);
                [gDown removeObjectForKey: @(usage)];
                continue;
            }
            all = NO;
            continue;
        }
        if (down)
        {
            if (!gDown[@(usage)]) UnitySetKeyboardKeyState(code, 1);
            gDown[@(usage)] = @(code);
        }
        else
        {
            UnitySetKeyboardKeyState(code, 0);
            [gDown removeObjectForKey: @(usage)];
        }
        // どのキーを押したかは、ふだんは記録に残さない（入力した文字が、システムログから読めてしまうため）
        if (gDebug && gLogged < 6)
        {
            gLogged++;
            MN1KeyLog([NSString stringWithFormat: @"キー %@（HID 0x%lX → Unity %d）", down ? @"押した" : @"離した", usage, code]);
        }
    }
    return all;
}

static void MN1ReleaseAllKeys(void)
{
    for (NSNumber* usage in gDown.allKeys) UnitySetKeyboardKeyState(gDown[usage].intValue, 0);
    [gDown removeAllObjects];
}

static void MN1AddPressMethod(Class cls, SEL sel, BOOL down, BOOL cancel)
{
    Method inherited = class_getInstanceMethod(cls, sel);
    IMP original = inherited ? method_getImplementation(inherited) : NULL;
    IMP replacement = imp_implementationWithBlock(^(__unsafe_unretained id view, NSSet<UIPress*>* presses, UIPressesEvent* event) {
        // 入力欄に文字を打っている間（押下の受け手が文字入力のビュー）は、ゲームのキー操作として扱わず、元の処理に任せる
        UIResponder* target = presses.anyObject.responder;
        if (target && target != view && [target conformsToProtocol: @protocol(UITextInput)])
        {
            MN1ReleaseAllKeys();
            if (original) ((void (*)(id, SEL, NSSet*, UIPressesEvent*))original)(view, sel, presses, event);
            return;
        }
        BOOL handled = cancel ? NO : MN1HandlePresses(presses, down);
        if (cancel) MN1ReleaseAllKeys();
        if (!handled && original) ((void (*)(id, SEL, NSSet*, UIPressesEvent*))original)(view, sel, presses, event);
    });
    // UnityView 自身には無い（UIResponder のものを継いでいる）ので、足す。あれば置き換える
    if (!class_addMethod(cls, sel, replacement, inherited ? method_getTypeEncoding(inherited) : "v@:@@"))
        method_setImplementation(class_getInstanceMethod(cls, sel), replacement);
}

@interface MN1UnityKeyboardLoader : NSObject
@end

@implementation MN1UnityKeyboardLoader

+ (void)load
{
    if (@available(iOS 14.0, *))
    {
        if (!NSProcessInfo.processInfo.isiOSAppOnMac) return;
    }
    else
    {
        return;
    }
    const char* env = getenv("MN1_KEYBOARD");
    if (env && strcmp(env, "off") == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!MN1EABridgeIsInstalled()) return;
        Class cls = NSClassFromString(@"UnityView");
        if (!cls) return;
        gDown = [NSMutableDictionary dictionary];
        const char* debug = getenv("MN1_DEBUG");
        gDebug = debug && strcmp(debug, "1") == 0;
        MN1AddPressMethod(cls, @selector(pressesBegan:withEvent:), YES, NO);
        MN1AddPressMethod(cls, @selector(pressesEnded:withEvent:), NO, NO);
        MN1AddPressMethod(cls, @selector(pressesCancelled:withEvent:), NO, YES);
        // ほかのアプリへ切り替えたら、押しっぱなしを残さない
        [[NSNotificationCenter defaultCenter] addObserverForName: UIApplicationWillResignActiveNotification
                                                          object: nil
                                                           queue: [NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification* note) { MN1ReleaseAllKeys(); }];
        MN1KeyLog(@"キーボードの「押した／離した」を、そのまま Unity に渡します（Unity の 0.5 秒の押しっぱなし扱いを通さない）");
    });
}

@end
