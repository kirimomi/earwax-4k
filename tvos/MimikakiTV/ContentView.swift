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
    @Published var zoom: CGFloat = 1.5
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
        zoom = 1.5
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
                VStack(spacing: 20) {
                    ProgressView()
                        .scaleEffect(1.6)
                    Text("耳かきカメラ待機中...")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Text("Apple TV の「設定 → ネットワーク → Wi-Fi」で\n耳かきの SSID に接続してください (\(vm.cameraIP):8032)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(36)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            }

            if vm.showOverlay {
                VStack {
                    // Top status bar
                    HStack(spacing: 12) {
                        Circle()
                            .fill(vm.isConnected ? Color.green : Color.red)
                            .frame(width: 14, height: 14)
                        if vm.isConnected {
                            Text(String(
                                format: "接続中 | %.1f fps | decode %.1fms | 傾き %.0f° (%d, %d, %d)",
                                vm.fps, vm.decodeMs, vm.rollDeg,
                                vm.accel.x, vm.accel.y, vm.accel.z
                            ))
                            .font(.system(.callout, design: .monospaced))
                        } else {
                            Text("待機中 (\(vm.cameraIP):8032)")
                                .font(.callout)
                        }
                        Spacer()
                        Text("再生/一時停止ボタンでUI表示切替")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(.top, 28)
                    .padding(.horizontal, 48)

                    Spacer()

                    // Bottom Siri Remote control bar
                    HStack(spacing: 18) {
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
                    .padding(.horizontal, 28)
                    .padding(.vertical, 18)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 20))
                    .padding(.bottom, 36)
                }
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
