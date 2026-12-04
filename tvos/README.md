# Earwax 4K (tvOS / Apple TV Native App)

A native Apple TV app that receives the `UDP 8032` stream (AIR-Look / AIR-ES protocol) directly from your Wi-Fi ear camera and renders it full-screen in 4K with minimal latency.

![Earwax 4K on Apple TV](../docs/screenshot-tvos.png)

## Files

- `MimikakiTV/MimikakiTVApp.swift` — SwiftUI app entry point
- `MimikakiTV/ContentView.swift` — Siri Remote UI, brightness boost, screensaver lock, Wi-Fi switch reconnect
- `MimikakiTV/CameraLayerView.swift` — Direct `CALayer` renderer bypassing SwiftUI view diffing
- `MimikakiTV/EarCameraReceiver.swift` — Decoupled UDP 8032 receiver & eager JPEG decode queue with out-of-order chunk reassembly
- `MimikakiTV/Info.plist` — Display name (`Earwax 4K`) and `NSLocalNetworkUsageDescription`
- `MimikakiTV.xcodeproj` — Ready-to-open Xcode project

## Deploying to Apple TV

1. Install **Xcode** (with the **tvOS** platform component).
2. Connect your Mac and Apple TV to the same home network, then pair them wirelessly:
   - On Apple TV: open **Settings → Remotes and Devices → Remote App and Devices** and leave it open.
   - On Mac: open **Xcode → Open Developer Tool → DeviceHub** (or **Window → Devices and Simulators**), pair the Apple TV, and enter the 6-digit PIN shown on your TV.
3. Open `tvos/MimikakiTV.xcodeproj` in Xcode.
4. Under **TARGETS → MimikakiTV → Signing & Capabilities**, choose your **Team** (free Apple ID works for 7-day sideloading; paid Apple Developer Program gives 1-year / TestFlight signing).
5. Select your Apple TV as the run destination (switch Run Build Configuration to **Release** for best performance) and press **Run (`⌘R`)**.

## Using Earwax 4K

1. Turn on your ear camera.
2. On Apple TV, open **Settings → Network → Wi-Fi** (or click **"設定を開く"** inside the app) and connect to your ear camera's SSID.
3. Return to **Earwax 4K** — the app automatically recreates its UDP socket and starts displaying the live feed.
4. While video is active, the Apple TV screensaver is automatically disabled.

### Siri Remote Controls

- **Play / Pause button**: Toggle the HUD overlay on / off (when hidden, pressing Select, Play/Pause, or Menu restores the HUD)
- **Bottom control bar**:
  - `自動回転: ON/OFF` — Accelerometer auto-leveling (ON by default)
  - `↺ 90°` / `↻ 90°` — Manual 90° rotation
  - `鏡像: ON/OFF` — Horizontal mirror
  - `明るさ: 標準 / +1 / +2 / +3` — Zero-latency GPU brightness & contrast boost
  - `−` / `1.0x` / `＋` — Zoom (click the zoom label to reset)
  - `UIを隠す` — Hide all controls for full-screen viewing
