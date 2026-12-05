// probe.swift — send ONE command to the RS4 Mini and report what happened.
// Usage: ./probe duml <set> <id> <payloadhex> [dst=04] [src=00]
//        ./probe rsdk <set> <id> <payloadhex>          (DJI R SDK 0xAA frame, raw on FFF5)
// Prints the gimbal's pan/tilt before and after, plus every non-angle frame the gimbal sends back.
import Foundation
import CoreBluetooth

let SERVICE = CBUUID(string: "FFF0"), NOTIFY_CHAR = CBUUID(string: "FFF4"), WRITE_CHAR = CBUUID(string: "FFF5")
let args = CommandLine.arguments
guard args.count >= 5 else { print("usage: probe duml|rsdk <set> <id> <payloadhex> [dst] [src]"); exit(1) }
let mode = args[1]
let cset = UInt8(args[2], radix: 16)!, cid = UInt8(args[3], radix: 16)!
func hex(_ s: String) -> [UInt8] { var o = [UInt8](); var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); o.append(UInt8(s[i..<j], radix: 16)!); i = j }; return o }
let payload = hex(args[4].replacingOccurrences(of: " ", with: ""))
let dst = args.count > 5 ? UInt8(args[5], radix: 16)! : 0x04
let src = args.count > 6 ? UInt8(args[6], radix: 16)! : 0x00

// DUML
func crc8(_ b: [UInt8]) -> UInt8 { var c: UInt8 = 0x77; for x in b { c ^= x; for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8c : c >> 1 } }; return c }
func crc16d(_ b: [UInt8]) -> UInt16 { var c: UInt16 = 0x3692; for x in b { c ^= UInt16(x); for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8408 : c >> 1 } }; return c }
func duml(_ set: UInt8, _ id: UInt8, _ pl: [UInt8]) -> [UInt8] {
    let len = 13 + pl.count
    var f: [UInt8] = [0x55, UInt8(len & 0xff), UInt8(0x04 | ((len >> 8) & 3))]; f.append(crc8(f))
    f += [src, dst, 0x34, 0x12, 0x40, set, id] + pl
    let c = crc16d(f); return f + [UInt8(c & 0xff), UInt8(c >> 8)]
}
// DJI R SDK (verified against the spec's sample frame)
func rcrc16(_ b: [UInt8]) -> UInt16 { var c: UInt16 = 0x3aa3; for x in b { c ^= UInt16(x); for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xa001 : c >> 1 } }; return c }
func rcrc32(_ b: [UInt8]) -> UInt32 { var c: UInt32 = 0x00003aa3; for x in b { c ^= UInt32(x); for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xedb88320 : c >> 1 } }; return c }
func rsdk(_ set: UInt8, _ id: UInt8, _ pl: [UInt8]) -> [UInt8] {
    let len = 12 + 2 + pl.count + 4
    var f: [UInt8] = [0xAA, UInt8(len & 0xff), UInt8((len >> 8) & 3), 0x03, 0x00, 0, 0, 0, 0x22, 0x11]
    let h = rcrc16(f); f += [UInt8(h & 0xff), UInt8(h >> 8), set, id] + pl
    let c = rcrc32(f); return f + [UInt8(c & 0xff), UInt8((c >> 8) & 0xff), UInt8((c >> 16) & 0xff), UInt8(c >> 24)]
}
let out = mode == "rsdk" ? rsdk(cset, cid, payload) : duml(cset, cid, payload)
let hx = { (b: [UInt8]) in b.map { String(format: "%02x", $0) }.joined(separator: " ") }

final class P: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var cm: CBCentralManager!, p: CBPeripheral?, w: CBCharacteristic?, buf = [UInt8]()
    var yaw: Double?, pitch: Double?, before: (Double, Double)?, sent = false, sentAt: Date?
    override init() { super.init(); cm = CBCentralManager(delegate: self, queue: .main) }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else { return }
        if let per = c.retrieveConnectedPeripherals(withServices: [SERVICE]).first { p = per; per.delegate = self; c.connect(per) }
        else { c.scanForPeripherals(withServices: nil) }
    }
    func centralManager(_ c: CBCentralManager, didDiscover per: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        guard ((ad[CBAdvertisementDataLocalNameKey] as? String) ?? per.name ?? "").hasPrefix("DJI RS4") else { return }
        c.stopScan(); p = per; per.delegate = self; c.connect(per)
    }
    func centralManager(_ c: CBCentralManager, didConnect per: CBPeripheral) { per.discoverServices([SERVICE]) }
    func peripheral(_ per: CBPeripheral, didDiscoverServices error: Error?) { for s in per.services ?? [] { per.discoverCharacteristics(nil, for: s) } }
    func peripheral(_ per: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] { if ch.uuid == NOTIFY_CHAR { per.setNotifyValue(true, for: ch) }; if ch.uuid == WRITE_CHAR { w = ch } }
    }
    func peripheral(_ per: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        let raw = [UInt8](ch.value ?? Data())
        if raw.first == 0xAA { print("  ← R-SDK frame: \(hx(raw))") }
        buf += raw
        while let i = buf.firstIndex(of: 0x55) {
            if i > 0 { buf.removeFirst(i) }
            guard buf.count >= 4 else { return }
            let L = Int(buf[1]) | (Int(buf[2] & 3) << 8)
            guard L >= 13, crc8(Array(buf[0..<3])) == buf[3] else { buf.removeFirst(); continue }
            guard buf.count >= L else { return }
            let f = Array(buf[0..<L]); buf.removeFirst(L)
            if f[9] == 0x04 && f[10] == 0x05 && L - 13 >= 22 {
                let pl = Array(f[11..<(L - 2)])
                func i16(_ o: Int) -> Double { Double(Int16(bitPattern: UInt16(pl[o]) | UInt16(pl[o + 1]) << 8)) / 10 }
                yaw = i16(4); pitch = i16(20)
                if sent, let t = sentAt { print(String(format: "    t+%.2fs  pan %.1f°  tilt %.1f°", Date().timeIntervalSince(t), yaw!, -pitch!)) }
                if !sent && w != nil { fire() }
            } else if sent {
                print(String(format: "  ← DUML src %02x dst %02x type %02x set %02x id %02x: ", f[4], f[5], f[8], f[9], f[10]) + hx(Array(f[11..<(L - 2)])))
            }
        }
    }
    func fire() {
        sent = true; before = (yaw!, pitch!)
        print(String(format: "before: pan %.1f°  tilt %.1f°", yaw!, -pitch!))
        print("→ sending \(mode): \(hx(out))")
        p!.writeValue(Data(out), for: w!, type: .withoutResponse); sentAt = Date()
        if args.count > 8, let delay = Double(args[8]) {   // optional follow-up command (e.g. stop) after N seconds
            let follow = duml(cset, cid, hex(args[7].replacingOccurrences(of: " ", with: "")))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                print(String(format: "→ t+%.2fs follow-up: ", Date().timeIntervalSince(self.sentAt!)) + hx(follow))
                self.p!.writeValue(Data(follow), for: self.w!, type: .withoutResponse)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            var d = self.yaw! - self.before!.0; if d > 180 { d -= 360 }; if d < -180 { d += 360 }
            print(String(format: "after:  pan %.1f°  tilt %.1f°   (moved pan %+.1f°, tilt %+.1f°)", self.yaw!, -self.pitch!, d, -(self.pitch! - self.before!.1)))
            exit(0)
        }
    }
}
let probe = P()
DispatchQueue.main.asyncAfter(deadline: .now() + 20) { print("timed out (no angle reports — is the gimbal on and phone Bluetooth off?)"); exit(2) }
RunLoop.main.run()
