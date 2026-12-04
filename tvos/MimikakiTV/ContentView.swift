import CoreGraphics
import SwiftUI

@MainActor
final class CameraViewModel: ObservableObject {
    @Published var isConnected = false
    @Published var statusText = "待機中"

    @Published var autoRotate = true { didSet { refreshTransform() } }
    @Published var manualDeg: Double = 0 { didSet { refreshTransform() } }
    @Published var mirror = false { didSet { refreshTransform() } }
    @Published var zoom: CGFloat = 1.0 { didSet { refreshTransform() } }
    @Published var brightnessLevel: Int = 0
    @Published var showOverlay = true

    var brightnessAmount: Double {
        Double(brightnessLevel) * 0.12
    }

    var contrastAmount: Double {
        1.0 + Double(brightnessLevel) * 0.07
    }

    var brightnessLabel: String {
        brightnessLevel == 0 ? "明るさ: 標準" : "明るさ: +\(brightnessLevel)"
    }

    func cycleBrightness() {
        brightnessLevel = (brightnessLevel + 1) % 4
    }

    @Published var cameraIP: String = EarCameraReceiver.defaultIP

    private weak var layerView: CameraLayerUIView?
    private var receiver: EarCameraReceiver?
    private var latestRollDeg: Double = 0
    private var lastStatusUpdate: Double = 0

    func attach(layerView: CameraLayerUIView) {
        self.layerView = layerView
        refreshTransform()
    }

    private func currentDegrees() -> Double {
        manualDeg + (autoRotate ? latestRollDeg : 0)
    }

    private func refreshTransform() {
        layerView?.updateTransform(degrees: currentDegrees(), mirror: mirror, zoom: zoom)
    }

    func start() {
        stop()
        let recv = EarCameraReceiver(
            cameraIP: cameraIP,
            cameraPort: EarCameraReceiver.defaultPort,
            onFrame: { [weak self] frame in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.latestRollDeg = frame.rollDeg
                    // Push CGImage + transform directly to CALayer without triggering SwiftUI body recomputation
                    self.layerView?.render(
                        image: frame.image,
                        degrees: self.currentDegrees(),
                        mirror: self.mirror,
                        zoom: self.zoom
                    )

                    // Throttle SwiftUI status HUD text updates to 4 Hz (every 250ms)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastStatusUpdate >= 0.25 {
                        self.lastStatusUpdate = now
                        self.statusText = String(
                            format: "%.1f fps | %.1fms | %.0f° | drop:%d",
                            frame.fps, frame.decodeMs, frame.rollDeg, frame.droppedFrames
                        )
                    }
                }
            },
            onConnectionChange: { [weak self] connected in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isConnected = connected
                    UIApplication.shared.isIdleTimerDisabled = connected
                    if !connected {
                        self.layerView?.render(image: nil, degrees: self.manualDeg, mirror: self.mirror, zoom: self.zoom)
                        self.statusText = "待機中 (\(self.cameraIP):8032)"
                    }
                }
            }
        )
        self.receiver = recv
        recv.start()
    }

    func stop() {
        receiver?.stop()
        receiver = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func rotateLeft() {
        manualDeg = (manualDeg - 90).truncatingRemainder(dividingBy: 360)
    }

    func rotateRight() {
        manualDeg = (manualDeg + 90).truncatingRemainder(dividingBy: 360)
    }

    func zoomIn() {
        zoom = min(4.0, zoom + 0.25)
    }

    func zoomOut() {
        zoom = max(0.5, zoom - 0.25)
    }

    func resetView() {
        zoom = 1.0
        manualDeg = 0
    }
}

struct InvisibleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var vm = CameraViewModel()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraLayerView { view in
                vm.attach(layerView: view)
            }
            .brightness(vm.brightnessAmount)
            .contrast(vm.contrastAmount)
            .ignoresSafeArea()

            if !vm.isConnected {
                VStack(spacing: 24) {
                    HStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.3)
                        Text("耳かきカメラを探しています...")
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("1. 耳かきの電源を ON にしてください")
                        Text("2. Apple TV の「設定 → ネットワーク → Wi-Fi」で耳かきの SSID に接続してください")
                        Text("3. 接続されると自動で映像が表示されます（送信先: \(vm.cameraIP):8032）")
                    }
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)

                    HStack(spacing: 20) {
                        Button("設定を開く") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        Button("今すぐ再接続") {
                            vm.start()
                        }
                    }
                    .padding(.top, 8)
                }
                .padding(40)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            }

            if vm.showOverlay {
                VStack {
                    // Top-left compact badge
                    HStack(spacing: 12) {
                        Circle()
                            .fill(vm.isConnected ? Color.green : Color.red)
                            .frame(width: 12, height: 12)
                        Text(vm.statusText)
                            .font(.system(size: 24, design: .monospaced))
                            .lineLimit(1)
                        Text("・再生/一時停止でUI切替")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
                    .padding(.leading, 20)

                    Spacer()

                    // Bottom Siri Remote control bar
                    HStack(spacing: 14) {
                        Button(vm.autoRotate ? "自動回転: ON" : "自動回転: OFF") {
                            vm.autoRotate.toggle()
                        }
                        Button("↺ 90°") {
                            vm.rotateLeft()
                        }
                        Button("↻ 90°") {
                            vm.rotateRight()
                        }
                        Button(vm.mirror ? "鏡像: ON" : "鏡像: OFF") {
                            vm.mirror.toggle()
                        }
                        Button(vm.brightnessLabel) {
                            vm.cycleBrightness()
                        }
                        Button("−") {
                            vm.zoomOut()
                        }
                        Button(String(format: "%.1fx", vm.zoom)) {
                            vm.resetView()
                        }
                        Button("＋") {
                            vm.zoomIn()
                        }
                        Button("UIを隠す") {
                            vm.showOverlay = false
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 18))
                    .padding(.bottom, 18)
                }
                .ignoresSafeArea()
            } else {
                // Invisible focusable catcher so pressing Select (Enter) or Play/Pause (Space) always restores UI
                Button(action: {
                    vm.showOverlay = true
                }) {
                    Color.clear.frame(width: 1, height: 1)
                }
                .buttonStyle(InvisibleButtonStyle())
            }
        }
        .onAppear {
            vm.start()
        }
        .onDisappear {
            vm.stop()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                // Recreate socket immediately when returning from tvOS Settings after Wi-Fi switch
                vm.start()
            } else if newPhase == .background {
                vm.stop()
            }
        }
        .onPlayPauseCommand {
            vm.showOverlay.toggle()
        }
        .onExitCommand {
            if !vm.showOverlay {
                vm.showOverlay = true
            }
        }
    }
}
