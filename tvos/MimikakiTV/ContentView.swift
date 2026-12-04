import CoreGraphics
import SwiftUI

@MainActor
final class CameraViewModel: ObservableObject {
    @Published var currentImage: CGImage?
    @Published var isConnected = false
    @Published var fps: Double = 0
    @Published var decodeMs: Double = 0
    @Published var rollDeg: Double = 0
    @Published var accel: (x: Int, y: Int, z: Int) = (0, 0, 0)

    @Published var autoRotate = true
    @Published var manualDeg: Double = 0
    @Published var mirror = false
    @Published var zoom: CGFloat = 1.0
    @Published var showOverlay = true

    @Published var cameraIP: String = EarCameraReceiver.defaultIP

    private var receiver: EarCameraReceiver?

    var effectiveDegrees: Double {
        manualDeg + (autoRotate ? rollDeg : 0)
    }

    func start() {
        stop()
        let recv = EarCameraReceiver(
            cameraIP: cameraIP,
            cameraPort: EarCameraReceiver.defaultPort,
            onFrame: { [weak self] frame in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.currentImage = frame.image
                    self.rollDeg = frame.rollDeg
                    self.accel = frame.accel
                    self.fps = frame.fps
                    self.decodeMs = frame.decodeMs
                }
            },
            onConnectionChange: { [weak self] connected in
                Task { @MainActor [weak self] in
                    self?.isConnected = connected
                    if !connected {
                        self?.fps = 0
                        self?.currentImage = nil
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
    @StateObject private var vm = CameraViewModel()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraLayerView(
                image: vm.currentImage,
                degrees: vm.effectiveDegrees,
                mirror: vm.mirror,
                zoom: vm.zoom
            )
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
                        if vm.isConnected {
                            Text(String(
                                format: "%.1f fps | %.1fms | %.0f° (%d,%d,%d)",
                                vm.fps, vm.decodeMs, vm.rollDeg,
                                vm.accel.x, vm.accel.y, vm.accel.z
                            ))
                            .font(.system(size: 24, design: .monospaced))
                            .lineLimit(1)
                        } else {
                            Text("待機中 (\(vm.cameraIP):8032)")
                                .font(.system(size: 24))
                                .lineLimit(1)
                        }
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
