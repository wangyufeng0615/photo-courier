# Photo Courier Privacy Policy / 照片信使隐私政策

Updated: 2026-12-03 · Developer: Yufeng Wang

## Summary

Photo Courier temporarily shares photos you explicitly approve from your iPhone or iPad to a local AI agent on the same Wi-Fi network or connected by cable.

- **No developer data collection**: Photo Courier has no developer server, account, ads, analytics, or third-party SDKs.
- **Zero-permission picker mode**: You can pick individual photos via iOS's out-of-process `PhotosPicker` without granting Photo Library access.
- **Least-privilege approval**: Every session lets you toggle off optional scopes (**GPS location** and **original files** default to OFF) and bound library queries to **7 days / 30 days (default) / All allowed**.
- **EXIF-free previews & secondary confirmation**: Previews strip source EXIF/GPS. Original photo exports and preview batches over 20 photos require an explicit second confirmation on your phone.
- **Offline on-device OCR**: Text search (`POST /v1/text-searches`) runs 100% offline via Apple Vision on your device; unmatched photos never leave your device.
- **Ephemeral temporary files**: Files live in `NSFileProtectionComplete` temporary storage excluded from backups. Download URLs are single-use. Leaving the foreground stops the server, revokes all tokens, and deletes all temporary files and picked copies.
- **Third-party AI services**: The agent you approve on your computer may send downloaded photos to the AI service it uses under that service's privacy policy. Approve only agents you trust.
- **Local storage**: The only persistent preference stored on-device is your appearance choice (System / Light / Dark, declared as `CA92.1` in `PrivacyInfo.xcprivacy`), plus one device-bound TLS P-256 private key in Keychain (`WhenUnlockedThisDeviceOnly`, excluded from backups and device migration).

For the full hosted bilingual policy, see https://wangyufeng.org/photo-courier/privacy/.
