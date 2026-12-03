# Architecture & Trust Boundaries (v1.3.0)

## Overview

Photo Courier runs entirely on iPhone or iPad. While in the foreground, it starts a local HTTPS/1.1 listener via `Network.framework` (preferred port `52846`, falling back to any free port) and advertises `_photocourier._tcp` via Bonjour.

```text
Local Agent ── Wi-Fi / USB + Local HTTPS (Pinned P-256 Key) ──> iPhone Foreground App
     │                                                                  │
     ├── POST /v1/pairings ──> Approval Card (toggle scopes, 7d/30d/All)┤
     ├── POST /v1/text-searches ──> Offline Apple Vision OCR (on-device)┤
     ├── POST /v1/image-exports ──> 2nd Confirmation (>20 or original)  ┤
     └────────── Single-use download ──< Protected tmp session dir <────┘
```

## Security & Privacy Invariants

1. **TLS Public-Key Pinning**: A single P-256 private key lives in Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, never backed up or migrated). Each foreground session mints an ephemeral self-signed X.509 certificate around that key. Agents pin its SPKI SHA-256 (`sha256//<base64>`) on every connection, including `GET /`.
2. **Zero-Permission Picker Mode (`PickedPhotoStore`)**: Without Photo Library authorization, `PhotosPicker` transfers selected images out-of-process into `tmp/PhotoCourierPicked/` (`NSFileProtectionComplete`, excluded from backup). Leaving the foreground wipes all picked copies immediately.
3. **Scoped & Windowed Sessions (`BridgeSessionManager`)**: Tokens are generated via `SecRandomCopyBytes`, stored only as SHA-256 digests, bound to the pairing source IP, and revoked on background. Users can downgrade scopes on the approval card (`location` and `original` default OFF) and restrict library access to 7 days, 30 days (default), or all allowed photos.
4. **GPS / EXIF Stripping**: Metadata and OCR results omit GPS coordinates and strip `{GPS}` from `raw_metadata` unless `location` was granted. Preview exports re-encode via `UIImage.jpegData`, stripping source EXIF/GPS.
5. **High-Sensitivity Confirmation**: Original exports and preview batches over 20 photos hold at `state: "queued"` (`awaiting_confirmation: true`) until the user taps **Allow Export** on the phone.
6. **Single-Use Ephemeral Exports (`EphemeralExportManager`)**: Every export file is protected with `NSFileProtectionComplete`, excluded from backups, and deleted immediately after its first download attempt (success, failure, or disconnect). Stale directories from abnormal termination are purged on next launch; listener startup fails closed if cleanup fails.
7. **Interface Isolation**: Connections arriving over VPN or cellular interfaces are dropped immediately.
