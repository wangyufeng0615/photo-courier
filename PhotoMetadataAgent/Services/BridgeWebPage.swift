import Foundation

enum BridgeWebPage {
    enum GuideLanguage: String, CaseIterable {
        case english = "en"
        case simplifiedChinese = "zh-Hans"

        static var appLanguage: Self {
            guideBundle.preferredLocalizations.first?.lowercased() == "zh-hans" ? .simplifiedChinese : .english
        }

        /// A language or regional variant beats a wildcard; equal weights keep the caller's order.
        static func preferred(for header: String?) -> Self? {
            let fallback = appLanguage
            guard let header else { return fallback }
            var matches: [Self: (specificity: Int, weight: Double, order: Int)] = [:]
            for (order, item) in header.split(separator: ",").enumerated() {
                let parts = item.lowercased().components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                let tag = parts[0]
                let weight: Double
                if parts.count == 1 { weight = 1 }
                else if parts.count == 2, parts[1].hasPrefix("q="),
                        let value = Double(parts[1].dropFirst(2)), (0...1).contains(value) { weight = value }
                else { continue }
                // A Traditional Chinese preference must not outrank a supported second choice.
                if tag.hasPrefix("zh-"), Locale.Language(identifier: tag).script?.identifier != "Hans" { continue }
                for language in allCases {
                    let base = language == .english ? "en" : "zh"
                    guard tag == "*" || tag == base || tag.hasPrefix(base + "-") else { continue }
                    let specificity = tag == "*" ? 0 : tag.split(separator: "-").count
                    if let previous = matches[language],
                       previous.specificity > specificity || (previous.specificity == specificity && previous.weight >= weight) { continue }
                    matches[language] = (specificity, weight, order)
                }
            }
            let candidates = [fallback] + allCases.filter { $0 != fallback }
            return candidates.filter { matches[$0, default: (0, 0, 0)].weight > 0 }.sorted {
                let lhs = matches[$0]!, rhs = matches[$1]!
                return lhs.weight == rhs.weight ? lhs.order < rhs.order : lhs.weight > rhs.weight
            }.first ?? candidates.first { matches[$0] == nil }
        }
    }

    #if SWIFT_PACKAGE
    private static let guideBundle = Bundle.module
    #else
    private static let guideBundle = Bundle.main
    #endif

    private static let guides: [GuideLanguage: String] = {
        var result: [GuideLanguage: String] = [:]
        for language in GuideLanguage.allCases {
            guard let url = guideBundle.url(forResource: "AgentGuide", withExtension: "txt", subdirectory: nil,
                                            localization: language.rawValue),
                  let template = try? String(contentsOf: url, encoding: .utf8) else { continue }
            result[language] = template
                .replacingOccurrences(of: "{tokenSeconds}", with: String(Int(LocalBridgeContract.approvedPairingDeliveryLifetime)))
                .replacingOccurrences(of: "{maxDays}", with: String(LocalBridgeContract.maximumDateRangeDays))
                .replacingOccurrences(of: "{previewEdge}", with: String(ImageExportContract.defaultMaximumEdgePixels))
                .replacingOccurrences(of: "{maxJobs}", with: String(LocalBridgeContract.maximumJobsPerSession))
                .replacingOccurrences(of: "{previewConfirmThreshold}", with: String(LocalBridgeContract.previewConfirmationThreshold))
                .replacingOccurrences(of: "{maxTextSearchCandidates}", with: String(LocalBridgeContract.maximumTextSearchCandidates))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }()

    static func agentGuide(in language: GuideLanguage) -> String? {
        guides[language]
    }

    static let openAPI = #"""
    {
      "openapi": "3.1.0",
      "info": {
        "title": "Photo Courier Local API",
        "version": "1.1.0",
        "description": "Read-only, foreground-only access to Photos explicitly authorized by the user. GET / provides the agent workflow. Production transport is HTTPS with a self-signed certificate around a device-bound P-256 key that stays the same across sessions. Pin the public key (SHA-256 of the DER SubjectPublicKeyInfo, curl form sha256//<base64>) copied from the app on every connection before sending requests. Previews strip source EXIF/GPS, metadata omits GPS unless the location scope is granted, and all download URLs are single-use."
      },
      "servers": [{"url": "/", "description": "This iPhone or iPad on the local network"}],
      "tags": [
        {"name": "Discovery"},
        {"name": "Pairing"},
        {"name": "Exports"},
        {"name": "Jobs"}
      ],
      "components": {
        "securitySchemes": {
          "sessionToken": {
            "type": "http",
            "scheme": "bearer",
            "description": "Short-lived scoped token returned once after the user approves pairing. Bound to the requesting network address and revoked when the app leaves foreground."
          }
        },
        "parameters": {
          "PairingId": {"name": "pairing_id", "in": "path", "required": true, "schema": {"type": "string", "format": "uuid"}},
          "JobId": {"name": "job_id", "in": "path", "required": true, "schema": {"type": "string", "format": "uuid"}},
          "Sequence": {"name": "sequence", "in": "path", "required": true, "schema": {"type": "integer", "minimum": 1}},
          "PairingSecret": {"name": "X-Pairing-Secret", "in": "header", "required": true, "schema": {"type": "string"}}
        },
        "schemas": {
          "Error": {
            "type": "object",
            "required": ["error"],
            "properties": {"error": {"type": "object", "required": ["code", "message"], "properties": {"code": {"type": "string"}, "message": {"type": "string"}}}}
          },
          "Scope": {
            "type": "string",
            "enum": ["metadata", "location", "preview", "original", "icloud"]
          },
          "DateWindow": {
            "type": "string",
            "enum": ["last_7_days", "last_30_days", "all_allowed"]
          },
          "Capabilities": {
            "type": "object",
            "required": ["contract_version", "pairing_required", "foreground_required", "maximum_date_range_days", "icloud_download_supported", "on_device_text_search_supported", "preview_confirmation_threshold", "maximum_text_search_candidates", "available_scopes"],
            "properties": {
              "contract_version": {"type": "string", "const": "photo-courier/1.0"},
              "pairing_required": {"type": "boolean"},
              "foreground_required": {"type": "boolean"},
              "transports": {"type": "array", "items": {"type": "string"}},
              "maximum_date_range_days": {"type": "integer"},
              "icloud_download_supported": {"type": "boolean", "const": true},
              "on_device_text_search_supported": {"type": "boolean", "const": true},
              "preview_confirmation_threshold": {"type": "integer"},
              "maximum_text_search_candidates": {"type": "integer"},
              "default_preview_maximum_edge_pixels": {"type": "integer"},
              "available_scopes": {"type": "array", "items": {"$ref": "#/components/schemas/Scope"}}
            }
          },
          "PairingRequest": {
            "type": "object",
            "required": ["client_name", "requested_scopes"],
            "additionalProperties": false,
            "properties": {
              "client_name": {"type": "string", "minLength": 1, "maxLength": 60},
              "client_version": {"type": "string", "maxLength": 100},
              "requested_scopes": {"type": "array", "minItems": 1, "items": {"$ref": "#/components/schemas/Scope"}}
            }
          },
          "PairingCreated": {
            "type": "object",
            "required": ["pairing_identifier", "poll_secret", "status_url", "expires_in_seconds"],
            "properties": {
              "pairing_identifier": {"type": "string", "format": "uuid"},
              "poll_secret": {"type": "string"},
              "status_url": {"type": "string", "format": "uri-reference", "description": "Relative path on the same pinned HTTPS origin."},
              "expires_in_seconds": {"type": "integer"}
            }
          },
          "PairingStatus": {
            "type": "object",
            "required": ["state"],
            "properties": {
              "state": {"type": "string", "enum": ["pending", "approved", "denied", "expired"]},
              "access_token": {"type": "string"},
              "expires_when_app_leaves_foreground": {"type": "boolean"},
              "granted_scopes": {"type": "array", "items": {"$ref": "#/components/schemas/Scope"}, "description": "Scopes actually granted by the user (may be a subset of requested_scopes)."},
              "date_window": {"$ref": "#/components/schemas/DateWindow"},
              "earliest_allowed_date": {"type": "string", "format": "date-time"}
            }
          },
          "Session": {
            "type": "object",
            "required": ["client_name", "scopes"],
            "properties": {
              "client_name": {"type": "string"},
              "scopes": {"type": "array", "items": {"$ref": "#/components/schemas/Scope"}},
              "selected_photo_count": {"type": "integer", "description": "Present while the user has picked photos in the app; only those photos can be read."},
              "date_window": {"$ref": "#/components/schemas/DateWindow"},
              "earliest_allowed_date": {"type": "string", "format": "date-time"},
              "library_access": {"type": "string", "enum": ["picked_only", "limited", "full"]}
            }
          },
          "Album": {
            "type": "object",
            "required": ["album_identifier", "title", "photo_count"],
            "properties": {
              "album_identifier": {"type": "string"},
              "title": {"type": "string"},
              "photo_count": {"type": "integer"}
            }
          },
          "Albums": {
            "type": "object",
            "required": ["albums"],
            "properties": {
              "albums": {"type": "array", "items": {"$ref": "#/components/schemas/Album"}}
            }
          },
          "MetadataExportRequest": {
            "type": "object",
            "additionalProperties": false,
            "description": "Give start and end_exclusive unless album_identifier is set or the user picked photos in the app. GPS fields are included only when the location scope was granted.",
            "properties": {
              "start": {"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$"},
              "end_exclusive": {"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$"},
              "time_zone_identifier": {"type": "string"},
              "include_extended_metadata": {"type": "boolean", "default": false},
              "allow_icloud_download": {"type": "boolean", "default": false, "description": "Requires the icloud scope. Lets iOS download photos that are only in iCloud to read extended metadata (90s timeout per photo)."},
              "album_identifier": {"type": "string", "description": "Value from GET /v1/albums. Makes start/end_exclusive optional."},
              "favorites_only": {"type": "boolean", "default": false},
              "exclude_screenshots": {"type": "boolean", "default": false},
              "screenshots_only": {"type": "boolean", "default": false}
            }
          },
          "TextSearchRequest": {
            "type": "object",
            "additionalProperties": false,
            "description": "Run 100% offline on-device OCR across candidate photos (newest-first, up to 200) and return only matching photos as JSONL with optional matched_text_snippets. Unmatched photos never leave the device.",
            "properties": {
              "query": {"type": "string", "minLength": 1, "maxLength": 120},
              "queries": {"type": "array", "minItems": 1, "maxItems": 5, "items": {"type": "string", "minLength": 1, "maxLength": 120}},
              "match_mode": {"type": "string", "enum": ["any", "all"], "default": "any"},
              "start": {"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$"},
              "end_exclusive": {"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$"},
              "time_zone_identifier": {"type": "string"},
              "album_identifier": {"type": "string"},
              "favorites_only": {"type": "boolean", "default": false},
              "screenshots_only": {"type": "boolean", "default": false},
              "exclude_screenshots": {"type": "boolean", "default": false},
              "allow_icloud_download": {"type": "boolean", "default": false},
              "maximum_candidates": {"type": "integer", "minimum": 1, "maximum": 200, "default": 200},
              "include_snippets": {"type": "boolean", "default": true}
            }
          },
          "ImageExportRequest": {
            "type": "object",
            "required": ["asset_identifiers", "representation"],
            "additionalProperties": false,
            "properties": {
              "asset_identifiers": {"type": "array", "minItems": 1, "items": {"type": "string"}},
              "representation": {"type": "string", "enum": ["preview", "original"]},
              "maximum_edge_pixels": {"type": "integer", "minimum": 256, "maximum": 4096},
              "allow_icloud_download": {"type": "boolean", "default": false, "description": "Requires the icloud scope. Lets iOS download photos that are only in iCloud (90s timeout per photo)."}
            }
          },
          "JobFile": {
            "type": "object",
            "required": ["sequence", "filename", "content_type", "byte_count", "sha256", "download_url"],
            "properties": {
              "sequence": {"type": "integer"},
              "asset_identifier": {"type": "string"},
              "filename": {"type": "string"},
              "content_type": {"type": "string"},
              "byte_count": {"type": "integer"},
              "sha256": {"type": "string"},
              "download_url": {"type": "string", "format": "uri-reference", "description": "Single-use download path relative to the same pinned HTTPS origin."}
            }
          },
          "JobStatus": {
            "type": "object",
            "required": ["job_identifier", "kind", "state", "created_at", "completed_count", "total_count"],
            "properties": {
              "job_identifier": {"type": "string", "format": "uuid"},
              "kind": {"type": "string", "enum": ["metadata", "images", "text_search"]},
              "state": {"type": "string", "enum": ["queued", "running", "succeeded", "failed", "cancelled"]},
              "created_at": {"type": "string", "format": "date-time"},
              "completed_count": {"type": "integer"},
              "total_count": {"type": "integer"},
              "awaiting_confirmation": {"type": "boolean", "description": "True while waiting for the user to confirm an original export or a preview batch over 20 photos on the device."},
              "scanned_count": {"type": "integer", "description": "Text search jobs only: how many candidate photos were scanned on-device."},
              "truncated": {"type": "boolean", "description": "Text search jobs only: true when candidate photos exceeded maximum_candidates."},
              "result_url": {"type": "string", "format": "uri-reference", "description": "Single-use metadata or text-search JSONL download path relative to the same pinned HTTPS origin."},
              "manifest_url": {"type": "string", "format": "uri-reference", "description": "Single-use manifest download path relative to the same pinned HTTPS origin."},
              "files": {"type": "array", "items": {"$ref": "#/components/schemas/JobFile"}},
              "failed_items": {"type": "array", "description": "Image jobs only: photos that were skipped. The job still succeeds when at least one photo was exported; it fails only when none could be.", "items": {"type": "object", "required": ["asset_identifier", "code", "message"], "properties": {"asset_identifier": {"type": "string"}, "code": {"type": "string", "enum": ["asset_not_found", "image_data_unavailable", "original_resource_unavailable", "not_selected", "outside_session_window", "icloud_download_timed_out"]}, "message": {"type": "string"}}}},
              "error_code": {"type": "string"},
              "error_message": {"type": "string"}
            }
          }
        },
        "responses": {
          "Error": {"description": "Stable machine-readable error", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Error"}}}},
          "Unauthorized": {"description": "Pairing required or token expired (not_authorized), or a valid token used from another address of the same computer (token_address_mismatch)", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Error"}}}}
        }
      },
      "paths": {
        "/": {
          "get": {
            "tags": ["Discovery"], "operationId": "getAgentGuide", "summary": "Read the complete photo access workflow",
            "parameters": [{"in": "header", "name": "Accept-Language", "required": false, "description": "Preferred guide language (en or zh-Hans). Defaults to the app language.", "schema": {"type": "string"}}],
            "responses": {"200": {"description": "Static instructions with no photos or credentials", "headers": {"Content-Language": {"schema": {"type": "string", "enum": ["en", "zh-Hans"]}}}, "content": {"text/plain": {"schema": {"type": "string"}}}}, "406": {"description": "The caller explicitly excluded every supported language (guide_language_not_acceptable).", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Error"}}}}}
          }
        },
        "/v1/capabilities": {
          "get": {
            "tags": ["Discovery"], "operationId": "getCapabilities", "summary": "Read safe public capabilities",
            "responses": {"200": {"description": "Capabilities", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Capabilities"}}}}}
          }
        },
        "/v1/pairings": {
          "post": {
            "tags": ["Pairing"], "operationId": "createPairing", "summary": "Ask the user to approve this tool", "description": "A new request from the same network address replaces that address's earlier pending request, whose status_url then returns 410 pairing_expired.",
            "requestBody": {"required": true, "content": {"application/json": {"schema": {"$ref": "#/components/schemas/PairingRequest"}}}},
            "responses": {"202": {"description": "Approval pending", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/PairingCreated"}}}}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/pairings/{pairing_id}": {
          "get": {
            "tags": ["Pairing"], "operationId": "pollPairing", "summary": "Poll at most once per second after asking the user to approve",
            "parameters": [{"$ref": "#/components/parameters/PairingId"}, {"$ref": "#/components/parameters/PairingSecret"}],
            "responses": {"200": {"description": "Approved, denied, or expired", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/PairingStatus"}}}}, "202": {"description": "Still pending", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/PairingStatus"}}}}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/session": {
          "get": {
            "tags": ["Pairing"], "operationId": "getSession", "summary": "Check this connection without reading photos", "security": [{"sessionToken": []}],
            "responses": {"200": {"description": "Granted scopes, date window, library access mode, and picked photo count", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Session"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/albums": {
          "get": {
            "tags": ["Exports"], "operationId": "listAlbums", "summary": "List the user's albums (metadata scope)", "security": [{"sessionToken": []}],
            "responses": {"200": {"description": "Albums with photo counts", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Albums"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/metadata-exports": {
          "post": {
            "tags": ["Exports"], "operationId": "createMetadataExport", "summary": "Start a bounded JSONL metadata export (dates, album, or the user's pick)", "security": [{"sessionToken": []}],
            "requestBody": {"required": true, "content": {"application/json": {"schema": {"$ref": "#/components/schemas/MetadataExportRequest"}}}},
            "responses": {"202": {"description": "Job accepted", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/JobStatus"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/text-searches": {
          "post": {
            "tags": ["Exports"], "operationId": "createTextSearch", "summary": "Search text inside photos offline on the device via Vision OCR (metadata scope)", "security": [{"sessionToken": []}],
            "requestBody": {"required": true, "content": {"application/json": {"schema": {"$ref": "#/components/schemas/TextSearchRequest"}}}},
            "responses": {"202": {"description": "Job accepted", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/JobStatus"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/image-exports": {
          "post": {
            "tags": ["Exports"], "operationId": "createImageExport", "summary": "Export previews or pre-authorized originals by exact asset ID", "security": [{"sessionToken": []}],
            "description": "Requests contain exact asset IDs and are processed serially. Any original export or any preview export over 20 photos waits for a quick confirmation tap on the device (awaiting_confirmation: true). Previews strip EXIF/GPS. An original is the full-size file of the version shown in Photos: the edited render for edited photos, otherwise the unedited file.",
            "requestBody": {"required": true, "content": {"application/json": {"schema": {"$ref": "#/components/schemas/ImageExportRequest"}}}},
            "responses": {"202": {"description": "Job accepted", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/JobStatus"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/jobs/{job_id}": {
          "get": {
            "tags": ["Jobs"], "operationId": "getJob", "summary": "Read job progress and result links", "security": [{"sessionToken": []}],
            "parameters": [{"$ref": "#/components/parameters/JobId"}],
            "responses": {"200": {"description": "Current job", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/JobStatus"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          },
          "delete": {
            "tags": ["Jobs"], "operationId": "cancelJob", "summary": "Cancel a queued or running job of this connection", "security": [{"sessionToken": []}],
            "parameters": [{"$ref": "#/components/parameters/JobId"}],
            "responses": {"200": {"description": "Job after cancelling (finished jobs are returned unchanged)", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/JobStatus"}}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/jobs/{job_id}/result": {
          "get": {
            "tags": ["Jobs"], "operationId": "downloadMetadata", "summary": "Download metadata or text-search JSONL", "security": [{"sessionToken": []}],
            "parameters": [{"$ref": "#/components/parameters/JobId"}],
            "responses": {"200": {"description": "Single-use JSON Lines response, one photo per line. The temporary file is deleted after this attempt."}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/jobs/{job_id}/manifest": {
          "get": {
            "tags": ["Jobs"], "operationId": "downloadManifest", "summary": "Download byte counts and SHA-256 hashes", "security": [{"sessionToken": []}],
            "parameters": [{"$ref": "#/components/parameters/JobId"}],
            "responses": {"200": {"description": "Single-use versioned JSON manifest", "content": {"application/json": {}}}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        },
        "/v1/jobs/{job_id}/files/{sequence}": {
          "get": {
            "tags": ["Jobs"], "operationId": "downloadImage", "summary": "Download one requested preview or original", "security": [{"sessionToken": []}],
            "parameters": [{"$ref": "#/components/parameters/JobId"}, {"$ref": "#/components/parameters/Sequence"}],
            "responses": {"200": {"description": "Single-use image bytes. The temporary file is deleted after this attempt."}, "401": {"$ref": "#/components/responses/Unauthorized"}, "4XX": {"$ref": "#/components/responses/Error"}}
          }
        }
      }
    }
    """#
}
