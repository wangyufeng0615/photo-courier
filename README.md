# Photo Courier（照片信使）

[App Store](https://apps.apple.com/app/id6800279514) · [Website / 官网](https://wangyufeng.org/photo-courier/) · [Privacy Policy / 隐私政策](https://wangyufeng.org/photo-courier/privacy/)

**Let AI agents on your computer (Claude Code, Codex, Cursor, etc.) safely read the iPhone / iPad photos you approve — over local HTTPS, with no cloud server, no account, and no companion app.**

让电脑上的 AI Agent（Claude Code、Codex、Cursor、豆包等）经同一 Wi-Fi 或数据线，通过本地 HTTPS 读取你批准的 iPhone / iPad 照片——零开发者服务器、无账号、无广告、无第三方 SDK，无需安装电脑端配套程序。

---

## Privacy & Control by Design / 核心隐私设计

- **Zero-permission picker mode / 免相册权限手选起步**：Open the app and pick just the 2–3 photos you want via iOS's out-of-process `PhotosPicker` — Photo Courier never needs full Photo Library permission unless you choose to enable date/album search.
- **Per-session scope downgrade & default-off GPS / 批准卡可降级 + 默认不发定位**：Every connection shows an approval card where you can individually toggle off **GPS location** (off by default), **original files** (off by default), **iCloud downloads**, or **previews**, and bound the session to **7 days / 30 days (default) / All allowed**.
- **EXIF-stripped previews & secondary confirmation / 预览去 EXIF + 高敏二次确认**：Preview JPEGs are re-encoded without source EXIF/GPS. Any **original photo export** or any **preview batch over 20 photos** pauses for an explicit second tap on your phone.
- **100% offline on-device Vision OCR / 端侧离线 OCR 预筛**：When searching for receipts, invoices, notes, or screenshots (`POST /v1/text-searches`), Apple Vision runs completely offline on your iPhone and only returns matching photos — unrelated photos never leave your device.
- **Foreground-only & ephemeral / 仅前台有效，阅后即删**：TLS 1.2/1.3 with device-bound public-key pinning (`sha256//...`), single-use download URLs, and complete file protection (`NSFileProtectionComplete`, excluded from backups). Leaving the app immediately stops the server, revokes all tokens, and wipes temporary files.
- **Transparent agent skill / 透明可审计**：View word-for-word instructions sent to your agent inside the app (*Privacy & Security → The skill given to your agent is fully transparent*), and inspect the entire iOS source code right here.

---

## Verify Privacy Yourself in 30 Seconds / 30 秒隐私自检

Don't take our word for it — verify on your own iPhone:

1. **Airplane Mode + Local Wi-Fi test / 飞行模式 + 纯局域网实测**：Turn on Airplane Mode (keeping Wi-Fi on, or plug in a USB cable to your Mac) with your router's internet disconnected — Photo Courier still pairs, runs on-device OCR, and transfers photos normally.
2. **iOS App Privacy Report / 系统「App 隐私报告」核验**：Go to *Settings → Privacy & Security → App Privacy Report* (`设置 → 隐私与安全性 → App 隐私报告`) — Photo Courier contacts **zero** external domains (only the local IP of your own computer, or your own iCloud via iOS PhotoKit if you explicitly approve `icloud`).
3. **Inspect the binary & source / 源码审计**：Check `PrivacyInfo.xcprivacy`, `Info.plist`, `PhotoMetadataAgent/Services/LocalBridgeHTTPServer.swift`, `PhotoMetadataAgent/Services/PickedPhotoStore.swift`, and `PhotoMetadataAgent/Services/OnDeviceTextSearcher.swift`. There are zero third-party packages or analytics SDKs (`Package.swift` uses Apple system frameworks only).

> **Note on AI providers / 关于第三方 AI 服务**：Photo Courier never uploads your photos to the developer. Once a local agent you approve downloads photos onto your computer, that agent may send them to the AI model provider you configured. Always approve only agents you trust, and use previews (EXIF-stripped) or picked-only mode for sensitive photos.

---

## Quick Start / 快速开始

1. Install **Photo Courier** on your iPhone or iPad (or build from Xcode 16+ / iOS 17+).
2. Pick specific photos right in the app (**no Photo Library permission required**), or optionally allow *Search by date & album*.
3. Tap **Copy Connection Details** and paste once into Claude Code, Codex, Cursor, or any local agent with `curl` / HTTPS + vision tools.
4. Ask your agent (e.g., *"Find my hotel invoice from last week"*), verify the capabilities and date window on the iPhone approval card, and tap **Allow**.

---

## Architecture & API / 架构与接口

- **Protocol**: `photo-courier/1.0` (OpenAPI 3.1.0 served live at `GET /openapi.json`; bilingual agent guide at `GET /` with `Accept-Language: en | zh-Hans`).
- **Discovery**: Copied endpoint + permanent device P-256 public-key pin (`sha256//<base64>`), with Bonjour (`_photocourier._tcp.local.`) fallback when IP/port changes.
- **Endpoints**:
  - `GET /`, `GET /openapi.json`, `GET /v1/capabilities`
  - `POST /v1/pairings`, `GET /v1/pairings/{id}`, `GET /v1/session`
  - `GET /v1/albums`
  - `POST /v1/metadata-exports` (date range, album, favorites, `screenshots_only` / `exclude_screenshots`; GPS omitted unless `location` granted)
  - `POST /v1/text-searches` (offline on-device Vision OCR pre-filter, up to 200 newest-first candidates)
  - `POST /v1/image-exports` (EXIF-stripped `preview` or confirmed `original`)
  - `GET / DELETE /v1/jobs/{id}`, single-use `/result`, `/manifest`, `/files/{sequence}`

See [`docs/architecture.md`](docs/architecture.md), [`docs/agent-interface.md`](docs/agent-interface.md), and [`docs/privacy-and-permissions.md`](docs/privacy-and-permissions.md) for details.

---

## Build & Test / 本地构建与测试

```bash
# Pure Swift core + protocol + localization tests (macOS, no simulator needed)
swift test

# Full iOS App + Simulator XCTest (requires Xcode with an iOS 17+ simulator)
xcodebuild test   -project PhotoMetadataAgent.xcodeproj   -scheme PhotoMetadataAgent   -destination 'platform=iOS Simulator,name=iPhone 17e'
```

## License

MIT — see [`LICENSE`](LICENSE).
