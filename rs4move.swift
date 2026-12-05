// rs4move.swift — send timed pan/tilt moves to a DJI RS4 Mini over Bluetooth.
// Usage: swift rs4move.swift "pan:+200:2, wait:1, pan:-200:2, wait:1, tilt:+150:1.5, recenter"
//   pan:<speed>:<seconds>   speed is -660..+660 (+ = the "pan right" direction from the app capture)
//   tilt:<speed>:<seconds>
//   wait:<seconds>
//   recenter
import Foundation
import CoreBluetooth

// ---- Settings ----
let NAME_PREFIX = "DJI RS4"          // advertised name starts with this
let SERVICE = CBUUID(string: "FFF0")
let NOTIFY_CHAR = CBUUID(string: "FFF4")
let WRITE_CHAR = CBUUID(string: "FFF5")
let SEND_HZ = 15.0                   // the Ronin app sends joystick frames ~15x/sec
let MAX_SPEED = 660                  // 1024 +/- 660 is full stick in the capture
let SAFE_LIMIT = 400                 // refuse speeds above this unless edited

// ---- DUML framing (checksums verified against 2,885 captured frames) ----
func crc8(_ b: [UInt8]) -> UInt8 {
    var c: UInt8 = 0x77
    for x in b { c ^= x; for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8c : c >> 1 } }
    return c
}
func crc16(_ b: [UInt8]) -> UInt16 {
    var c: UInt16 = 0x3692
    for x in b { c ^= UInt16(x); for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8408 : c >> 1 } }
    return c
}
var seq: UInt16 = 0x1000
func frame(src: UInt8, dst: UInt8, set: UInt8, id: UInt8, payload: [UInt8]) -> Data {
    let len = 13 + payload.count
    var f: [UInt8] = [0x55, UInt8(len & 0xff), UInt8(0x04 | ((len >> 8) & 0x03))]
    f.append(crc8(f))
    seq &+= 1
    f += [src, dst, UInt8(seq & 0xff), UInt8(seq >> 8), 0x40, set, id]
    f += payload
    let c = crc16(f)
    f += [UInt8(c & 0xff), UInt8(c >> 8)]
    return Data(f)
}
func le16(_ v: Int) -> [UInt8] { let u = UInt16(truncatingIfNeeded: v); return [UInt8(u & 0xff), UInt8(u >> 8)] }
func joystick(tilt: Int, pan: Int) -> Data {
    frame(src: 0x00, dst: 0x04, set: 0x04, id: 0x01,
          payload: le16(1024 + tilt) + le16(1024) + le16(1024 + pan) + [0x00, 0x00, 0x02])
}
let recenterFrame = { frame(src: 0x02, dst: 0x04, set: 0x04, id: 0x4c, payload: [0xfe, 0x01]) }

// ---- Move script ----
enum Step { case move(tilt: Int, pan: Int, secs: Double), wait(Double), recenter }
func parse(_ s: String) -> [Step] {
    s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { tok in
        let p = tok.split(separator: ":").map(String.init)
        func speed(_ x: String) -> Int {
            let v = Int(x)!; precondition(abs(v) <= SAFE_LIMIT, "speed \(v) over SAFE_LIMIT \(SAFE_LIMIT)"); return v
        }
        switch p[0] {
        case "pan": return .move(tilt: 0, pan: speed(p[1]), secs: Double(p[2])!)
        case "tilt": return .move(tilt: speed(p[1]), pan: 0, secs: Double(p[2])!)
        case "wait": return .wait(Double(p[1])!)
        case "recenter": return .recenter
        default: fatalError("unknown step \(tok)")
        }
    }
}
let steps = parse(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "pan:+150:1.5, wait:1, pan:-150:1.5, wait:1, recenter")

// ---- Bluetooth ----
final class Gimbal: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var cm: CBCentralManager!
    var p: CBPeripheral?
    var w: CBCharacteristic?
    var notifyBytes = 0
    override init() { super.init(); cm = CBCentralManager(delegate: self, queue: .main) }
    func log(_ s: String) { print("[\(String(format: "%.2f", Date().timeIntervalSince(start)))] \(s)"); fflush(stdout) }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log("Bluetooth state \(c.state.rawValue) (5 = on)")
        guard c.state == .poweredOn else { return }
        // If macOS already holds a connection to the gimbal, it stops advertising — grab that connection instead.
        if let per = c.retrieveConnectedPeripherals(withServices: [SERVICE]).first(where: { ($0.name ?? "").hasPrefix(NAME_PREFIX) || $0.name == nil }) {
            log("Gimbal already connected to this Mac (\(per.name ?? "?")) — using it")
            p = per; per.delegate = self; c.connect(per); return
        }
        log("Scanning for \(NAME_PREFIX)…"); c.scanForPeripherals(withServices: nil)
    }
    func centralManager(_ c: CBCentralManager, didDiscover per: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? per.name ?? ""
        guard name.hasPrefix(NAME_PREFIX) else { return }
        log("Found \(name) (signal \(rssi)) — connecting")
        c.stopScan(); p = per; per.delegate = self; c.connect(per)
    }
    func centralManager(_ c: CBCentralManager, didConnect per: CBPeripheral) { log("Connected"); per.discoverServices(nil) }
    func centralManager(_ c: CBCentralManager, didFailToConnect per: CBPeripheral, error: Error?) { log("Connect failed: \(String(describing: error))"); exit(1) }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral per: CBPeripheral, error: Error?) { log("Disconnected"); exit(0) }
    func peripheral(_ per: CBPeripheral, didDiscoverServices error: Error?) {
        for s in per.services ?? [] { log("service \(s.uuid)"); per.discoverCharacteristics(nil, for: s) }
    }
    func peripheral(_ per: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            log("  char \(ch.uuid) props \(ch.properties.rawValue)")
            if ch.uuid == NOTIFY_CHAR { per.setNotifyValue(true, for: ch) }
            if ch.uuid == WRITE_CHAR { w = ch }
        }
        if s.uuid == SERVICE {
            guard w != nil else { log("No FFF5 write characteristic found"); exit(1) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.run(0) }
        }
    }
    func peripheral(_ per: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) { notifyBytes += ch.value?.count ?? 0 }
    func send(_ d: Data) { p?.writeValue(d, for: w!, type: .withoutResponse) }
    func run(_ i: Int) {
        guard i < steps.count else {
            log("Done. Gimbal sent \(notifyBytes) bytes of status while connected.")
            send(joystick(tilt: 0, pan: 0))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.cm.cancelPeripheralConnection(self.p!) }
            return
        }
        switch steps[i] {
        case .wait(let s):
            log("wait \(s)s")
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { self.run(i + 1) }
        case .recenter:
            log("recenter"); send(recenterFrame())
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.run(i + 1) }
        case .move(let tilt, let pan, let secs):
            log("move tilt \(tilt) pan \(pan) for \(secs)s")
            let n = max(1, Int(secs * SEND_HZ)); var k = 0
            Timer.scheduledTimer(withTimeInterval: 1 / SEND_HZ, repeats: true) { t in
                if k < n { self.send(joystick(tilt: tilt, pan: pan)); k += 1 }
                else { t.invalidate(); self.send(joystick(tilt: 0, pan: 0)); self.run(i + 1) }
            }
        }
    }
}
let start = Date()
let g = Gimbal()
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { print("Timed out after 60 s"); exit(2) }
RunLoop.main.run()
