#!/usr/bin/env python3
"""
AIR-Look / AIR-ES (UDP 8032) Wi-Fi Ear Camera Viewer
Zero external dependencies (Python 3 standard library only).
Works on macOS, Windows, and Linux.

Usage:
    python3 mimikaki_viewer.py [--camera-ip 192.168.0.10] [--camera-port 8032] [--http-port 8080]
"""

import argparse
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


def unpack_signed_10bit(val: int) -> int:
    val &= 0x3FF
    return val - 1024 if val >= 512 else val


def decode_accel(raw: int) -> tuple[int, int, int]:
    x = unpack_signed_10bit(raw)
    y = unpack_signed_10bit(raw >> 10)
    z = unpack_signed_10bit(raw >> 20)
    return x, y, z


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
        # Compute roll angle in degrees from the two axes perpendicular to camera barrel
        # Default atan2(ay, ax); user can offset/invert in UI if needed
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
            self.connected = False
            self.fps = 0.0


class EarCameraReceiver(threading.Thread):
    def __init__(self, camera_ip: str, camera_port: int, state: CameraState) -> None:
        super().__init__(daemon=True)
        self.target = (camera_ip, camera_port)
        self.state = state
        self.stop_event = threading.Event()

    def run(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024 * 1024)
        sock.settimeout(0.5)

        current_fid = -1
        expected_len = 0
        chunks: dict[int, bytes] = {}
        current_accel = (0, 0, 0)

        last_keepalive = 0.0
        fps_window_start = time.monotonic()
        fps_frame_count = 0
        current_fps = 0.0

        while not self.stop_event.is_set():
            now = time.monotonic()
            # Send start/keepalive packet every 1.0s when disconnected, or every 2.0s while streaming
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
                frame_len,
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
                expected_len = frame_len
                chunks = {}
                current_accel = decode_accel(accel_raw)

            chunks[chunk_idx] = payload

            # flags == 0x02 indicates the final chunk of a frame
            if flags == 0x02:
                max_idx = chunk_idx
                if len(chunks) == max_idx + 1:
                    frame = b"".join(chunks[i] for i in range(max_idx + 1))
                    if len(frame) >= 4 and frame[:2] == b"\xff\xd8":
                        # Trim trailing padding after EOI if present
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
<title>Mimikaki Viewer</title>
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
  #stage {
    position: fixed;
    inset: 0;
    display: flex;
    align-items: center;
    justify-content: center;
    overflow: hidden;
  }
  #video {
    max-width: 100vw;
    max-height: 100vh;
    width: auto;
    height: auto;
    object-fit: contain;
    transform-origin: center center;
    transition: transform 0.06s linear;
    background: #111;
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
  <div id="stage">
    <img id="video" src="/stream.mjpg" alt="Camera Stream">
  </div>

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
  const video = document.getElementById("video");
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

  function applyTransform() {
    const deg = manualDeg + (autoRotate ? sensorDeg : 0);
    const sx = mirror ? -zoom : zoom;
    const sy = zoom;
    video.style.transform = `scale(${sx}, ${sy}) rotate(${deg.toFixed(1)}deg)`;
    btnZoomReset.textContent = `${zoom.toFixed(1)}x`;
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
    applyTransform();
  }

  function toggleMirror() {
    mirror = !mirror;
    btnMirror.classList.toggle("active", mirror);
    btnMirror.textContent = `鏡像: ${mirror ? "ON" : "OFF"} [M]`;
    applyTransform();
  }

  function takeSnapshot() {
    if (!video.naturalWidth) return;
    const c = document.createElement("canvas");
    c.width = video.naturalWidth;
    c.height = video.naturalHeight;
    const ctx = c.getContext("2d");
    ctx.translate(c.width / 2, c.height / 2);
    const deg = manualDeg + (autoRotate ? sensorDeg : 0);
    ctx.rotate(deg * Math.PI / 180);
    if (mirror) ctx.scale(-1, 1);
    ctx.drawImage(video, -c.width / 2, -c.height / 2);
    const a = document.createElement("a");
    a.href = c.toDataURL("image/png");
    a.download = `mimikaki_${new Date().toISOString().replace(/[:.]/g, "-")}.png`;
    a.click();
  }

  document.getElementById("btn-full").onclick = toggleFullscreen;
  document.getElementById("stage").ondblclick = toggleFullscreen;
  btnAuto.onclick = toggleAuto;
  document.getElementById("btn-rot-l").onclick = () => { manualDeg = (manualDeg - 90) % 360; applyTransform(); };
  document.getElementById("btn-rot-r").onclick = () => { manualDeg = (manualDeg + 90) % 360; applyTransform(); };
  btnMirror.onclick = toggleMirror;
  document.getElementById("btn-zoom-in").onclick = () => { zoom = Math.min(4.0, zoom + 0.25); applyTransform(); };
  document.getElementById("btn-zoom-out").onclick = () => { zoom = Math.max(0.5, zoom - 0.25); applyTransform(); };
  btnZoomReset.onclick = () => { zoom = 1.0; applyTransform(); };
  document.getElementById("btn-snap").onclick = takeSnapshot;

  window.addEventListener("keydown", (e) => {
    if (e.key === "f" || e.key === "F") toggleFullscreen();
    else if (e.key === "a" || e.key === "A") toggleAuto();
    else if (e.key === "m" || e.key === "M") toggleMirror();
    else if (e.key === "q" || e.key === "Q") { manualDeg = (manualDeg - 90) % 360; applyTransform(); }
    else if (e.key === "e" || e.key === "E") { manualDeg = (manualDeg + 90) % 360; applyTransform(); }
    else if (e.key === "+" || e.key === "=") { zoom = Math.min(4.0, zoom + 0.25); applyTransform(); }
    else if (e.key === "-") { zoom = Math.max(0.5, zoom - 0.25); applyTransform(); }
    else if (e.key === "0") { zoom = 1.0; applyTransform(); }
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

  // Telemetry polling via SSE
  const es = new EventSource("/telemetry");
  es.onmessage = (ev) => {
    const d = JSON.parse(ev.data);
    dot.classList.toggle("ok", d.connected);
    if (d.connected) {
      statusText.textContent = `接続中 | ${d.fps.toFixed(1)} fps | 傾き ${d.roll_deg.toFixed(0)}° (x:${d.accel[0]} y:${d.accel[1]} z:${d.accel[2]})`;
      sensorDeg = -d.roll_deg;
      if (autoRotate) applyTransform();
    } else {
      statusText.textContent = "カメラ待機中 (耳かきWi-Fiを確認してください)";
    }
  };
</script>
</body>
</html>
"""


def make_handler(state: CameraState):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:
            pass

        def do_GET(self) -> None:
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
    parser.add_argument("--host", default="127.0.0.1", help="HTTP bind address (default: 127.0.0.1)")
    parser.add_argument("--http-port", type=int, default=8080, help="HTTP port (default: 8080)")
    args = parser.parse_args()

    state = CameraState()
    receiver = EarCameraReceiver(args.camera_ip, args.camera_port, state)
    receiver.start()

    server = ThreadingHTTPServer((args.host, args.http_port), make_handler(state))
    print(f"Camera target : udp://{args.camera_ip}:{args.camera_port}")
    print(f"Viewer URL    : http://{args.host}:{args.http_port}/")
    print(f"MJPEG Stream  : http://{args.host}:{args.http_port}/stream.mjpg")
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
