#!/usr/bin/env python3
"""
AIR-Look / AIR-ES (UDP 8032) Wi-Fi Ear Camera Viewer (Ultra-Low-Latency WebSocket + Canvas)
Zero external dependencies (Python 3 standard library only).
Works on macOS, Windows, and Linux.

Usage:
    python3 mimikaki_viewer.py [--camera-ip 192.168.0.10] [--camera-port 8032] [--host 0.0.0.0] [--http-port 8080]
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import math
import socket
import struct
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

START_PACKET = bytes.fromhex("99990100" + "00" * 20)
HEADER_FMT = "<BBBBIIHHII"
HEADER_SIZE = struct.calcsize(HEADER_FMT)  # 24 bytes
WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
WS_FRAME_HDR_FMT = "<ffhhhH"  # roll_deg, fps, ax, ay, az, flags (16 bytes)


def unpack_signed_10bit(val: int) -> int:
    val &= 0x3FF
    return val - 1024 if val >= 512 else val


def decode_accel(raw: int) -> tuple[int, int, int]:
    x = unpack_signed_10bit(raw)
    y = unpack_signed_10bit(raw >> 10)
    z = unpack_signed_10bit(raw >> 20)
    return x, y, z


def detect_lan_ip() -> str | None:
    """Best-effort detection of the primary LAN IPv4 address."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.1)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return None


def ws_send_binary(sock: socket.socket, payload: bytes) -> None:
    length = len(payload)
    if length < 126:
        header = struct.pack("!BB", 0x82, length)
    elif length < 65536:
        header = struct.pack("!BBH", 0x82, 126, length)
    else:
        header = struct.pack("!BBQ", 0x82, 127, length)
    sock.sendall(header + payload)


def ws_recv_frame(sock: socket.socket) -> tuple[int, bytes] | None:
    """Read a single WebSocket frame (client->server masked). Returns (opcode, payload) or None on EOF."""
    def recv_exact(n: int) -> bytes | None:
        buf = bytearray()
        while len(buf) < n:
            chunk = sock.recv(n - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    hdr = recv_exact(2)
    if hdr is None:
        return None
    b0, b1 = hdr[0], hdr[1]
    opcode = b0 & 0x0F
    masked = (b1 & 0x80) != 0
    length = b1 & 0x7F
    if length == 126:
        ext = recv_exact(2)
        if ext is None:
            return None
        length = struct.unpack("!H", ext)[0]
    elif length == 127:
        ext = recv_exact(8)
        if ext is None:
            return None
        length = struct.unpack("!Q", ext)[0]

    mask_key = recv_exact(4) if masked else None
    if masked and mask_key is None:
        return None

    payload = recv_exact(length) if length > 0 else b""
    if payload is None:
        return None
    if masked and mask_key is not None:
        payload = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))
    return opcode, payload


class CameraState:
    def __init__(self) -> None:
        self.cond = threading.Condition()
        self.latest_jpeg: bytes = b""
        self.frame_seq: int = 0
        self.accel: tuple[int, int, int] = (0, 0, 0)
        self.roll_deg: float = 0.0
        self.fps: float = 0.0
        self.connected: bool = False
        self.last_frame_time: float = 0.0
        self.frames_total: int = 0
        self.frames_dropped: int = 0

    def update_frame(self, jpeg: bytes, accel: tuple[int, int, int], fps: float) -> None:
        ax, ay, az = accel
        roll_deg = math.degrees(math.atan2(ay, ax)) if (ax != 0 or ay != 0) else 0.0
        with self.cond:
            self.latest_jpeg = jpeg
            self.frame_seq += 1
            self.accel = accel
            self.roll_deg = roll_deg
            self.fps = fps
            self.connected = True
            self.last_frame_time = time.monotonic()
            self.frames_total += 1
            self.cond.notify_all()

    def mark_disconnected(self) -> None:
        with self.cond:
            if self.connected:
                self.connected = False
                self.fps = 0.0
                self.cond.notify_all()


class EarCameraReceiver(threading.Thread):
    def __init__(self, camera_ip: str, camera_port: int, state: CameraState) -> None:
        super().__init__(daemon=True)
        self.target = (camera_ip, camera_port)
        self.state = state
        self.stop_event = threading.Event()

    def run(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        # Keep UDP receive buffer compact (128KB) to avoid queueing stale frames
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 128 * 1024)
        sock.settimeout(0.5)

        current_fid = -1
        chunks: dict[int, bytes] = {}
        current_accel = (0, 0, 0)

        last_keepalive = 0.0
        fps_window_start = time.monotonic()
        fps_frame_count = 0
        current_fps = 0.0

        while not self.stop_event.is_set():
            now = time.monotonic()
            interval = 2.0 if self.state.connected else 1.0
            if now - last_keepalive >= interval:
                try:
                    sock.sendto(START_PACKET, self.target)
                except OSError:
                    pass
                last_keepalive = now

            if self.state.connected and (now - self.state.last_frame_time > 2.5):
                self.state.mark_disconnected()

            try:
                data, _ = sock.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                time.sleep(0.2)
                continue

            if len(data) <= HEADER_SIZE:
                continue

            (
                magic,
                flags,
                _b2,
                fid,
                _frame_len,
                _u8,
                chunk_idx,
                payload_len,
                accel_raw,
                _u20,
            ) = struct.unpack_from(HEADER_FMT, data, 0)

            if magic != 0x66:
                continue

            payload = data[HEADER_SIZE : HEADER_SIZE + payload_len]

            if fid != current_fid:
                if current_fid != -1 and chunks:
                    self.state.frames_dropped += 1
                current_fid = fid
                chunks = {}
                current_accel = decode_accel(accel_raw)

            chunks[chunk_idx] = payload

            if flags == 0x02:
                max_idx = chunk_idx
                if len(chunks) == max_idx + 1:
                    frame = b"".join(chunks[i] for i in range(max_idx + 1))
                    if len(frame) >= 4 and frame[:2] == b"\xff\xd8":
                        eoi = frame.rfind(b"\xff\xd9")
                        if eoi != -1:
                            frame = frame[: eoi + 2]
                        fps_frame_count += 1
                        elapsed = now - fps_window_start
                        if elapsed >= 1.0:
                            current_fps = fps_frame_count / elapsed
                            fps_frame_count = 0
                            fps_window_start = now
                        self.state.update_frame(frame, current_accel, current_fps)
                else:
                    self.state.frames_dropped += 1
                chunks = {}
                current_fid = -1

        sock.close()


HTML_PAGE = """<!DOCTYPE html>
<html lang="ja">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Earwax 4K — Low-Latency Ear Camera Viewer</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%;
    height: 100%;
    background: #000;
    color: #eee;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    overflow: hidden;
    user-select: none;
  }
  #canvas {
    position: fixed;
    inset: 0;
    width: 100vw;
    height: 100vh;
    display: block;
    background: #000;
  }
  #status-badge {
    position: fixed;
    top: 16px;
    left: 16px;
    padding: 6px 12px;
    border-radius: 999px;
    background: rgba(0, 0, 0, 0.65);
    backdrop-filter: blur(8px);
    font-size: 13px;
    display: flex;
    align-items: center;
    gap: 8px;
    transition: opacity 0.3s ease;
    z-index: 10;
  }
  .dot {
    width: 9px;
    height: 9px;
    border-radius: 50%;
    background: #ef4444;
  }
  .dot.ok { background: #22c55e; }
  #controls {
    position: fixed;
    bottom: 20px;
    left: 50%;
    transform: translateX(-50%);
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: 8px;
    padding: 10px 14px;
    border-radius: 14px;
    background: rgba(20, 20, 24, 0.78);
    backdrop-filter: blur(10px);
    border: 1px solid rgba(255, 255, 255, 0.12);
    transition: opacity 0.3s ease;
    z-index: 10;
  }
  body.idle #controls, body.idle #status-badge {
    opacity: 0;
    pointer-events: none;
  }
  button {
    appearance: none;
    border: 1px solid rgba(255, 255, 255, 0.18);
    background: rgba(255, 255, 255, 0.08);
    color: #f3f4f6;
    padding: 8px 12px;
    border-radius: 8px;
    font-size: 13px;
    cursor: pointer;
    white-space: nowrap;
  }
  button:hover { background: rgba(255, 255, 255, 0.18); }
  button.active {
    background: #2563eb;
    border-color: #3b82f6;
  }
  .sep {
    width: 1px;
    background: rgba(255, 255, 255, 0.15);
    margin: 2px 2px;
  }
</style>
</head>
<body>
  <canvas id="canvas"></canvas>

  <div id="status-badge">
    <span class="dot" id="dot"></span>
    <span id="status-text">接続待機中...</span>
  </div>

  <div id="controls">
    <button id="btn-full" title="全画面 (F)">全画面 [F]</button>
    <div class="sep"></div>
    <button id="btn-auto" title="加速度センサー自動回転 (A)">自動回転: OFF [A]</button>
    <button id="btn-rot-l" title="左90度回転 (Q)">↺ 90°</button>
    <button id="btn-rot-r" title="右90度回転 (E)">↻ 90°</button>
    <button id="btn-mirror" title="左右反転 (M)">鏡像: OFF [M]</button>
    <div class="sep"></div>
    <button id="btn-zoom-out" title="縮小 (-)">−</button>
    <button id="btn-zoom-reset" title="倍率リセット (0)">1.0x</button>
    <button id="btn-zoom-in" title="拡大 (+)">＋</button>
    <div class="sep"></div>
    <button id="btn-snap" title="静止画保存 (S)">撮影 [S]</button>
  </div>

<script>
  const canvas = document.getElementById("canvas");
  const ctx = canvas.getContext("2d", { alpha: false, desynchronized: true });
  const dot = document.getElementById("dot");
  const statusText = document.getElementById("status-text");
  const btnAuto = document.getElementById("btn-auto");
  const btnMirror = document.getElementById("btn-mirror");
  const btnZoomReset = document.getElementById("btn-zoom-reset");

  let autoRotate = false;
  let manualDeg = 0;
  let sensorDeg = 0;
  let mirror = false;
  let zoom = 1.0;
  let lastBitmap = null;

  function resizeCanvas() {
    const dpr = window.devicePixelRatio || 1;
    canvas.width = Math.floor(window.innerWidth * dpr);
    canvas.height = Math.floor(window.innerHeight * dpr);
    if (lastBitmap) renderBitmap(lastBitmap);
  }
  window.addEventListener("resize", resizeCanvas);
  resizeCanvas();

  function renderBitmap(bmp) {
    const cw = canvas.width;
    const ch = canvas.height;
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.fillStyle = "#000";
    ctx.fillRect(0, 0, cw, ch);

    const deg = manualDeg + (autoRotate ? sensorDeg : 0);
    const rad = deg * Math.PI / 180;

    // Fit image inside viewport (contain)
    const scaleFit = Math.min(cw / bmp.width, ch / bmp.height) * zoom;
    ctx.translate(cw / 2, ch / 2);
    ctx.rotate(rad);
    ctx.scale(mirror ? -scaleFit : scaleFit, scaleFit);
    ctx.drawImage(bmp, -bmp.width / 2, -bmp.height / 2);
  }

  function updateUI() {
    btnZoomReset.textContent = `${zoom.toFixed(1)}x`;
    if (lastBitmap) renderBitmap(lastBitmap);
  }

  function toggleFullscreen() {
    if (!document.fullscreenElement) {
      document.documentElement.requestFullscreen().catch(() => {});
    } else {
      document.exitFullscreen().catch(() => {});
    }
  }

  function toggleAuto() {
    autoRotate = !autoRotate;
    btnAuto.classList.toggle("active", autoRotate);
    btnAuto.textContent = `自動回転: ${autoRotate ? "ON" : "OFF"} [A]`;
    updateUI();
  }

  function toggleMirror() {
    mirror = !mirror;
    btnMirror.classList.toggle("active", mirror);
    btnMirror.textContent = `鏡像: ${mirror ? "ON" : "OFF"} [M]`;
    updateUI();
  }

  function takeSnapshot() {
    const a = document.createElement("a");
    a.href = canvas.toDataURL("image/png");
    a.download = `mimikaki_${new Date().toISOString().replace(/[:.]/g, "-")}.png`;
    a.click();
  }

  document.getElementById("btn-full").onclick = toggleFullscreen;
  canvas.ondblclick = toggleFullscreen;
  btnAuto.onclick = toggleAuto;
  document.getElementById("btn-rot-l").onclick = () => { manualDeg = (manualDeg - 90) % 360; updateUI(); };
  document.getElementById("btn-rot-r").onclick = () => { manualDeg = (manualDeg + 90) % 360; updateUI(); };
  btnMirror.onclick = toggleMirror;
  document.getElementById("btn-zoom-in").onclick = () => { zoom = Math.min(4.0, zoom + 0.25); updateUI(); };
  document.getElementById("btn-zoom-out").onclick = () => { zoom = Math.max(0.5, zoom - 0.25); updateUI(); };
  btnZoomReset.onclick = () => { zoom = 1.0; updateUI(); };
  document.getElementById("btn-snap").onclick = takeSnapshot;

  window.addEventListener("keydown", (e) => {
    if (e.key === "f" || e.key === "F") toggleFullscreen();
    else if (e.key === "a" || e.key === "A") toggleAuto();
    else if (e.key === "m" || e.key === "M") toggleMirror();
    else if (e.key === "q" || e.key === "Q") { manualDeg = (manualDeg - 90) % 360; updateUI(); }
    else if (e.key === "e" || e.key === "E") { manualDeg = (manualDeg + 90) % 360; updateUI(); }
    else if (e.key === "+" || e.key === "=") { zoom = Math.min(4.0, zoom + 0.25); updateUI(); }
    else if (e.key === "-") { zoom = Math.max(0.5, zoom - 0.25); updateUI(); }
    else if (e.key === "0") { zoom = 1.0; updateUI(); }
    else if (e.key === "s" || e.key === "S") takeSnapshot();
  });

  // Auto-hide UI after 3s of inactivity
  let idleTimer = null;
  function resetIdle() {
    document.body.classList.remove("idle");
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => document.body.classList.add("idle"), 3000);
  }
  window.addEventListener("mousemove", resetIdle);
  window.addEventListener("keydown", resetIdle);
  resetIdle();

  // Ultra-low-latency WebSocket loop (strict latest-frame ACK pacing)
  const ackBuf = new Uint8Array([1]);
  let ws = null;

  function connectWS() {
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    ws = new WebSocket(`${proto}//${location.host}/ws`);
    ws.binaryType = "arraybuffer";

    ws.onopen = () => {
      statusText.textContent = "カメラ待機中...";
      ws.send(ackBuf);
    };

    ws.onmessage = async (ev) => {
      const t0 = performance.now();
      const buf = ev.data;
      if (buf.byteLength < 16) {
        if (ws.readyState === WebSocket.OPEN) ws.send(ackBuf);
        return;
      }
      const view = new DataView(buf);
      const rollDeg = view.getFloat32(0, true);
      const fps = view.getFloat32(4, true);
      const ax = view.getInt16(8, true);
      const ay = view.getInt16(10, true);
      const az = view.getInt16(12, true);
      const flags = view.getUint16(14, true);
      const connected = (flags & 1) !== 0;

      dot.classList.toggle("ok", connected);
      sensorDeg = -rollDeg;

      if (connected && buf.byteLength > 16) {
        const blob = new Blob([new Uint8Array(buf, 16)], { type: "image/jpeg" });
        try {
          const bmp = await createImageBitmap(blob);
          renderBitmap(bmp);
          if (lastBitmap) lastBitmap.close();
          lastBitmap = bmp;
          const dt = performance.now() - t0;
          statusText.textContent = `WS低遅延 | ${fps.toFixed(1)} fps | decode ${dt.toFixed(1)}ms | 傾き ${rollDeg.toFixed(0)}° (${ax},${ay},${az})`;
        } catch (_) {
          // Ignore malformed frame
        }
      } else {
        statusText.textContent = "カメラ待機中 (耳かきWi-Fiを確認してください)";
      }

      if (ws.readyState === WebSocket.OPEN) {
        ws.send(ackBuf);
      }
    };

    ws.onclose = () => {
      dot.classList.remove("ok");
      statusText.textContent = "再接続中...";
      setTimeout(connectWS, 1000);
    };
  }

  connectWS();
</script>
</body>
</html>
"""


def make_handler(state: CameraState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:
            pass

        def setup(self) -> None:
            super().setup()
            try:
                self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass

        def handle_websocket(self) -> None:
            key = self.headers.get("Sec-WebSocket-Key")
            if not key:
                self.send_error(HTTPStatus.BAD_REQUEST)
                return

            accept = base64.b64encode(
                hashlib.sha1((key.strip() + WS_MAGIC).encode("ascii")).digest()
            ).decode("ascii")

            response = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            )
            self.connection.sendall(response.encode("ascii"))
            self.connection.settimeout(5.0)

            last_seq = -1
            try:
                while True:
                    # Wait for client ACK before sending the newest frame (zero queue buildup)
                    msg = ws_recv_frame(self.connection)
                    if msg is None:
                        return
                    opcode, _ = msg
                    if opcode == 0x8:  # Close
                        return
                    if opcode == 0x9:  # Ping -> Pong
                        self.connection.sendall(b"\x8a\x00")
                        continue

                    with state.cond:
                        state.cond.wait_for(
                            lambda: state.frame_seq != last_seq,
                            timeout=0.5,
                        )
                        seq = state.frame_seq
                        connected = state.connected
                        jpeg = state.latest_jpeg if (connected and seq != last_seq) else b""
                        roll_deg = state.roll_deg
                        fps = state.fps
                        ax, ay, az = state.accel
                        last_seq = seq

                    flags = 1 if connected else 0
                    hdr = struct.pack(WS_FRAME_HDR_FMT, roll_deg, fps, ax, ay, az, flags)
                    ws_send_binary(self.connection, hdr + jpeg)
            except (BrokenPipeError, ConnectionResetError, socket.timeout, OSError):
                return

        def do_GET(self) -> None:
            if self.path == "/ws" and self.headers.get("Upgrade", "").lower() == "websocket":
                self.handle_websocket()
                self.close_connection = True
                return

            if self.path == "/" or self.path.startswith("/?"):
                body = HTML_PAGE.encode("utf-8")
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if self.path == "/stream.mjpg":
                self.send_response(HTTPStatus.OK)
                self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
                self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                self.end_headers()
                last_seq = -1
                try:
                    while True:
                        with state.cond:
                            state.cond.wait_for(lambda: state.frame_seq != last_seq, timeout=1.0)
                            if state.frame_seq == last_seq or not state.latest_jpeg:
                                continue
                            frame = state.latest_jpeg
                            last_seq = state.frame_seq
                        part = (
                            b"--frame\r\n"
                            b"Content-Type: image/jpeg\r\n"
                            + f"Content-Length: {len(frame)}\r\n\r\n".encode("ascii")
                            + frame
                            + b"\r\n"
                        )
                        self.wfile.write(part)
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    return

            if self.path == "/telemetry":
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                try:
                    while True:
                        payload = json.dumps(
                            {
                                "connected": state.connected,
                                "fps": state.fps,
                                "accel": list(state.accel),
                                "roll_deg": state.roll_deg,
                                "frames_total": state.frames_total,
                                "frames_dropped": state.frames_dropped,
                            }
                        )
                        self.wfile.write(f"data: {payload}\n\n".encode("utf-8"))
                        self.wfile.flush()
                        time.sleep(0.1)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    return

            self.send_error(HTTPStatus.NOT_FOUND)

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser(description="AIR-Look / AIR-ES Wi-Fi Ear Camera Viewer")
    parser.add_argument("--camera-ip", default="192.168.0.10", help="Camera IP (default: 192.168.0.10)")
    parser.add_argument("--camera-port", type=int, default=8032, help="Camera UDP port (default: 8032)")
    parser.add_argument("--host", default="0.0.0.0", help="HTTP bind address (default: 0.0.0.0)")
    parser.add_argument("--http-port", type=int, default=8080, help="HTTP port (default: 8080)")
    args = parser.parse_args()

    state = CameraState()
    receiver = EarCameraReceiver(args.camera_ip, args.camera_port, state)
    receiver.start()

    server = ThreadingHTTPServer((args.host, args.http_port), make_handler(state))
    lan_ip = detect_lan_ip()
    print(f"Camera target : udp://{args.camera_ip}:{args.camera_port}")
    print(f"Local URL     : http://127.0.0.1:{args.http_port}/")
    if lan_ip and args.host in ("0.0.0.0", "::"):
        print(f"LAN URL       : http://{lan_ip}:{args.http_port}/")
        print(f"MJPEG (VLC)   : http://{lan_ip}:{args.http_port}/stream.mjpg")
    else:
        print(f"MJPEG (VLC)   : http://{args.host}:{args.http_port}/stream.mjpg")
    print("Press Ctrl+C to stop.")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping...")
    finally:
        receiver.stop_event.set()
        server.server_close()


if __name__ == "__main__":
    main()
