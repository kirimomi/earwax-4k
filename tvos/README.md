# MimikakiTV (Apple TV / tvOS ネイティブアプリ)

Apple TV 自身が耳かきの Wi-Fi に直接接続し、`UDP 8032`（AIR-Look / AIR-ES プロトコル）を超低遅延で直接受像・全画面表示する tvOS ネイティブアプリです。

## 構成

- `MimikakiTV/MimikakiTVApp.swift` — SwiftUI エントリポイント
- `MimikakiTV/ContentView.swift` — Siri Remote 対応の全画面 UI・ステータス表示
- `MimikakiTV/CameraLayerView.swift` — `CALayer` へ `CGImage` を直接流し込む超低遅延レンダラー
- `MimikakiTV/EarCameraReceiver.swift` — UDP 8032 受信・24 バイトヘッダ解析・加速度センサー＆JPEG デコード
- `MimikakiTV/Info.plist` — `NSLocalNetworkUsageDescription`（ローカルネットワークアクセス許可）設定済み
- `MimikakiTV.xcodeproj` — Xcode プロジェクト（開いてそのままビルド可能）

---

## Apple TV へのインストール手順（初回）

1. Mac の App Store から **Xcode** をインストールします（初回起動時に **tvOS プラットフォーム** を追加インストール）。
2. Apple TV と Mac を **同じ家の Wi-Fi / LAN** に繋ぎ、ワイヤレスペアリングします：
   - Apple TV 側: **設定 → リモコンとデバイス → リモート App とデバイス** を開いたままにする
   - Mac の Xcode 側: **Window → Devices and Simulators** を開き、表示された Apple TV の **Pair** をクリック → テレビに表示された 6 桁コードを入力
3. `tvos/MimikakiTV.xcodeproj` を Xcode で開きます。
4. ターゲット `MimikakiTV` → **Signing & Capabilities** で **Team** に自分の Apple ID（または Apple Developer アカウント）を選択します（Bundle Identifier が重複する場合は末尾を少し変えてください）。
5. 上部の実行先デバイスにペアリングした **Apple TV** を選び、**▶ (Run)** で転送します。

> **署名期限について**
> - 無料 Apple ID: 7 日間有効（期限切れ時は Xcode から再転送）
> - 有料 Apple Developer Program（年額 $99）: 1 年間有効（または TestFlight で 90 日間）

---

## 使い方（実運用）

1. 耳かきの電源を入れます。
2. Apple TV の **設定 → ネットワーク → Wi-Fi** から、耳かきの SSID に接続します。
3. ホーム画面から **Mimikaki TV** アプリを起動します（初回のみローカルネットワーク許可ダイアログが出るので「許可」を選択）。
4. 映像が表示されます。

### Siri Remote 操作

- **再生 / 一時停止ボタン**: 画面上のコントロール UI の表示 / 非表示を切り替え
- **下部コントロールバー**:
  - `自動回転: ON/OFF` — 加速度センサーによる天地補正
  - `↺ 90°` / `↻ 90°` — 手動 90° 回転
  - `鏡像: ON/OFF` — 左右反転
  - `−` / `1.0x` / `＋` — ズーム（0.5x〜4.0x、倍率ボタンでリセット）
  - `UIを隠す` — 映像のみ全画面表示
