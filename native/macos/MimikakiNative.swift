import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore

// AIR-Look / AIR-ES (UDP 8032) Ultra-Low-Latency Native macOS Viewer
// Zero external dependencies. Compile with:
//   swiftc -O native/macos/MimikakiNative.swift -o mimikaki-native -framework AppKit -framework QuartzCore -framework ImageIO

let CAMERA_IP = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "192.168.0.10"
let CAMERA_PORT: UInt16 = CommandLine.arguments.count > 2 ? (UInt16(CommandLine.arguments[2]) ?? 8032) : 8032

let START_PACKET: [UInt8] = [
    0x99, 0x99, 0x01, 0x00,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
]

@inline(__always)
func unpackSigned10(_ v: UInt32) -> Int {
    let x = Int(v & 0x3FF)
    return x >= 512 ? x - 1024 : x
}

struct FrameResult {
    let image: CGImage
    let rollDeg: Double
    let accel: (Int, Int, Int)
    let fps: Double
    let decodeMs: Double
}

final class CameraView: NSView {
    private let imageLayer = CALayer()
    private let statusLabel = NSTextField(labelWithString: "接続待機中... (\(CAMERA_IP):\(CAMERA_PORT))")

    var autoRotate = false
    var manualDeg: Double = 0
    var sensorDeg: Double = 0
    var mirror = false
    var zoom: CGFloat = 1.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        imageLayer.contentsGravity = .resizeAspect
        imageLayer.backgroundColor = NSColor.black.cgColor
        imageLayer.actions = [
            "contents": NSNull(),
            "transform": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
        layer?.addSublayer(imageLayer)

        statusLabel.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        statusLabel.textColor = NSColor.white
        statusLabel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        statusLabel.drawsBackground = true
        statusLabel.isBezeled = false
        statusLabel.isEditable = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.bounds = bounds
        imageLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override var acceptsFirstResponder: Bool { true }

    func applyTransform() {
        let deg = manualDeg + (autoRotate ? sensorDeg : 0)
        let rad = CGFloat(deg * .pi / 180.0)
        var t = CATransform3DIdentity
        t = CATransform3DScale(t, mirror ? -zoom : zoom, zoom, 1.0)
        t = CATransform3DRotate(t, -rad, 0, 0, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.transform = t
        CATransaction.commit()
    }

    func update(frame: FrameResult) {
        sensorDeg = -frame.rollDeg
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = frame.image
        if autoRotate {
            let deg = manualDeg + sensorDeg
            let rad = CGFloat(deg * .pi / 180.0)
            var t = CATransform3DIdentity
            t = CATransform3DScale(t, mirror ? -zoom : zoom, zoom, 1.0)
            t = CATransform3DRotate(t, -rad, 0, 0, 1)
            imageLayer.transform = t
        }
        CATransaction.commit()

        let mode = [
            autoRotate ? "自動回転ON" : "自動回転OFF",
            mirror ? "鏡像ON" : "鏡像OFF",
            String(format: "%.1fx", zoom)
        ].joined(separator: " | ")
        statusLabel.stringValue = String(
            format: " Native直接描画 | %.1f fps | decode %.1fms | 傾き %.0f° (%d,%d,%d) | %@ | [F]全画面 [A]回転 [M]鏡像 [Q/E]±90° [+/-]拡大 ",
            frame.fps, frame.decodeMs, frame.rollDeg,
            frame.accel.0, frame.accel.1, frame.accel.2, mode
        )
    }

    override func keyDown(with event: NSEvent) {
        guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return }
        switch chars {
        case "f":
            window?.toggleFullScreen(nil)
        case "a":
            autoRotate.toggle()
            applyTransform()
        case "m":
            mirror.toggle()
            applyTransform()
        case "q":
            manualDeg = (manualDeg - 90).truncatingRemainder(dividingBy: 360)
            applyTransform()
        case "e":
            manualDeg = (manualDeg + 90).truncatingRemainder(dividingBy: 360)
            applyTransform()
        case "+", "=":
            zoom = min(4.0, zoom + 0.25)
            applyTransform()
        case "-":
            zoom = max(0.5, zoom - 0.25)
            applyTransform()
        case "0":
            zoom = 1.0
            manualDeg = 0
            applyTransform()
        case "h":
            statusLabel.isHidden.toggle()
        default:
            super.keyDown(with: event)
        }
    }
}

final class UDPReceiver {
    private var running = true
    private let onFrame: (FrameResult) -> Void

    init(onFrame: @escaping (FrameResult) -> Void) {
        self.onFrame = onFrame
    }

    func start() {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.loop()
        }
    }

    func stop() {
        running = false
    }

    private func loop() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var rcvBuf: Int32 = 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CAMERA_PORT.bigEndian
        inet_pton(AF_INET, CAMERA_IP, &addr.sin_addr)

        var recvBuf = [UInt8](repeating: 0, count: 4096)
        var currentFid: Int = -1
        var chunks: [Int: Data] = [:]
        var currentAccel = (0, 0, 0)
        var lastKeepalive: Double = 0
        var fpsStart = CFAbsoluteTimeGetCurrent()
        var fpsCount = 0
        var currentFps = 0.0

        while running {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastKeepalive >= 1.5 {
                _ = START_PACKET.withUnsafeBytes { ptr in
                    withUnsafePointer(to: &addr) { aPtr in
                        aPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            sendto(fd, ptr.baseAddress, ptr.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                lastKeepalive = now
            }

            let n = recv(fd, &recvBuf, recvBuf.count, 0)
            if n <= 24 { continue }

            let magic = recvBuf[0]
            if magic != 0x66 { continue }

            let flags = recvBuf[1]
            let fid = Int(recvBuf[3])
            let chunkIdx = Int(UInt16(recvBuf[12]) | (UInt16(recvBuf[13]) << 8))
            let payloadLen = Int(UInt16(recvBuf[14]) | (UInt16(recvBuf[15]) << 8))
            let accelRaw = UInt32(recvBuf[16])
                | (UInt32(recvBuf[17]) << 8)
                | (UInt32(recvBuf[18]) << 16)
                | (UInt32(recvBuf[19]) << 24)

            guard 24 + payloadLen <= n else { continue }

            if fid != currentFid {
                currentFid = fid
                chunks.removeAll(keepingCapacity: true)
                currentAccel = (
                    unpackSigned10(accelRaw),
                    unpackSigned10(accelRaw >> 10),
                    unpackSigned10(accelRaw >> 20)
                )
            }

            chunks[chunkIdx] = Data(recvBuf[24..<(24 + payloadLen)])

            if flags == 0x02 {
                let expectedChunks = chunkIdx + 1
                if chunks.count == expectedChunks {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    var jpeg = Data()
                    jpeg.reserveCapacity(expectedChunks * 1436)
                    for i in 0..<expectedChunks {
                        if let part = chunks[i] {
                            jpeg.append(part)
                        }
                    }
                    if jpeg.count >= 4 && jpeg[0] == 0xFF && jpeg[1] == 0xD8,
                       let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                       let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                        let decodeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                        fpsCount += 1
                        let elapsed = now - fpsStart
                        if elapsed >= 1.0 {
                            currentFps = Double(fpsCount) / elapsed
                            fpsCount = 0
                            fpsStart = now
                        }
                        let (ax, ay, _) = currentAccel
                        let rollDeg = (ax != 0 || ay != 0) ? atan2(Double(ay), Double(ax)) * 180.0 / .pi : 0.0
                        let res = FrameResult(
                            image: cgImg,
                            rollDeg: rollDeg,
                            accel: currentAccel,
                            fps: currentFps,
                            decodeMs: decodeMs
                        )
                        DispatchQueue.main.async {
                            self.onFrame(res)
                        }
                    }
                }
                chunks.removeAll(keepingCapacity: true)
                currentFid = -1
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var view: CameraView!
    var receiver: UDPReceiver!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let rect = NSRect(x: 0, y: 0, width: 960, height: 720)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Mimikaki Native (Ultra-Low-Latency)"
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()

        view = CameraView(frame: rect)
        window.contentView = view
        window.makeFirstResponder(view)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        receiver = UDPReceiver { [weak self] frame in
            self?.view.update(frame: frame)
        }
        receiver.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        receiver?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
