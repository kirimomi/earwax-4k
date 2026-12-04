# mimikaki

Wi-Fi カメラ付き耳かき（iOS アプリ **AIR-Look** 対応・AIR-ES / Wifiview 系）の映像を、macOS / Windows / Linux のブラウザや VLC・OBS などで視聴・テレビ出力するためのビューアです。

Python 3 の標準ライブラリのみで動作するため、追加パッケージのインストールなしですぐに使えます。

---

## 特徴

- **外部依存ゼロ（Python 3 標準ライブラリのみ）**: macOS / Windows / Linux でそのまま動作します。
- **超低遅延 WebSocket + Canvas 配信**: 従来の `<img>` MJPEG バッファ滞留を排し、クライアント描画完了 ACK ごとに常に最新フレーム 1 枚だけを送る方式で遅延蓄積をゼロに抑えます（映像と加速度センサーの傾きも同一パケットで同期）。
- **macOS ネイティブ直接描画版も同梱** ([native/macos/MimikakiNative.swift](native/macos/MimikakiNative.swift)): HTTP / ブラウザを一切通さず、UDP 受信 → CoreGraphics デコード → `CALayer` 直接描画で理論上の最小遅延を実現します。
- **テレビ出力向けの全画面 Web ビューア**: 黒背景・UI 自動非表示（3秒操作なしでフェードアウト）で、テレビ画面に大きく映して使えます。
- **耳かき向け表示コントロール**:
  - 加速度センサー値を使った **自動回転** ON/OFF
  - **±90° 手動回転** / **鏡像（左右反転）** / **ズーム（0.5x〜4.0x）**
  - **静止画（PNG）保存**
- **家 LAN 公開（デフォルト `0.0.0.0:8080`）＆ 標準 MJPEG ストリーム出力**: `/stream.mjpg` をそのまま Apple TV の VLC や OBS などで開くこともできます。
- **自動再接続 / キープアライブ**: カメラの電源入れ直しや接続断があっても自動で復帰します。

---

## 動作環境

- **OS**: macOS / Windows / Linux
- **Python**: Python 3.9 以上（標準ライブラリのみ）
- **対象機材**: AIR-Look アプリ対応の Wi-Fi 耳かき（`192.168.0.10` / UDP `8032`）

---

## 使い方

1. PC の Wi-Fi を耳かき本体の SSID に接続します。
2. ビューアを起動します。

```bash
python3 mimikaki_viewer.py
```

Windows の場合:

```powershell
python mimikaki_viewer.py
```

3. ブラウザで http://127.0.0.1:8080/ を開きます。
   - VLC や OBS で直接ストリームを開く場合は http://127.0.0.1:8080/stream.mjpg を指定します。

### macOS ネイティブ直接描画版（最小遅延）

ブラウザを経由せず直接ウィンドウ描画したい場合（macOS）：

```bash
swiftc -O native/macos/MimikakiNative.swift -o mimikaki-native -framework AppKit -framework QuartzCore -framework ImageIO
./mimikaki-native
```

### Apple TV (tvOS) ネイティブアプリ版

PC を挟まず Apple TV 単体で直接受像したい場合は、`tvos/` フォルダに Xcode プロジェクト一式を用意しています。
ビルド・Apple TV への転送手順や Siri Remote 操作方法は [tvos/README.md](tvos/README.md) を参照してください。

### コマンドラインオプション

```bash
python3 mimikaki_viewer.py \
  --camera-ip 192.168.0.10 \
  --camera-port 8032 \
  --host 127.0.0.1 \
  --http-port 8080
```

### キーボードショートカット

| キー | 操作 |
| --- | --- |
| `F` / ダブルクリック | 全画面表示の切り替え |
| `A` | 加速度センサーによる自動回転 ON / OFF |
| `Q` / `E` | 左 / 右に 90° 回転 |
| `M` | 鏡像（左右反転）ON / OFF |
| `+` / `-` / `0` | ズーム拡大 / 縮小 / リセット |
| `S` | 静止画（PNG）保存 |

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
