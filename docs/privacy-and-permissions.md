# Permissions & Privacy Audit (v1.3.0)

## iOS Permissions & Entitlements

| Capability | Status | Reason & Guardrails |
| --- | --- | --- |
| Photos (`readWrite`) | **Optional** | Not required to launch or share hand-picked photos via `PhotosPicker`. Requested only if the user opts into *Search by date & album*. Photo Courier is strictly read-only and never modifies or deletes assets. |
| Limited Photos Library | Supported | Fully supported with in-app management picker (without leaving the foreground). |
| Local Network & Bonjour (`_photocourier._tcp`) | Required for LAN | Foreground-only local HTTPS server; rejects VPN and cellular interfaces. Bonjour TXT advertises contract version and path only — never tokens, pins, or photo data. |
| Vision OCR (`VNRecognizeTextRequest`) | On-device only | Runs 100% offline on iPhone/iPad; unmatched photos never leave the device. |
| Background Modes | None | Leaving the foreground immediately stops the server, cancels jobs, revokes tokens, and deletes temporary/picked files. |
| Camera / Location / Microphone / Tracking | None | No location services, ads, analytics, or third-party SDKs. |
| Keychain | 1 P-256 TLS key | Stored with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` (never backed up or migrated). |
| Privacy Manifest (`PrivacyInfo.xcprivacy`) | `NSPrivacyTracking = false`, `NSPrivacyCollectedDataTypes = []` | Declares `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1`) solely for the in-app Light/Dark/System appearance setting. |

## In-App Consent & Safeguards

1. **Pairing approval card**: Displays agent name, source IP, individually toggleable scopes (`location` and `original` default OFF), date window picker (`7 days` / `30 days` default / `All allowed`, locked when photos are picked), third-party AI disclosure, and 800 ms anti-accidental-tap arming.
2. **GPS stripping**: When `location` is not granted, JSONL metadata omits `latitude`/`longitude`/`altitude`/`horizontal_accuracy` AND strips `kCGImagePropertyGPSDictionary` (`{GPS}`) from `raw_metadata`. Preview JPEGs always strip source EXIF/GPS.
3. **Secondary export confirmation**: Any `original` export or any `preview` export exceeding 20 photos pauses with `awaiting_confirmation: true` until the user explicitly confirms on the phone.
