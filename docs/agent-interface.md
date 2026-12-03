# Agent Interface Contract (`photo-courier/1.0`, OpenAPI `1.1.0`)

The live authoritative schema is served at `GET /openapi.json`, and the human/agent workflow guide is served at `GET /` (`Accept-Language: en | zh-Hans`).

## Connection & TLS Pinning

Copy the endpoint and public-key pin (`sha256//<base64>`) from Photo Courier once. Enforce the pin on every request before sending data:

```bash
curl --insecure --pinnedpubkey 'sha256//<base64>' "https://$ENDPOINT/"
```

If the IP or port changes across sessions, discover `_photocourier._tcp.local.` via Bonjour and accept only a server matching the copied pin.

## Endpoints

| Method & Path | Scope | Purpose |
| --- | --- | --- |
| `GET /` | Public | Bilingual agent workflow (`en` / `zh-Hans`) |
| `GET /openapi.json` | Public | OpenAPI 3.1.0 contract |
| `GET /v1/capabilities` | Public | Supported scopes, limits, OCR & confirmation thresholds |
| `POST /v1/pairings` | Public | Request approval (`metadata`, `location`, `preview`, `original`, `icloud`) |
| `GET /v1/pairings/{id}` | `X-Pairing-Secret` | Poll for token + `granted_scopes`, `date_window`, `earliest_allowed_date` |
| `GET /v1/session` | Bearer | Inspect `scopes`, `date_window`, `earliest_allowed_date`, `library_access`, `selected_photo_count` |
| `GET /v1/albums` | `metadata` | List user albums (filtered by session date window; empty when picked photos active) |
| `POST /v1/metadata-exports` | `metadata` | Bounded JSONL metadata (`start`/`end_exclusive`, `album_identifier`, `favorites_only`, `screenshots_only`, `exclude_screenshots`; GPS included only with `location`) |
| `POST /v1/text-searches` | `metadata` | 100% offline Vision OCR pre-filter (up to 200 newest-first candidates; returns only matching photos + optional `matched_text_snippets`) |
| `POST /v1/image-exports` | `preview` / `original` | Export EXIF-stripped previews or confirmed originals; `original` or `>20` previews pause with `awaiting_confirmation: true` |
| `GET` / `DELETE /v1/jobs/{id}` | Bearer | Poll status or cancel queued/running job |
| `GET /v1/jobs/{id}/result` | Bearer | Single-use JSONL download (metadata / text search) |
| `GET /v1/jobs/{id}/manifest` | Bearer | Single-use manifest JSON (byte counts & SHA-256) |
| `GET /v1/jobs/{id}/files/{seq}` | Bearer | Single-use image file download |
