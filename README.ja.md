# Earwax 4K (日本語ドキュメント)

> [English README](README.md)

Wi-Fi カメラ付き耳かき（iOS アプリ **AIR-Look** 対応・AIR-ES / Wifiview 系）の映像を、**Apple TV (tvOS)** の大画面や **macOS / Windows / Linux** で超低遅延表示するためのプロジェクトです。

![Earwax 4K on Apple TV](docs/screenshot-tvos.png)

---

## 収録コンポーネント

| コンポーネント | パス | 対応環境 | 特徴 |
| --- | --- | --- | --- |
| **Apple TV ネイティブアプリ** | [`tvos/`](tvos/) | tvOS 16+ (Apple TV 4K / HD) | PC 不要で UDP 8032 を直接受像、`CALayer` 直接描画、Siri Remote 操作、自動回転、GPU 明るさ補正（4 段階）、スクリーンセーバー防止、Wi-Fi 切替後の自動再接続 |
| **クロスプラットフォーム Web ビューア（実験用）** | [`experiments/mimikaki_viewer.py`](experiments/mimikaki_viewer.py) | macOS / Windows / Linux | 実験・プロトタイプ用。外部ライブラリ不要（Python 3 標準ライブラリのみ）、ACK 制御 WebSocket + Canvas による超低遅延表示、家 LAN 配信＆VLC/OBS 向け `/stream.mjpg` |
| **macOS ネイティブ版** | [`native/macos/MimikakiNative.swift`](native/macos/MimikakiNative.swift) | macOS | HTTP / ブラウザを通さない `UDP → CoreGraphics → CALayer` 直接描画 |

---

## 使い方

### 1. Apple TV (tvOS) ネイティブアプリ — *Earwax 4K*

詳細なセットアップ手順・ワイヤレスペアリング・Siri Remote 操作は [tvos/README.md](tvos/README.md) を参照してください。

```bash
open tvos/MimikakiTV.xcodeproj
```

1. **Signing & Capabilities** で **Team**（Apple ID / Developer アカウント）を選択
2. Apple TV をワイヤレスペアリングし、実行先に実機 Apple TV を選択（Release ビルド推奨）して **▶ (Run)**
3. Apple TV の **設定 → ネットワーク → Wi-Fi** で耳かきの SSID に繋いで **Earwax 4K** に戻ると自動で映像が表示されます

### 2. Web ビューア（実験用 / macOS・Windows・Linux）

Python 3 標準ライブラリのみでそのまま動作します：

```bash
python3 experiments/mimikaki_viewer.py
```

Windows の場合:

```powershell
python experiments/mimikaki_viewer.py
```

起動後、ブラウザで http://127.0.0.1:8080/ を開きます（VLC / OBS からは `/stream.mjpg`）。

#### キーボードショートカット

| キー | 操作 |
| --- | --- |
| `F` / ダブルクリック | 全画面表示の切り替え |
| `A` | 加速度センサーによる自動回転 ON / OFF |
| `Q` / `E` | 左 / 右に 90° 回転 |
| `M` | 鏡像（左右反転）ON / OFF |
| `+` / `-` / `0` | ズーム拡大 / 縮小 / リセット |
| `S` | 静止画（PNG）保存（Web 版） |

### 3. macOS ネイティブ版

```bash
swiftc -O native/macos/MimikakiNative.swift -o mimikaki-native -framework AppKit -framework QuartzCore -framework ImageIO
./mimikaki-native
```

---

## 動作確認済み機材

- **カメラ付き Wi-Fi 耳かき（AIR-Look / UDP 8032 対応）**: [Amazon.co.jp (ASIN: B0HC1KHD98)](https://www.amazon.co.jp/dp/B0HC1KHD98)
- **Apple TV**: Apple TV 4K（第 2 世代 / tvOS 27.2）

---

## プロトコルメモ（実機解析）

- **カメラ IP / ポート**: `192.168.0.10` / UDP `8032`（PC 側には DHCP で `192.168.0.100` 等が割り当てられる）
- **開始 / キープアライブパケット**: `99 99 01 00` + `00` × 20 バイト（計 24 バイト）
- **映像パケット構成**: 24 バイトヘッダ（リトルエンディアン `<BBBBIIHHII`）＋ JPEG チャンク
  - `byte 0`: マジックバイト (`0x66`)
  - `byte 1`: チャンク種別フラグ（`0x01`: 先頭, `0x03`: 中間, `0x02`: 最終）
  - `byte 3`: フレーム ID (`uint8`)
  - `byte 4..7`: フレーム全体長 (`uint32`)
  - `byte 12..13`: チャンク番号 (`uint16`)
  - `byte 14..15`: ペイロード長 (`uint16`, 通常最大 `1436`)
  - `byte 16..19`: 3 軸加速度センサーデータ（符号付き 10-bit × 3 パック、1G ≈ 256）
  - `byte 24..`: JPEG ペイロード（先頭 `FF D8` 〜 終端 `FF D9`）
