import Foundation

// 中継の上り（UpstreamGate）のテスト：中身を見ずに、そのまま渡す。
func runFilterTests() {
    test("届いたバイト列を、中身を変えずにそのまま渡す") {
        var gate = UpstreamGate()
        let bytes: [UInt8] = [0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0, 0x00, 0x42]
        let out = gate.feed(bytes)
        check(out.count == 1 && out[0].bytes == bytes, "1 つの塊のまま")
        check(gate.counts == FilterCounts(passedPackets: 1, passedBytes: bytes.count), "数は回数とバイト数だけ（\(gate.counts)）")
    }

    test("1 バイトずつ届いても、順番どおりに全部渡す") {
        var gate = UpstreamGate()
        let bytes: [UInt8] = (0..<200).map { UInt8($0 & 0xFF) }
        var passed: [UInt8] = []
        for byte in bytes { passed += gate.feed([byte]).flatMap(\.bytes) }
        check(passed == bytes, "順番どおり")
        check(gate.counts.blockedPackets == 0 && gate.counts.discardedBytes == 0, "止めない・捨てない")
    }

    test("空の入力では何も渡さない。終わりに持ち越しは無い") {
        var gate = UpstreamGate()
        check(gate.feed([UInt8]()).isEmpty, "空なら何も無い")
        gate.finish()
        check(gate.counts == FilterCounts(), "数は 0 のまま")
    }
}
