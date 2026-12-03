import Foundation

@MainActor
protocol BridgeAPIBackend: AnyObject {
    func createPairing(
        _ request: BridgePairingCreateRequest,
        context: BridgeRequestContext
    ) throws -> BridgePairingCreateResponse
    func pollPairing(
        identifier: UUID,
        pollSecret: String,
        context: BridgeRequestContext
    ) throws -> BridgePairingPollResponse
    func authorize(token: String, context: BridgeRequestContext) -> BridgeAuthorizedClient?
    func enforceRequestRateLimit(client: BridgeAuthorizedClient) throws
    func createMetadataJob(
        _ request: BridgeMetadataExportAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse
    func createTextSearchJob(
        _ request: BridgeTextSearchAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse
    func createImageJob(
        _ request: BridgeImageExportAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse
    func jobStatus(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeJobStatusResponse
    func jobResult(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeDownloadResource
    func jobManifest(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeDownloadResource
    func jobFile(
        identifier: UUID,
        sequence: Int,
        client: BridgeAuthorizedClient
    ) throws -> BridgeDownloadResource
    func cancelJob(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeJobStatusResponse
    func isTokenBoundToAnotherAddress(token: String, context: BridgeRequestContext) -> Bool
    func albums(client: BridgeAuthorizedClient) async throws -> BridgeAlbumsResponse
    func session(client: BridgeAuthorizedClient) throws -> BridgeSessionResponse
}

extension BridgeAPIBackend {
    func createTextSearchJob(
        _ request: BridgeTextSearchAPIRequest,
        client: BridgeAuthorizedClient
    ) throws -> BridgeJobStatusResponse {
        throw BridgeAPIProblem(status: 501, code: "text_search_unavailable", message: "On-device text search is unavailable.")
    }

    func cancelJob(identifier: UUID, client: BridgeAuthorizedClient) throws -> BridgeJobStatusResponse {
        throw BridgeAPIProblem(status: 405, code: "method_not_allowed", message: "This endpoint does not support that HTTP method.")
    }

    func isTokenBoundToAnotherAddress(token: String, context: BridgeRequestContext) -> Bool { false }

    func albums(client: BridgeAuthorizedClient) async throws -> BridgeAlbumsResponse {
        BridgeAlbumsResponse(albums: [])
    }

    func session(client: BridgeAuthorizedClient) throws -> BridgeSessionResponse {
        BridgeSessionResponse(
            clientName: client.displayName,
            scopes: BridgeAccessScope.allCases.filter(client.scopes.contains),
            dateWindow: client.dateWindow,
            earliestAllowedDate: client.earliestAllowedDate
        )
    }
}

struct BridgeAPIRouter: Sendable {
    func route(
        _ request: HTTPRequest,
        context: BridgeRequestContext,
        backend: any BridgeAPIBackend
    ) async -> HTTPResponse {
        do {
            try BridgeRequestSecurity.validateAuthority(request: request, context: context)
            let response = try await routeValidated(request, context: context, backend: backend)
            return secured(response)
        } catch let problem as BridgeAPIProblem {
            return secured(errorResponse(problem))
        } catch let validationError as BridgeRequestValidationError {
            let status = (validationError.code == "scope_not_granted" || validationError.code == "date_outside_session_window") ? 403 : 422
            return secured(errorResponse(BridgeAPIProblem(
                status: status,
                code: validationError.code,
                message: validationError.localizedDescription
            )))
        } catch let imageError as PhotoImageExportError {
            let status = imageError.code == "scope_not_granted" ? 403 : 422
            return secured(errorResponse(BridgeAPIProblem(
                status: status,
                code: imageError.code,
                message: imageError.localizedDescription
            )))
        } catch {
            return secured(errorResponse(BridgeAPIProblem(
                status: 500,
                code: "unexpected_error",
                message: "Photo Courier could not complete the request."
            )))
        }
    }

    private func routeValidated(
        _ request: HTTPRequest,
        context: BridgeRequestContext,
        backend: any BridgeAPIBackend
    ) async throws -> HTTPResponse {
        let path = request.path.removingPercentEncoding ?? request.path

        switch (request.method, path) {
        case ("GET", "/"):
            guard let language = BridgeWebPage.GuideLanguage.preferred(for: request.header("accept-language")) else {
                var response = errorResponse(BridgeAPIProblem(
                    status: 406, code: "guide_language_not_acceptable", message: "The guide is available in en and zh-Hans."
                ))
                response.headers["Vary"] = "Accept-Language"
                return response
            }
            guard let guide = BridgeWebPage.agentGuide(in: language) else {
                throw BridgeAPIProblem(status: 500, code: "guide_unavailable", message: "The agent guide is unavailable.")
            }
            var response = HTTPResponse.text(guide, contentType: "text/plain; charset=utf-8")
            response.headers["Content-Language"] = language.rawValue
            response.headers["Vary"] = "Accept-Language"
            return response
        case ("GET", "/openapi.json"):
            return .text(BridgeWebPage.openAPI, contentType: "application/json; charset=utf-8")
        case ("GET", "/v1/capabilities"):
            return .json(BridgeCapabilitiesResponse())
        case ("POST", "/v1/pairings"):
            try requireJSON(request)
            let input: BridgePairingCreateRequest = try decode(
                request.body,
                allowedKeys: ["client_name", "client_version", "requested_scopes"]
            )
            return .json(
                try await backend.createPairing(input, context: context),
                status: 202
            )
        default:
            break
        }

        let components = path.split(separator: "/").map(String.init)
        if request.method == "GET",
           components.count == 3,
           components[0] == "v1",
           components[1] == "pairings",
           let identifier = UUID(uuidString: components[2]) {
            guard let secret = request.header("x-pairing-secret"), !secret.isEmpty else {
                throw BridgeAPIProblem(status: 401, code: "pairing_secret_required", message: "Missing pairing poll secret.")
            }
            let value = try await backend.pollPairing(
                identifier: identifier,
                pollSecret: secret,
                context: context
            )
            return .json(value, status: value.state == .pending ? 202 : 200)
        }

        guard let token = BridgeRequestSecurity.bearerToken(from: request) else {
            throw BridgeAPIProblem(status: 401, code: "not_authorized", message: "Ask the user to approve this connection on the device first.")
        }
        guard let client = await backend.authorize(token: token, context: context) else {
            if await backend.isTokenBoundToAnotherAddress(token: token, context: context) {
                throw BridgeAPIProblem(
                    status: 401,
                    code: "token_address_mismatch",
                    message: "This token belongs to another network address of this computer. Use the same endpoint address (IPv4 or IPv6) for the whole session, or pair again from this address."
                )
            }
            throw BridgeAPIProblem(status: 401, code: "not_authorized", message: "Ask the user to approve this connection on the device first.")
        }
        try await backend.enforceRequestRateLimit(client: client)

        switch (request.method, path) {
        case ("GET", "/v1/session"):
            return .json(try await backend.session(client: client))
        case ("GET", "/v1/albums"):
            return .json(try await backend.albums(client: client))
        case ("POST", "/v1/metadata-exports"):
            try requireJSON(request)
            let input: BridgeMetadataExportAPIRequest = try decode(
                request.body,
                allowedKeys: [
                    "start",
                    "end_exclusive",
                    "time_zone_identifier",
                    "include_extended_metadata",
                    "allow_icloud_download",
                    "album_identifier",
                    "favorites_only",
                    "exclude_screenshots",
                    "screenshots_only",
                ]
            )
            return .json(try await backend.createMetadataJob(input, client: client), status: 202)
        case ("POST", "/v1/text-searches"):
            try requireJSON(request)
            let input: BridgeTextSearchAPIRequest = try decode(
                request.body,
                allowedKeys: [
                    "query",
                    "queries",
                    "match_mode",
                    "start",
                    "end_exclusive",
                    "time_zone_identifier",
                    "album_identifier",
                    "favorites_only",
                    "screenshots_only",
                    "exclude_screenshots",
                    "allow_icloud_download",
                    "maximum_candidates",
                    "include_snippets",
                ]
            )
            return .json(try await backend.createTextSearchJob(input, client: client), status: 202)
        case ("POST", "/v1/image-exports"):
            try requireJSON(request)
            let input: BridgeImageExportAPIRequest = try decode(
                request.body,
                allowedKeys: [
                    "asset_identifiers",
                    "representation",
                    "maximum_edge_pixels",
                    "allow_icloud_download",
                ]
            )
            return .json(try await backend.createImageJob(input, client: client), status: 202)
        default:
            break
        }

        guard components.count >= 3,
              components[0] == "v1",
              components[1] == "jobs",
              let identifier = UUID(uuidString: components[2])
        else {
            throw BridgeAPIProblem(status: 404, code: "not_found", message: "No such Photo Courier endpoint.")
        }
        if request.method == "DELETE", components.count == 3 {
            return .json(try await backend.cancelJob(identifier: identifier, client: client))
        }
        guard request.method == "GET" else {
            throw BridgeAPIProblem(status: 405, code: "method_not_allowed", message: "This endpoint does not support that HTTP method.")
        }

        if components.count == 3 {
            return .json(try await backend.jobStatus(identifier: identifier, client: client))
        }
        if components.count == 4, components[3] == "result" {
            return fileResponse(try await backend.jobResult(identifier: identifier, client: client))
        }
        if components.count == 4, components[3] == "manifest" {
            return fileResponse(try await backend.jobManifest(identifier: identifier, client: client))
        }
        if components.count == 5,
           components[3] == "files",
           let sequence = Int(components[4]),
           sequence >= 1 {
            return fileResponse(try await backend.jobFile(
                identifier: identifier,
                sequence: sequence,
                client: client
            ))
        }
        throw BridgeAPIProblem(status: 404, code: "not_found", message: "No such Photo Courier endpoint.")
    }

    private func requireJSON(_ request: HTTPRequest) throws {
        guard let contentType = request.header("content-type")?.lowercased(),
              contentType.split(separator: ";", maxSplits: 1).first == "application/json"
        else {
            throw BridgeAPIProblem(
                status: 415,
                code: "unsupported_media_type",
                message: "The request body must be application/json."
            )
        }
    }

    private func decode<T: Decodable>(
        _ data: Data,
        allowedKeys: Set<String>
    ) throws -> T {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw BridgeAPIProblem(status: 400, code: "invalid_json", message: "The JSON body is invalid or missing required fields.")
        }
        guard let dictionary = object as? [String: Any] else {
            throw BridgeAPIProblem(status: 400, code: "invalid_json", message: "The JSON body must be an object.")
        }
        if let unknownKey = Set(dictionary.keys).subtracting(allowedKeys).sorted().first {
            throw BridgeAPIProblem(
                status: 400,
                code: "unknown_field",
                message: "The JSON body contains an unknown field: \(unknownKey)."
            )
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw BridgeAPIProblem(status: 400, code: "invalid_json", message: "The JSON body is invalid or missing required fields.")
        }
    }

    private func fileResponse(_ resource: BridgeDownloadResource) -> HTTPResponse {
        let safeFilename = resource.downloadFilename
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        return HTTPResponse(
            status: 200,
            headers: [
                "Content-Type": resource.contentType,
                "Content-Disposition": "attachment; filename=\"\(safeFilename)\"",
            ],
            body: .file(
                url: resource.fileURL,
                byteCount: resource.byteCount,
                onComplete: resource.onComplete
            )
        )
    }

    private func errorResponse(_ problem: BridgeAPIProblem) -> HTTPResponse {
        .json(
            BridgeAPIErrorResponse(error: .init(code: problem.code, message: problem.message)),
            status: problem.status
        )
    }

    private func secured(_ response: HTTPResponse) -> HTTPResponse {
        var response = response
        response.headers["Cache-Control"] = "no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Content-Security-Policy"] = "default-src 'none'; frame-ancestors 'none'"
        return response
    }
}
