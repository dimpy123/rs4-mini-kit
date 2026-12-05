# RS4 Mini Kit

Control a **DJI RS4 Mini** gimbal from a Mac over Bluetooth — no Ronin app needed.
Includes **RS4 Studio**, a browser control panel (pans, tilts, reveals, 360s, timelapse steps, chained moves) you can also run from your phone.

## Quick start (macOS)

Requires Xcode command-line tools (`xcode-select --install`).

```sh
./studio.sh          # control page on this Mac → http://127.0.0.1:8766
./studio.sh phone    # also allow a phone on the same Wi‑Fi (enter the pairing code shown in Terminal)
```

Turn **off Bluetooth on your phone** (or close the Ronin app) first — the gimbal only accepts one connection.
The first run asks macOS for Bluetooth permission.

## What's here

| File | What it does |
|---|---|
| `rs4studio.swift` | Holds the BLE link, auto-reconnects, plays moves, serves the web UI |
| `studio/index.html` | The control panel — all move/easing logic lives here |
| `studio.sh` | Builds and launches RS4 Studio |
| `rs4move.swift`, `orbit360.swift`, `speedtest.swift`, `scan.swift`, `probe.swift` | Small command-line tools used while reverse-engineering |
| `PROTOCOL.md` | Notes on the gimbal's BLE protocol (DJI DUML framing, joystick + timed-move commands) |
| `duml.py`, `pklg.py`, `att.py` | Python helpers for decoding iOS Bluetooth captures |

Build any tool with `swiftc -O <file>.swift -o <name>`.

## Notes

- Unofficial; not affiliated with DJI. Use at your own risk.
- Phone mode is LAN-only and requires a one-time pairing code; paired sessions are stored locally in `.phone-sessions` (git-ignored).
