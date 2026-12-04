# Earwax 4K

> [日本語版 README はこちら (README.ja.md)](README.ja.md)

Put your budget Wi-Fi ear camera (otoscope) on a giant 4K TV — natively on **Apple TV (tvOS)**, or via an ultra-low-latency **macOS / Windows / Linux** viewer.

Built for **AIR-Look / AIR-ES / Wifiview** family wireless ear cameras (`192.168.0.10`, UDP `8032`) with zero vendor bloatware, ads, or tracking.

![Earwax 4K on Apple TV](docs/screenshot-tvos.png)

---

## What's Inside

| Component | Path | Platform | Highlights |
| --- | --- | --- | --- |
| **Apple TV Native App** | [`tvos/`](tvos/) | tvOS 16+ (Apple TV 4K / HD) | Direct UDP 8032 reception, `CALayer` rendering, Siri Remote UI, auto-rotation, 4-level GPU brightness boost, screensaver prevention, auto-reconnect on Wi-Fi switch |
| **Cross-Platform Web Viewer (Experimental)** | [`experiments/mimikaki_viewer.py`](experiments/mimikaki_viewer.py) | macOS / Windows / Linux | Experimental prototype — zero external dependencies (Python 3 stdlib only), ACK-paced WebSocket + `<canvas>`, LAN streaming & `/stream.mjpg` (VLC / OBS) |
| **Native macOS Viewer** | [`native/macos/MimikakiNative.swift`](native/macos/MimikakiNative.swift) | macOS | Direct `UDP -> CoreGraphics -> CALayer` rendering with zero external dependencies |

---

## Quick Start

### 1. Apple TV (tvOS) — *Earwax 4K*

See [`tvos/README.md`](tvos/README.md) for the full Xcode setup, wireless Apple TV pairing, and Siri Remote guide.

```bash
open tvos/MimikakiTV.xcodeproj
```

1. Select your **Team** under **Signing & Capabilities**.
2. Pair your Apple TV wirelessly via **Xcode → Open Developer Tool → DeviceHub** (or **Devices and Simulators**).
3. Choose your Apple TV as the run destination (Release configuration recommended) and press **Run (`⌘R`)**.
4. On Apple TV, switch Wi-Fi to your ear camera's SSID under **Settings → Network → Wi-Fi** and return to **Earwax 4K**.

> **Note on range:** Budget ear cameras use a tiny low-power 2.4 GHz antenna designed for holding a phone nearby. Placing the Apple TV in line of sight (rather than behind a metal TV backplate) significantly reduces packet drops.

### 2. Experimental Web Viewer (macOS / Windows / Linux)

No `pip install` required — Python 3 standard library only:

1. Connect your PC's Wi-Fi to the ear camera's SSID.
2. Run:

```bash
python3 experiments/mimikaki_viewer.py
```

On Windows:

```powershell
python experiments/mimikaki_viewer.py
```

3. Open http://127.0.0.1:8080/ in your browser (or http://`<your-lan-ip>`:8080/ from another device on a dual-NIC setup).
   - Standard MJPEG stream for VLC / OBS: `http://127.0.0.1:8080/stream.mjpg`

#### Keyboard Shortcuts (Web & macOS Native)

| Key | Action |
| --- | --- |
| `F` / Double-click | Toggle fullscreen |
| `A` | Toggle accelerometer auto-rotation |
| `Q` / `E` | Rotate −90° / +90° |
| `M` | Toggle horizontal mirror |
| `+` / `-` / `0` | Zoom in / out / reset |
| `S` | Save PNG snapshot (Web viewer) |

### 3. Native macOS Viewer

```bash
swiftc -O native/macos/MimikakiNative.swift -o mimikaki-native -framework AppKit -framework QuartzCore -framework ImageIO
./mimikaki-native
```

---

## Tested Hardware

- **Wi-Fi Ear Camera (AIR-Look / UDP 8032)**: [Amazon.co.jp (ASIN: B0HC1KHD98)](https://www.amazon.co.jp/dp/B0HC1KHD98)
- **Apple TV**: Apple TV 4K (2nd generation, tvOS 27.2)

---

## Protocol Notes (AIR-Look / AIR-ES Family)

- **Camera AP / Port**: `192.168.0.10`, UDP `8032` (client typically gets `192.168.0.100` via DHCP)
- **Start / Keepalive Packet** (24 bytes): `99 99 01 00` followed by 20 zero bytes
- **Video Chunk Packet**: 24-byte little-endian header (`<BBBBIIHHII`) + JPEG payload
  - `byte 0`: Magic (`0x66`)
  - `byte 1`: Chunk flag (`0x01` = first, `0x03` = middle, `0x02` = last)
  - `byte 3`: Frame ID (`uint8`)
  - `byte 4..7`: Total JPEG frame length (`uint32`)
  - `byte 12..13`: Chunk index (`uint16`)
  - `byte 14..15`: Chunk payload length (`uint16`, typically up to `1436`)
  - `byte 16..19`: Packed 3-axis 10-bit signed accelerometer (`x = bits[9:0]`, `y = bits[19:10]`, `z = bits[29:20]`, 1G ≈ 256)
  - `byte 24..`: JPEG slice (`FF D8` ... `FF D9`)
