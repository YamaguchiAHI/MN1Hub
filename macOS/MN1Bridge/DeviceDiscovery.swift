import Foundation
import IOKit
import IOKit.serial

// ELF-MN1（USB 054C:1023）のポートを探す。CDC-ACM のポートが 2 つあり、
// インターフェース番号の小さい方がコマンド用、もう一方が通知用。

struct DevicePorts: Equatable {
    let id: String
    let command: String
    let notify: String
}

protocol PortSource: AnyObject {
    /// 今つながっている本体のポート。無ければ nil。
    func currentDevice() -> DevicePorts?
}

/// I/O Registry から探す（本番）。
final class IOKitPortSource: PortSource {
    static let vendorSony = 0x054C
    static let productELFMN1 = 0x1023

    func currentDevice() -> DevicePorts? {
        struct Port { let path: String; let interface: Int; let location: Int }
        var ports: [Port] = []
        guard let match = IOServiceMatching(kIOSerialBSDServiceValue) as NSMutableDictionary? else { return nil }
        match[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard Self.number(service, "idVendor") == Self.vendorSony,
                  Self.number(service, "idProduct") == Self.productELFMN1,
                  let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String else { continue }
            ports.append(Port(path: path, interface: Self.number(service, "bInterfaceNumber") ?? -1,
                              location: Self.number(service, "locationID") ?? -1))
        }
        // 最初に見つかった本体（場所の番号が小さい方）で、ポートがちょうど 2 つそろっているもの。
        // コマンド用と通知用はインターフェース番号で決めるので、番号を読めないポートは数えない。
        // 2 つそろわない・番号が同じときは、取り違えて書き込まないよう「本体なし」とする
        for location in Set(ports.map(\.location)).sorted() {
            let pair = ports.filter { $0.location == location && $0.interface >= 0 }.sorted { $0.interface < $1.interface }
            if pair.count == 2, pair[0].interface != pair[1].interface {
                return DevicePorts(id: String(format: "usb-%08x", location), command: pair[0].path, notify: pair[1].path)
            }
        }
        return nil
    }

    private static func number(_ service: io_object_t, _ key: String) -> Int? {
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let value = IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault, options)
        return (value as? NSNumber)?.intValue
    }
}

/// テスト用：仮想のポートの場所を書いたファイル（id= / command= / notify=）。毎回読み直すので、
/// ファイルを書き換えれば抜き差しを真似できる。3 つそろっていなければ「本体なし」。
final class PortsFilePortSource: PortSource {
    let url: URL
    init(path: String) { url = URL(fileURLWithPath: path) }

    func currentDevice() -> DevicePorts? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[1].isEmpty { fields[parts[0]] = parts[1] }
        }
        guard let id = fields["id"], let command = fields["command"], let notify = fields["notify"] else { return nil }
        return DevicePorts(id: id, command: command, notify: notify)
    }
}
