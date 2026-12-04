import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Decoded video frame and accelerometer telemetry from an AIR-Look / AIR-ES (UDP 8032) ear camera.
public struct EarCameraFrame: @unchecked Sendable {
    public let image: CGImage
    public let rollDeg: Double
    public let accel: (x: Int, y: Int, z: Int)
    public let fps: Double
    public let decodeMs: Double
    public let droppedFrames: Int
}

/// Pure Swift (Foundation + CoreGraphics + ImageIO + Darwin) UDP 8032 receiver.
/// Works identically on tvOS, iOS, and macOS.
public final class EarCameraReceiver: @unchecked Sendable {
    public static let defaultIP = "192.168.0.10"
    public static let defaultPort: UInt16 = 8032

    private static let startPacket: [UInt8] = [
        0x99, 0x99, 0x01, 0x00,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    ]

    private let cameraIP: String
    private let cameraPort: UInt16
    private let onFrame: @Sendable (EarCameraFrame) -> Void
    private let onConnectionChange: @Sendable (Bool) -> Void

    private let lock = NSLock()
    private var running = false

    public init(
        cameraIP: String = EarCameraReceiver.defaultIP,
        cameraPort: UInt16 = EarCameraReceiver.defaultPort,
        onFrame: @escaping @Sendable (EarCameraFrame) -> Void,
        onConnectionChange: @escaping @Sendable (Bool) -> Void
    ) {
        self.cameraIP = cameraIP
        self.cameraPort = cameraPort
        self.onFrame = onFrame
        self.onConnectionChange = onConnectionChange
    }

    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.receiveLoop()
        }
    }

    public func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    private func isRunning() -> Bool {
        lock.lock()
        let v = running
        lock.unlock()
        return v
    }

    @inline(__always)
    private static func unpackSigned10(_ v: UInt32) -> Int {
        let x = Int(v & 0x3FF)
        return x >= 512 ? x - 1024 : x
    }

    private func receiveLoop() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }

        // Keep UDP receive buffer compact (128KB) to avoid queueing stale frames
        var rcvBuf: Int32 = 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = cameraPort.bigEndian
        inet_pton(AF_INET, cameraIP, &addr.sin_addr)

        var recvBuf = [UInt8](repeating: 0, count: 4096)
        var currentFid: Int = -1
        var chunks: [Int: Data] = [:]
        var currentAccel = (x: 0, y: 0, z: 0)

        var lastKeepalive: Double = 0
        var lastFrameTime: Double = 0
        var isConnected = false

        var fpsStart = CFAbsoluteTimeGetCurrent()
        var fpsCount = 0
        var currentFps = 0.0
        var droppedFrames = 0

        let decodeOptions: CFDictionary = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary

        while isRunning() {
            let now = CFAbsoluteTimeGetCurrent()
            let keepaliveInterval = isConnected ? 2.0 : 1.0
            if now - lastKeepalive >= keepaliveInterval {
                _ = Self.startPacket.withUnsafeBytes { ptr in
                    withUnsafePointer(to: &addr) { aPtr in
                        aPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            sendto(
                                fd,
                                ptr.baseAddress,
                                ptr.count,
                                0,
                                sa,
                                socklen_t(MemoryLayout<sockaddr_in>.size)
                            )
                        }
                    }
                }
                lastKeepalive = now
            }

            if isConnected && (now - lastFrameTime > 2.5) {
                isConnected = false
                onConnectionChange(false)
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
                if currentFid != -1 && !chunks.isEmpty {
                    droppedFrames += 1
                }
                currentFid = fid
                chunks.removeAll(keepingCapacity: true)
                currentAccel = (
                    x: Self.unpackSigned10(accelRaw),
                    y: Self.unpackSigned10(accelRaw >> 10),
                    z: Self.unpackSigned10(accelRaw >> 20)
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
                       let cgImg = CGImageSourceCreateImageAtIndex(src, 0, decodeOptions) {
                        let decodeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                        lastFrameTime = now
                        if !isConnected {
                            isConnected = true
                            onConnectionChange(true)
                        }

                        fpsCount += 1
                        let elapsed = now - fpsStart
                        if elapsed >= 1.0 {
                            currentFps = Double(fpsCount) / elapsed
                            fpsCount = 0
                            fpsStart = now
                        }

                        let rollDeg = (currentAccel.x != 0 || currentAccel.y != 0)
                            ? atan2(Double(currentAccel.y), Double(currentAccel.x)) * 180.0 / .pi
                            : 0.0

                        let frame = EarCameraFrame(
                            image: cgImg,
                            rollDeg: rollDeg,
                            accel: currentAccel,
                            fps: currentFps,
                            decodeMs: decodeMs,
                            droppedFrames: droppedFrames
                        )
                        onFrame(frame)
                    }
                } else {
                    droppedFrames += 1
                }
                chunks.removeAll(keepingCapacity: true)
                currentFid = -1
            }
        }
    }
}
