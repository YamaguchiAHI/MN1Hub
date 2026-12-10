// MN1EABridge：Mac 上の iOS アプリで、External Accessory（EA）の公開 API を差し替える部品。
//
// Mac 上の iOS アプリでは EA が使えない（connectedAccessories が空のまま）。この部品は
// EAAccessoryManager / EAAccessory / EASession の公開 API をドキュメントどおりに作り直し、
// 本体とのやりとりを、Mac の中継アプリ（mn1bridge、127.0.0.1:47231）への TCP にする。
//
// - +load で NSProcessInfo.isiOSAppOnMac を確かめ、YES のときだけ差し替える（iPhone・iPad・シミュレーターでは何もしない）。
// - 環境変数 MN1_EA_BRIDGE=off なら差し替えない。
// - Sony のランタイムには手を入れない。差し替えるのは Apple の公開 API の窓口だけ。
// - 通信の中身は見ない・残さない。中継の相手は同じ Mac（127.0.0.0/8）だけ。
// - 本体がつながっている間は、仮想の外部ディスプレイ（UIScreen）も見せる。アプリがそこへウィンドウを置こうとすると
//   （-[UIWindow setScreen:]）、そのウィンドウをアプリ自身のシーンの手前へ移す。MN1_SCREEN_REDIRECT=off で移さない。
// - ARC でコンパイルする（Unity では Compile flags に -fobjc-arc）。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 差し替え済みか。
BOOL MN1EABridgeIsInstalled(void);
/// Unity の Debug.Log を系統のログにも出す（Unity/MN1Bridge/Runtime/MN1AutoConnect.cs から呼ぶ）
void MN1EABridgeUnityLog(const char *_Nullable message);
/// アプリの画面が ELF-MN1 と同じ画素数になったか（Mac では、ELF-MN1 の画面で全画面になったとき）。
BOOL MN1EABridgeIsHostReady(void);

/// テスト用の入口：isiOSAppOnMac を見ずに差し替える。configPath が nil なら、ふだんの場所から探す。
void MN1EABridgeInstallForTesting(NSString *_Nullable configPath);

/// 中継の相手として使える番地か。同じ Mac（127.0.0.0/8）だけを受け付け、ELF-MN1 との通信を Mac の外へ送らない。
BOOL MN1EABridgeIsLoopbackHost(NSString *host);

/// 名乗りの設定ファイルを探す。各フォルダについて、すぐ下と Data/Raw（Unity の StreamingAssets）を、
/// MN1Accessory.local.json → MN1Accessory.json の順に見る。
NSURL *_Nullable MN1EABridgeFindConfig(NSArray<NSURL *> *directories);

#if TARGET_OS_IOS
@class UIScreen;
/// 仮想の外部ディスプレイ（本体がつながっている間だけ。それ以外は nil）。
UIScreen *_Nullable MN1EABridgeFakeScreen(void);
#endif

NS_ASSUME_NONNULL_END
