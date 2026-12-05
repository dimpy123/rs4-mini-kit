// rs4studio.swift — RS4 Studio: holds the Bluetooth link to the DJI RS4 Mini and serves the
// control page at http://127.0.0.1:8766 (this Mac only).
// With --lan it also accepts your phone on the same Wi-Fi, but only after it enters the pairing code
// printed in Terminal (and shown on the Mac's control page).
// The page works out every move itself and sends a list of joystick frames (15 per second);
// this program just plays them back, reports the gimbal's angles, and stops on request.
import Foundation
import CoreBluetooth
import Network

// ---- Settings ----
let PORT: UInt16 = 8766
let LAN_MODE = CommandLine.arguments.contains("--lan")   // allow phones on the same Wi-Fi (with pairing code)
let MAX_WRONG_CODES = 5     // after this many wrong pairing codes, pairing is locked until restart
let SESSION_FILE = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent(".phone-sessions")   // paired phones (kept across restarts)
let SEND_HZ = 15.0          // joystick frames per second (same rate as the Ronin app)
let MAX_STICK = 660         // gimbal ignores anything past ±660
let NAME_PREFIX = "DJI RS4"
let SERVICE = CBUUID(string: "FFF0"), NOTIFY_CHAR = CBUUID(string: "FFF4"), WRITE_CHAR = CBUUID(string: "FFF5")
let WEB_DIR = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent("studio")

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    print("[\(f.string(from: Date()))] \(s)"); fflush(stdout)
}

// ---- DUML framing (see PROTOCOL.md) ----
func crc8(_ b: [UInt8]) -> UInt8 { var c: UInt8 = 0x77; for x in b { c ^= x; for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8c : c >> 1 } }; return c }
func crc16(_ b: [UInt8]) -> UInt16 { var c: UInt16 = 0x3692; for x in b { c ^= UInt16(x); for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0x8408 : c >> 1 } }; return c }
var seq: UInt16 = 0x3000
func frame(src: UInt8, dst: UInt8, set: UInt8, id: UInt8, payload: [UInt8]) -> Data {
    let len = 13 + payload.count
    var f: [UInt8] = [0x55, UInt8(len & 0xff), UInt8(0x04 | ((len >> 8) & 3))]; f.append(crc8(f)); seq &+= 1
    f += [src, dst, UInt8(seq & 0xff), UInt8(seq >> 8), 0x40, set, id] + payload
    let c = crc16(f); f += [UInt8(c & 0xff), UInt8(c >> 8)]; return Data(f)
}
func le16(_ v: Int) -> [UInt8] { let u = UInt16(truncatingIfNeeded: v); return [UInt8(u & 0xff), UInt8(u >> 8)] }
func clampStick(_ v: Int) -> Int { max(-MAX_STICK, min(MAX_STICK, v)) }
func joystick(tilt: Int, roll: Int, pan: Int) -> Data {
    frame(src: 0, dst: 4, set: 4, id: 1,
          payload: le16(1024 + clampStick(tilt)) + le16(1024 + clampStick(roll)) + le16(1024 + clampStick(pan)) + [0, 0, 2])
}
func recenterFrame() -> Data { frame(src: 2, dst: 4, set: 4, id: 0x4c, payload: [0xfe, 0x01]) }

// Timed move (cmd 04/14, found 2026-11-21) — same layout as DJI's R SDK position control:
//   int16 pan, int16 roll, int16 tilt (0.1°, + = right / up), uint8 ctrl (bit0: 1 = absolute, 0 = relative),
//   uint8 time (0.1 s; the gimbal moves at constant speed and arrives after that time).
// Measured: +80° in 3.0 s → 80.1°; 90° in 0.3 s (~300°/s) → 90.2°. Time must be ≥ 1 (0 switches to a
// different, accumulating ÷20 mode we don't use).
let MAX_MOVE = 3600   // ±360° per command
func moveFrame(pan: Int, roll: Int, tilt: Int, time: Int, absolute: Bool = false) -> Data {
    func c(_ v: Int) -> Int { max(-MAX_MOVE, min(MAX_MOVE, v)) }
    return frame(src: 2, dst: 4, set: 4, id: 0x14,
                 payload: le16(c(pan)) + le16(c(roll)) + le16(c(tilt)) + [absolute ? 1 : 0, UInt8(max(1, min(255, time)))])
}

// ---- Bluetooth ----
final class Gimbal: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var cm: CBCentralManager!
    var p: CBPeripheral?
    var w: CBCharacteristic?
    var buf = [UInt8]()
    var yaw: Double?, pitch: Double?, lastReport: Date?
    var status = "starting"
    var released = false   // user tapped Disconnect: let go of the gimbal and don't reconnect
    var ready: Bool { w != nil && p?.state == .connected }
    override init() { super.init(); cm = CBCentralManager(delegate: self, queue: .main) }

    func connect() {
        guard cm.state == .poweredOn, !released else { return }
        if let per = cm.retrieveConnectedPeripherals(withServices: [SERVICE]).first {
            status = "connecting"; log("Gimbal already linked to this Mac — connecting")
            p = per; per.delegate = self; cm.connect(per); return
        }
        status = "searching"; log("Searching for the gimbal (phone Bluetooth must be off)…")
        cm.scanForPeripherals(withServices: nil)
    }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { connect() } else { status = "Mac Bluetooth is off"; log(status) }
    }
    func centralManager(_ c: CBCentralManager, didDiscover per: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? per.name ?? ""
        guard name.hasPrefix(NAME_PREFIX) else { return }
        log("Found \(name) — connecting"); status = "connecting"
        c.stopScan(); p = per; per.delegate = self; c.connect(per)
    }
    func centralManager(_ c: CBCentralManager, didConnect per: CBPeripheral) { per.discoverServices([SERVICE]) }
    func centralManager(_ c: CBCentralManager, didFailToConnect per: CBPeripheral, error: Error?) { retry("connect failed") }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral per: CBPeripheral, error: Error?) { retry("disconnected") }
    func retry(_ why: String) {
        w = nil; player.halt()
        if released { status = "released"; log("Gimbal released — free for the Ronin app"); return }
        status = "\(why) — retrying"; log(status)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }
    }
    func peripheral(_ per: CBPeripheral, didDiscoverServices error: Error?) {
        for s in per.services ?? [] { per.discoverCharacteristics(nil, for: s) }
    }
    func peripheral(_ per: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == NOTIFY_CHAR { per.setNotifyValue(true, for: ch) }
            if ch.uuid == WRITE_CHAR { w = ch }
        }
        if w != nil { status = "connected"; log("Connected — ready") }
    }
    // Angle reports: cmdset 04 id 05, ~1 per second. Yaw = int16 @4, pitch = int16 @20 (tenths of a degree).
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
                yaw = i16(4); pitch = i16(20); lastReport = Date()
            }
        }
        if buf.count > 4096 { buf.removeAll() }
    }
    func release() {
        released = true; player.halt(); cm.stopScan(); w = nil; status = "released"
        if let per = p { cm.cancelPeripheralConnection(per) }
        log("⏏ Disconnect: letting go of the gimbal (won't reconnect until you tap Connect)")
    }
    func reconnect() { released = false; log("Connect tapped"); connect() }
    func send(_ d: Data) { if let w = w, let p = p, p.state == .connected { p.writeValue(d, for: w, type: .withoutResponse) } }
}

// ---- Frame player ----
enum Frame { case stick(Int, Int, Int), move(Int, Int, Int, Int), recenter }   // stick: tilt, roll, pan · move: pan, roll, tilt (0.1°), time (0.1 s)
final class Player {
    var frames = [Frame](), i = 0, label = ""
    var timer: Timer?
    var running: Bool { timer != nil }
    func play(_ f: [Frame], label: String) {
        halt(); frames = f; i = 0; self.label = label
        log("▶ \(label) (\(String(format: "%.1f", Double(f.count) / SEND_HZ)) s)")
        timer = Timer.scheduledTimer(withTimeInterval: 1 / SEND_HZ, repeats: true) { _ in self.tick() }
    }
    func tick() {
        guard gimbal.ready else { halt(); return }
        guard i < frames.count else { stop(); return }
        switch frames[i] {
        case let .stick(t, r, p): gimbal.send(joystick(tilt: t, roll: r, pan: p))
        case let .move(p, r, t, time): gimbal.send(moveFrame(pan: p, roll: r, tilt: t, time: time))
        case .recenter: gimbal.send(recenterFrame())
        }
        i += 1
    }
    /// Stop and tell the gimbal to hold still.
    func stop() { halt(); gimbal.send(joystick(tilt: 0, roll: 0, pan: 0)) }
    /// Stop sending (used when the link is gone).
    func halt() { timer?.invalidate(); timer = nil }
}

// ---- Tiny local web server ----
final class Server {
    var listener: NWListener!
    // Phone pairing (LAN mode only)
    let pairCode = String(format: "%06d", Int.random(in: 0..<1_000_000))
    var wrongCodes = 0
    var sessions = Set<String>()
    var phoneURL = ""

    func start() {
        let params = NWParameters.tcp
        if !LAN_MODE { params.requiredInterfaceType = .loopback }   // default: only this Mac can reach it
        params.allowLocalEndpointReuse = true
        do { listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: PORT)!) }
        catch { log("Could not open port \(PORT): \(error)"); exit(1) }
        if LAN_MODE { loadSessions(); phoneURL = "http://\(localHostName()):\(PORT)" }
        listener.stateUpdateHandler = { s in
            switch s {
            case .ready:
                log("RS4 Studio running → http://127.0.0.1:\(PORT)   (Ctrl-C to quit)")
                if LAN_MODE {
                    log("📱 Phone: open \(self.phoneURL)" + (lanIP().map { "  (or http://\($0):\(PORT))" } ?? ""))
                    log("📱 Pairing code: \(self.pairCode)   (\(self.sessions.count) phone(s) already paired)")
                }
            case .failed(let e): log("Server failed: \(e) — is RS4 Studio already running?"); exit(1)
            default: break
            }
        }
        listener.newConnectionHandler = { c in c.start(queue: .main); self.receive(c, Data()) }
        listener.start(queue: .main)
    }
    func loadSessions() {
        if let t = try? String(contentsOf: SESSION_FILE, encoding: .utf8) {
            sessions = Set(t.split(separator: "\n").map(String.init).filter { $0.count == 64 })
        }
    }
    func saveSessions() {
        try? sessions.joined(separator: "\n").write(to: SESSION_FILE, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: SESSION_FILE.path)
    }
    func newToken() -> String {
        var g = SystemRandomNumberGenerator()   // cryptographically secure on macOS
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }
    /// True when the request came from this Mac itself.
    func isLoopback(_ c: NWConnection) -> Bool {
        guard case let .hostPort(h, _) = c.endpoint else { return false }
        let a = "\(h)".split(separator: "%").first.map(String.init) ?? ""
        return a == "127.0.0.1" || a == "::1" || a == "::ffff:127.0.0.1"
    }
    func cookie(_ hdr: [String: String], _ name: String) -> String? {
        for part in (hdr["cookie"] ?? "").split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == name { return String(kv[1]) }
        }
        return nil
    }
    func receive(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, done, err in
            var acc = soFar; if let d = data { acc.append(d) }
            if acc.count > 8 << 20 { c.cancel(); return }
            if let r = acc.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: acc[acc.startIndex..<r.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                let req = lines[0].split(separator: " ").map(String.init)
                var hdr = [String: String]()
                for l in lines.dropFirst() { if let k = l.firstIndex(of: ":") {
                    hdr[l[..<k].lowercased()] = l[l.index(after: k)...].trimmingCharacters(in: .whitespaces) } }
                let len = Int(hdr["content-length"] ?? "0") ?? 0
                let body = acc[r.upperBound...]
                if body.count >= len, req.count >= 2 {
                    self.handle(c, req[0], req[1], hdr, Data(body.prefix(len))); return
                }
            }
            if done || err != nil { c.cancel(); return }
            self.receive(c, acc)
        }
    }
    func reply(_ c: NWConnection, _ code: Int, _ type: String, _ body: Data, _ extra: String = "") {
        let reason = [200: "OK", 303: "See Other", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 429: "Too Many Requests"][code] ?? "OK"
        var out = Data("HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n\(extra)Connection: close\r\n\r\n".utf8)
        out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
    func json(_ c: NWConnection, _ obj: Any, _ code: Int = 200) {
        reply(c, code, "application/json", (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8))
    }
    func redirect(_ c: NWConnection, _ to: String, _ extra: String = "") {
        reply(c, 303, "text/plain", Data(), "Location: \(to)\r\n" + extra)
    }
    func handle(_ c: NWConnection, _ method: String, _ rawPath: String, _ hdr: [String: String], _ body: Data) {
        let path = String(rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let local = isLoopback(c)
        if local {
            // Block other websites from reaching this server (DNS rebinding / cross-site requests).
            let host = hdr["host"] ?? ""
            guard host == "127.0.0.1:\(PORT)" || host == "localhost:\(PORT)" else { return reply(c, 403, "text/plain", Data("forbidden".utf8)) }
        } else {
            // A phone on the Wi-Fi (LAN mode only). It must pair first; the session cookie is tied to this
            // host name, so other websites can't borrow it.
            guard LAN_MODE else { return reply(c, 403, "text/plain", Data("forbidden".utf8)) }
            if path == "/pair" { return pair(c, method, body) }
            guard let t = cookie(hdr, "rs4s"), sessions.contains(t) else {
                return method == "GET" && (path == "/" || path.hasSuffix(".html"))
                    ? redirect(c, "/pair") : reply(c, 403, "text/plain", Data("not paired".utf8))
            }
        }
        if method == "POST" && hdr["x-rs4"] != "1" { return reply(c, 403, "text/plain", Data("forbidden".utf8)) }

        switch (method, path) {
        case ("GET", "/state"):
            var s: [String: Any] = ["status": gimbal.status, "connected": gimbal.ready, "released": gimbal.released, "running": player.running,
                                    "index": player.i, "total": player.frames.count, "label": player.label]
            if let y = gimbal.yaw { s["yaw"] = y }
            if let p = gimbal.pitch { s["pitch"] = p }
            if let t = gimbal.lastReport { s["reportAge"] = Date().timeIntervalSince(t) }
            s["phone"] = !local
            if LAN_MODE && local { s["lan"] = ["url": phoneURL, "code": pairCode, "paired": sessions.count, "locked": wrongCodes >= MAX_WRONG_CODES] }
            json(c, s)
        case ("POST", "/play"):
            guard gimbal.ready else { return json(c, ["error": "Gimbal not connected"], 409) }
            guard let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let raw = o["frames"] as? [Any] else { return json(c, ["error": "bad request"], 400) }
            var frames = [Frame](); frames.reserveCapacity(raw.count)
            for x in raw {
                if let s = x as? String, s == "R" { frames.append(.recenter) }
                else if let a = x as? [Any], a.count == 5, (a[0] as? String) == "M",
                        let p = a[1] as? NSNumber, let r = a[2] as? NSNumber, let t = a[3] as? NSNumber, let tm = a[4] as? NSNumber {
                    frames.append(.move(p.intValue, r.intValue, t.intValue, tm.intValue))
                }
                else if let a = x as? [NSNumber], a.count == 3 { frames.append(.stick(a[0].intValue, a[1].intValue, a[2].intValue)) }
                else { return json(c, ["error": "bad frame"], 400) }
            }
            player.play(frames, label: (o["label"] as? String) ?? "move")
            json(c, ["ok": true, "frames": frames.count])
        case ("POST", "/stop"):
            player.stop(); log("■ stop" + (local ? "" : " (phone)")); json(c, ["ok": true])
        case ("POST", "/release"):
            gimbal.release(); json(c, ["ok": true])
        case ("POST", "/connect"):
            gimbal.reconnect(); json(c, ["ok": true])
        case ("POST", "/unpair-all"):
            guard local else { return reply(c, 403, "text/plain", Data("forbidden".utf8)) }
            sessions.removeAll(); saveSessions(); log("📱 All phones unpaired"); json(c, ["ok": true])
        case ("GET", _):
            let name = path == "/" ? "index.html" : String(path.dropFirst())
            guard name.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil, !name.hasPrefix("."),
                  let data = try? Data(contentsOf: WEB_DIR.appendingPathComponent(name)) else {
                return reply(c, 404, "text/plain", Data("not found".utf8))
            }
            let type = name.hasSuffix(".html") ? "text/html; charset=utf-8" : name.hasSuffix(".js") ? "text/javascript" :
                       name.hasSuffix(".css") ? "text/css" : "application/octet-stream"
            reply(c, 200, type, data)
        default:
            reply(c, 404, "text/plain", Data("not found".utf8))
        }
    }
}

extension Server {
    /// GET shows the code form; POST checks the code and hands the phone a session cookie.
    func pair(_ c: NWConnection, _ method: String, _ body: Data) {
        let locked = wrongCodes >= MAX_WRONG_CODES
        if method == "POST" {
            if locked { return redirect(c, "/pair?locked") }
            let form = String(decoding: body, as: UTF8.self)
            let entered = form.split(separator: "&").compactMap { kv -> String? in
                let p = kv.split(separator: "=", maxSplits: 1); return p.count == 2 && p[0] == "code" ? String(p[1]) : nil
            }.first?.filter(\.isNumber) ?? ""
            guard entered == pairCode else {
                wrongCodes += 1; log("📱 Wrong pairing code (\(wrongCodes)/\(MAX_WRONG_CODES))")
                if wrongCodes >= MAX_WRONG_CODES { log("📱 Pairing locked. Restart RS4 Studio to get a new code.") }
                return redirect(c, "/pair?wrong")
            }
            let t = newToken(); sessions.insert(t); saveSessions(); log("📱 Phone paired")
            return redirect(c, "/", "Set-Cookie: rs4s=\(t); Path=/; HttpOnly; SameSite=Strict; Max-Age=31536000\r\n")
        }
        guard method == "GET" else { return reply(c, 404, "text/plain", Data("not found".utf8)) }
        let page = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Pair phone · RS4 Studio</title><style>
        :root{--bg:#f4f3ef;--panel:#fff;--ink:#1b1b1a;--muted:#6c6a64;--line:#e2dfd7;--accent:#d9480f}
        @media (prefers-color-scheme:dark){:root{--bg:#121211;--panel:#1c1c1a;--ink:#ecebe6;--muted:#9b988f;--line:#2e2d2a;--accent:#ff7a3d}}
        body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.45 -apple-system,system-ui,sans-serif;display:grid;place-items:center;min-height:100vh;padding:16px;box-sizing:border-box}
        form{background:var(--panel);border:1px solid var(--line);border-radius:16px;padding:24px;max-width:340px;width:100%}
        h1{font-size:20px;margin:0 0 6px}p{color:var(--muted);margin:0 0 18px;font-size:14px}
        input{width:100%;box-sizing:border-box;font:600 28px/1 ui-monospace,monospace;letter-spacing:.3em;text-align:center;padding:12px;border:1px solid var(--line);border-radius:10px;background:var(--bg);color:var(--ink)}
        button{margin-top:14px;width:100%;padding:14px;border:0;border-radius:10px;background:var(--accent);color:#fff;font:600 17px -apple-system,system-ui,sans-serif}
        .err{color:#c92a2a;font-size:14px;margin-top:10px}
        </style></head><body><form method="post" action="/pair">
        <h1>Pair this phone</h1><p>Type the 6-digit code shown in Terminal or on the Mac's RS4 Studio page.</p>
        \(locked ? "<p class=err>Too many wrong codes. Restart RS4 Studio on the Mac for a new one.</p>" :
          "<input name=code inputmode=numeric autocomplete=one-time-code maxlength=6 pattern=[0-9]{6} required autofocus><button>Pair</button><div class=err id=e></div>")
        </form><script>if(location.search.includes('wrong'))document.getElementById('e').textContent='That code didn’t match. Try again.'</script></body></html>
        """
        reply(c, 200, "text/html; charset=utf-8", Data(page.utf8))
    }
}
/// This Mac's Bonjour name, e.g. MacBook-Pro-3.local (phones on the same Wi-Fi can open it).
func localHostName() -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil"); p.arguments = ["--get", "LocalHostName"]
    let pipe = Pipe(); p.standardOutput = pipe
    guard (try? p.run()) != nil else { return "localhost" }; p.waitUntilExit()
    let n = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return n.isEmpty ? "localhost" : n + ".local"
}
/// This Mac's Wi-Fi IPv4 address, if any.
func lanIP() -> String? {
    var ifs: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&ifs) == 0 else { return nil }; defer { freeifaddrs(ifs) }
    var p = ifs
    while let i = p {
        let a = i.pointee
        if a.ifa_addr.pointee.sa_family == UInt8(AF_INET), String(cString: a.ifa_name).hasPrefix("en") {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(a.ifa_addr, socklen_t(a.ifa_addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: buf); if !ip.hasPrefix("169.254") { return ip }
        }
        p = a.ifa_next
    }
    return nil
}

let gimbal = Gimbal()
let player = Player()
let server = Server()
server.start()
signal(SIGINT) { _ in gimbal.send(joystick(tilt: 0, roll: 0, pan: 0)); print("\nBye"); exit(0) }
RunLoop.main.run()
