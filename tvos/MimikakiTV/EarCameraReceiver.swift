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

private struct RawFramePacket {
    let jpeg: Data
    let accel: (x: Int, y: Int, z: Int)
    let droppedFrames: Int
}

/// Pure Swift (Foundation + CoreGraphics + ImageIO + Darwin) UDP 8032 receiver.
/// Uses separate receive and decode queues + out-of-order chunk reassembly to minimize drops.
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

    private let stateLock = NSLock()
    private var running = false

    // Single-slot latest-frame handoff from UDP receive thread -> JPEG decode thread
    private let handoffLock = NSLock()
    private var pendingRaw: RawFramePacket?
    private var decodeScheduled = false
    private let decodeQueue = DispatchQueue(label: "com.kirimomi.mimikaki.decode", qos: .userInteractive)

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
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        running = true
        stateLock.unlock()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.receiveLoop()
        }
    }

    public func stop() {
        stateLock.lock()
        running = false
        stateLock.unlock()
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        let v = running
        stateLock.unlock()
        return v
    }

    @inline(__always)
    private static func unpackSigned10(_ v: UInt32) -> Int {
        let x = Int(v & 0x3FF)
        return x >= 512 ? x - 1024 : x
    }

    private func enqueueForDecode(_ raw: RawFramePacket) {
        handoffLock.lock()
        // Always overwrite with the newest complete JPEG frame so decode never builds latency
        pendingRaw = raw
        let shouldSchedule = !decodeScheduled
        if shouldSchedule {
            decodeScheduled = true
        }
        handoffLock.unlock()

        if shouldSchedule {
            decodeQueue.async { [weak self] in
                self?.drainDecode()
            }
        }
    }

    private var fpsStart = CFAbsoluteTimeGetCurrent()
    private var fpsCount = 0
    private var currentFps = 0.0

    private static let decodeOptions: CFDictionary = [
        kCGImageSourceShouldCache: true,
        kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary

    private func drainDecode() {
        while true {
            handoffLock.lock()
            guard let raw = pendingRaw else {
                decodeScheduled = false
                handoffLock.unlock()
                return
            }
            pendingRaw = nil
            handoffLock.unlock()

            let t0 = CFAbsoluteTimeGetCurrent()
            guard raw.jpeg.count >= 4,
                  raw.jpeg[0] == 0xFF,
                  raw.jpeg[1] == 0xD8,
                  let src = CGImageSourceCreateWithData(raw.jpeg as CFData, nil),
                  let cgImg = CGImageSourceCreateImageAtIndex(src, 0, Self.decodeOptions) else {
                continue
            }
            let decodeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

            let now = CFAbsoluteTimeGetCurrent()
            fpsCount += 1
            let elapsed = now - fpsStart
            if elapsed >= 1.0 {
                currentFps = Double(fpsCount) / elapsed
                fpsCount = 0
                fpsStart = now
            }

            let rollDeg = (raw.accel.x != 0 || raw.accel.y != 0)
                ? atan2(Double(raw.accel.y), Double(raw.accel.x)) * 180.0 / .pi
                : 0.0

            let frame = EarCameraFrame(
                image: cgImg,
                rollDeg: rollDeg,
                accel: raw.accel,
                fps: currentFps,
                decodeMs: decodeMs,
                droppedFrames: raw.droppedFrames
            )
            onFrame(frame)
        }
    }

    private func openSocket() -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return -1 }

        // Generous 512KB UDP socket buffer so bursts never drop in the kernel
        var rcvBuf: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func receiveLoop() {
        var fd = openSocket()
        defer {
            if fd >= 0 { close(fd) }
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = cameraPort.bigEndian
        inet_pton(AF_INET, cameraIP, &addr.sin_addr)

        var recvBuf = [UInt8](repeating: 0, count: 4096)
        var currentFid: Int = -1
        var expectedChunks: Int? = nil
        var chunks: [Int: Data] = [:]
        chunks.reserveCapacity(32)
        var currentAccel = (x: 0, y: 0, z: 0)

        var lastKeepalive: Double = 0
        var lastSocketReset: Double = CFAbsoluteTimeGetCurrent()
        var lastFrameTime: Double = 0
        var isConnected = false
        var droppedFrames = 0

        while isRunning() {
            let now = CFAbsoluteTimeGetCurrent()

            // When disconnected, recreate the UDP socket periodically so Wi-Fi SSID switches
            // or tvOS background socket reclamation never leave us stuck on a stale interface.
            if !isConnected && (fd < 0 || now - lastSocketReset >= 2.0) {
                if fd >= 0 { close(fd) }
                fd = openSocket()
                lastSocketReset = now
                lastKeepalive = 0
                if fd < 0 {
                    usleep(200_000)
                    continue
                }
            }

            let keepaliveInterval = isConnected ? 2.0 : 1.0
            if now - lastKeepalive >= keepaliveInterval {
                let sent = Self.startPacket.withUnsafeBytes { ptr in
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
                if sent < 0 {
                    close(fd)
                    fd = -1
                    lastSocketReset = 0
                    usleep(200_000)
                    continue
                }
                lastKeepalive = now
            }

            if isConnected && (now - lastFrameTime > 2.5) {
                isConnected = false
                onConnectionChange(false)
            }

            let n = recv(fd, &recvBuf, recvBuf.count, 0)
            if n < 0 {
                let err = errno
                if err != EAGAIN && err != EWOULDBLOCK && err != EINTR {
                    close(fd)
                    fd = -1
                    lastSocketReset = 0
                }
                continue
            }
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
                expectedChunks = nil
                chunks.removeAll(keepingCapacity: true)
                currentAccel = (
                    x: Self.unpackSigned10(accelRaw),
                    y: Self.unpackSigned10(accelRaw >> 10),
                    z: Self.unpackSigned10(accelRaw >> 20)
                )
            }

            chunks[chunkIdx] = Data(recvBuf[24..<(24 + payloadLen)])

            if flags == 0x02 {
                expectedChunks = chunkIdx + 1
            }

            // Complete the frame as soon as all chunks [0 ..< expected] have arrived (handles out-of-order UDP!)
            if let expected = expectedChunks, chunks.count == expected {
                var jpeg = Data()
                jpeg.reserveCapacity(expected * 1436)
                var complete = true
                for i in 0..<expected {
                    if let part = chunks[i] {
                        jpeg.append(part)
                    } else {
                        complete = false
                        break
                    }
                }
                if complete {
                    lastFrameTime = now
                    if !isConnected {
                        isConnected = true
                        onConnectionChange(true)
                    }
                    enqueueForDecode(
                        RawFramePacket(
                            jpeg: jpeg,
                            accel: currentAccel,
                            droppedFrames: droppedFrames
                        )
                    )
                } else {
                    droppedFrames += 1
                }
                chunks.removeAll(keepingCapacity: true)
                expectedChunks = nil
                currentFid = -1
            }
        }
    }
}
