// orbit360.swift — slow full 360° pan that gradually tilts up, then eases back to center.
// Uses the gimbal's own angle reports (cmd 04/05) to know when it has gone all the way around.
import Foundation
import CoreBluetooth

// ---- Settings (edit these) ----
let PAN_SPEED = 220        // cruise pan speed (stick units, 0..400). ~220 ≈ slow and smooth
let PAN_MIN = 70           // speed at the very start / end of the ease
let EASE_DEG = 45.0        // degrees spent easing in and easing out
let TILT_UP_DEG = 20.0     // how far up to tilt by the end of the 360
let TILT_GAIN = 12.0       // stick units per degree of tilt error
let TILT_MAX = 160         // max tilt stick
let TOTAL_DEG = 360.0
let MAX_SECONDS = 120.0    // safety stop
let NAME_PREFIX = "DJI RS4"
let SERVICE = CBUUID(string: "FFF0"), NOTIFY_CHAR = CBUUID(string: "FFF4"), WRITE_CHAR = CBUUID(string: "FFF5")

// ---- DUML ----
func crc8(_ b: [UInt8]) -> UInt8 { var c: UInt8 = 0x77; for x in b { c ^= x; for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8c : c >> 1 } }; return c }
func crc16(_ b: [UInt8]) -> UInt16 { var c: UInt16 = 0x3692; for x in b { c ^= UInt16(x); for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8408 : c >> 1 } }; return c }
var seq: UInt16 = 0x2000
func frame(src: UInt8, dst: UInt8, set: UInt8, id: UInt8, payload: [UInt8]) -> Data {
    let len = 13 + payload.count
    var f: [UInt8] = [0x55, UInt8(len & 0xff), UInt8(0x04 | ((len >> 8) & 3))]; f.append(crc8(f)); seq &+= 1
    f += [src, dst, UInt8(seq & 0xff), UInt8(seq >> 8), 0x40, set, id] + payload
    let c = crc16(f); f += [UInt8(c & 0xff), UInt8(c >> 8)]; return Data(f)
}
func le16(_ v: Int) -> [UInt8] { let u = UInt16(truncatingIfNeeded: v); return [UInt8(u & 0xff), UInt8(u >> 8)] }
func joystick(tilt: Int, pan: Int) -> Data { frame(src: 0, dst: 4, set: 4, id: 1, payload: le16(1024 + tilt) + le16(1024) + le16(1024 + pan) + [0, 0, 2]) }
func recenter() -> Data { frame(src: 2, dst: 4, set: 4, id: 0x4c, payload: [0xfe, 0x01]) }

final class Orbit: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var cm: CBCentralManager!; var p: CBPeripheral?; var w: CBCharacteristic?
    var buf = [UInt8]()
    var yaw: Double?, pitch: Double?          // latest reported angles (deg)
    var yawRate = 0.0, lastYawT = Date()
    var startYaw: Double?, unwrapped = 0.0, prevYaw: Double?
    var phase = "wait", t0 = Date(), lastLog = Date.distantPast
    var startPitch = 0.0
    override init() { super.init(); cm = CBCentralManager(delegate: self, queue: .main) }
    func log(_ s: String) { print(String(format: "[%5.1f] ", Date().timeIntervalSince(start)) + s); fflush(stdout) }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else { return }
        if let per = c.retrieveConnectedPeripherals(withServices: [SERVICE]).first { log("Using existing connection"); p = per; per.delegate = self; c.connect(per); return }
        log("Scanning…"); c.scanForPeripherals(withServices: nil)
    }
    func centralManager(_ c: CBCentralManager, didDiscover per: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        guard ((ad[CBAdvertisementDataLocalNameKey] as? String) ?? per.name ?? "").hasPrefix(NAME_PREFIX) else { return }
        c.stopScan(); p = per; per.delegate = self; c.connect(per)
    }
    func centralManager(_ c: CBCentralManager, didConnect per: CBPeripheral) { log("Connected"); per.discoverServices([SERVICE]) }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral per: CBPeripheral, error: Error?) { log("Disconnected"); exit(0) }
    func peripheral(_ per: CBPeripheral, didDiscoverServices error: Error?) { for s in per.services ?? [] { per.discoverCharacteristics(nil, for: s) } }
    func peripheral(_ per: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == NOTIFY_CHAR { per.setNotifyValue(true, for: ch) }
            if ch.uuid == WRITE_CHAR { w = ch }
        }
        log("Waiting for angle reports…")
        Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { _ in self.tick() }
    }
    // Parse the notification byte stream for 04/05 angle frames
    func peripheral(_ per: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        buf += [UInt8](ch.value ?? Data())
        while let i = buf.firstIndex(of: 0x55) {
            if i > 0 { buf.removeFirst(i) }
            guard buf.count >= 4 else { return }
            let L = Int(buf[1]) | (Int(buf[2] & 3) << 8)
            guard L >= 13, crc8(Array(buf[0..<3])) == buf[3] else { buf.removeFirst(); continue }
            guard buf.count >= L else { return }
            let f = Array(buf[0..<L]); buf.removeFirst(L)
            if f[4] == 0x04 && f[9] == 0x04 && f[10] == 0x05 && L - 13 >= 22 {
                let pl = Array(f[11..<(L - 2)])
                func i16(_ o: Int) -> Double { Double(Int16(bitPattern: UInt16(pl[o]) | UInt16(pl[o + 1]) << 8)) / 10 }
                let y = i16(4), pt = i16(20), now = Date()
                if let py = prevYaw {
                    var d = y - py; if d > 180 { d -= 360 }; if d < -180 { d += 360 }
                    unwrapped += d
                    let dt = now.timeIntervalSince(lastYawT); if dt > 0.2 { yawRate = d / dt }
                }
                prevYaw = y; lastYawT = now; yaw = y; pitch = pt
            }
        }
    }
    func send(_ d: Data) { if let w = w { p?.writeValue(d, for: w, type: .withoutResponse) } }
    func tick() {
        let el = Date().timeIntervalSince(t0)
        if phase != "wait" && el > MAX_SECONDS { log("Safety timeout — stopping"); finish(); return }
        switch phase {
        case "wait":
            if yaw != nil { startPitch = pitch ?? 0; unwrapped = 0; phase = "orbit"; t0 = Date(); log(String(format: "Start: pan %.1f°, tilt %.1f°. Orbiting…", yaw!, startPitch)) }
            else if Date().timeIntervalSince(start) > 15 { log("No angle reports from gimbal — aborting"); exit(1) }
        case "orbit":
            // estimate progress between the ~1 Hz reports
            let est = abs(unwrapped + yawRate * Date().timeIntervalSince(lastYawT))
            let prog = min(1, est / TOTAL_DEG)
            if est >= TOTAL_DEG - 2 { send(joystick(tilt: 0, pan: 0)); phase = "return"; t0 = Date(); log(String(format: "360 done (≈%.0f°). Easing tilt back…", est)); return }
            // ease in / ease out on pan speed
            let edge = min(est, TOTAL_DEG - est)
            let k = min(1, edge / EASE_DEG)
            let s = Double(PAN_MIN) + (Double(PAN_SPEED - PAN_MIN)) * (0.5 - 0.5 * cos(.pi * k))
            // tilt target: slowly up (negative pitch = up on this gimbal) following an S-curve
            let target = startPitch - TILT_UP_DEG * (0.5 - 0.5 * cos(.pi * prog))
            let tiltStick = max(-TILT_MAX, min(TILT_MAX, Int(((pitch ?? target) - target) * TILT_GAIN)))
            send(joystick(tilt: tiltStick, pan: Int(s)))
            if Date().timeIntervalSince(lastLog) > 2 { lastLog = Date(); log(String(format: "  %3.0f°  speed %3.0f  tilt %.1f° (target %.1f°)", est, s, pitch ?? 0, target)) }
        case "return":
            let err = (pitch ?? startPitch) - startPitch
            if abs(err) < 1.5 || el > 8 { send(joystick(tilt: 0, pan: 0)); send(recenter()); log("Back to center."); phase = "done"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.finish() }; return }
            send(joystick(tilt: max(-TILT_MAX, min(TILT_MAX, Int(err * TILT_GAIN))), pan: 0))
        default: break
        }
    }
    func finish() { send(joystick(tilt: 0, pan: 0)); log(String(format: "Done. Total pan ≈ %.0f°", abs(unwrapped))); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.cm.cancelPeripheralConnection(self.p!); exit(0) } }
}
let start = Date()
let o = Orbit()
RunLoop.main.run()
