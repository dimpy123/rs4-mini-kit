# DJI RS4 Mini — BLE protocol notes (from Ronin app capture, 2026-11-20 18:52)

Device: "DJI RS4 MINI-XXXXXX" (advertised name), any RS4 Mini
GATT: phone writes (Write Without Response) to ATT handle 0x0015 (21); gimbal notifies on 0x0012 (18).
Framing: DJI DUML. 0x55 | len (10 bits) + ver | crc8 | src | dst | seq(LE16) | type | cmdset | cmdid | payload | crc16.
Notifications are a byte stream; frames can span packets.

## Commands seen
| What | dst | set/id | payload |
|---|---|---|---|
| Joystick (speed) | 0x04 | 04/01 | int16 tilt, int16 roll, int16 pan (LE), then 00 00 02. Center 1024, range ~364..1684. Sent ~15x/sec while held; one 1024/1024/1024 frame on release. |
| Recenter | 0x04 | 04/4c | fe 01 |
| Keepalive? | 0x04 | 00/34 | 01 01 00 00 00 00, every ~2 s |
| Pings | various | 00/01 | (empty) |

Joystick timeline: 18:53:00 pan left (pan -> 366), 18:53:06 pan right (1683), 18:53:12 tilt (1665), 18:53:17 tilt other way (367), 18:53:24 recenter.
Mode switches were done on the gimbal (not in phone->gimbal traffic). Motionlapse and record not captured.

Tools: pklg.py (iOS PacketLogger reader), att.py (ATT extraction for given ACL handles), duml.py (frame splitter/parser).

## 2026-11-20 19:30 — CONFIRMED WORKING from the Mac
rs4move.swift (compiled: ./rs4move "pan:+250:2, wait:1, pan:-250:2, wait:1, recenter") moved the gimbal.
- Joystick frames alone work (no handshake needed). src 0x00 -> dst 0x04, set 04 id 01, type 0x40, ~15 Hz.
- After the first run macOS keeps a system connection and the gimbal stops advertising; the script uses retrieveConnectedPeripherals(FFF0).
- Phone Bluetooth must be off (gimbal accepts one central).

## Speed test 2026-11-20 19:31 (joystick 04/01, pan)
Linear: deg/s ≈ 0.049 × stick offset. 300→14.8, 400→19.5, 500→24.5, 660 (full)→31.9 °/s. Returns within ~1° over 90°.
Faster moves need the absolute-position command (not yet captured) or a higher joystick speed setting in the Ronin app.

## RS4 Studio (2026-11-21)
`./studio.sh` → builds `rs4studio` if needed, opens http://127.0.0.1:8766.
- `rs4studio.swift`: holds the BLE link (auto-reconnects), plays joystick frame lists at 15 Hz, reports yaw/pitch. Loopback only; POSTs need header `X-RS4: 1` and a localhost Host header.
  - API: `GET /state`, `POST /play {label, frames:[[tilt,roll,pan] | "R"]}`, `POST /stop`.
- `studio/index.html`: all move logic is here. Moves are relative degrees + duration + easing, converted to stick units at 0.049 °/s per unit with rounding carried forward. Too-fast moves are auto-stretched to stay ≤620.
  - Presets: pans and tilts, reveals, 360/spiral/scan/timelapse steps, handheld float, impact shake, roll (untested), hold, recenter, back to start.
  - Chain: per-item params, reorder, repeat, saved chains (localStorage).
- Live test 2026-11-21: pan 45° → 45.0°/45.1° back; tilt 20° → 19.8°/19.9° (same 0.049 scale); no deadzone (stick ~5 still moves: 1° → 0.9°). Roll WORKS (user confirmed visually; 12° command, no roll readout available).

## Timed move / whip command — FOUND 2026-11-21
DUML src 02 → dst 04, cmdset 04 id 14. Payload (8 bytes, same layout as DJI R SDK "position control" 0E/00):
`int16 pan, int16 roll, int16 tilt` (0.1°, + = right / up) · `uint8 ctrl` (bit0 1 = absolute, 0 = relative; R SDK bits 1-3 = axis invalid, untested) · `uint8 time` (0.1 s).
- The gimbal replies `04/14: 00` (accepted). It moves at constant speed and arrives after `time`.
- Measured: +80° in 3.0 s → +80.1° (26.7°/s, linear); 90° in 0.5 s → 90.3°; 90° in 0.3 s (~300°/s) → 90.2°; studio presets landed within 0.2°.
- ⚠ time = 0 is a different mode: value ÷ 20 = degrees, at the gimbal's default speed, and commands ACCUMULATE. A 15 Hz stream of these went 150° instead of 20°, and values above ~1638 overflow and reverse. Always send time ≥ 1.
- What didn't work over BLE: the R SDK command inside DUML (0E/00, src 00 or 02) and a raw R SDK 0xAA frame (its CRC was verified against the spec sample). Both were silently ignored.
- R SDK CRC (for reference): CRC16 poly 0x8005 init 0xC55C refin/refout; CRC32 poly 0x04C11DB7 init 0xC55C0000 refin/refout. In code, use the reflected init (0x3AA3 / 0x00003AA3).
- RS4 Studio: frame `["M", pan, roll, tilt, time]` → moveFrame(); presets Whip pan / Whip tilt / Whip & return use it. Smooth eased moves stay on the joystick.
- probe.swift / ./probe: send any single DUML or R SDK frame and log replies plus before/after angles. Optional follow-up frame after N s.

## Phone remote (2026-11-22)
`./studio.sh phone` (or `./rs4studio --lan`) also listens on Wi-Fi. The Mac keeps the Bluetooth link; the phone is just a remote.
- Phone opens http://MacBook-Pro-3.local:8766 → /pair → enters the 6-digit code printed in Terminal (also shown on the Mac page).
- Pairing sets an HttpOnly SameSite=Strict cookie (`rs4s`, 64-hex token). Tokens live in `.phone-sessions` (mode 600), so a phone stays paired across restarts. "Unpair all phones" on the Mac page clears them.
- 5 wrong codes lock pairing until restart. Phones can't call /unpair-all. POSTs still need `X-RS4: 1`. Loopback keeps the old Host check.
- Without `--lan` nothing changed: loopback only.
- Phone layout (≤700px): 2-column presets, big nudge pad, fixed bottom bar with Run chain + Stop.
