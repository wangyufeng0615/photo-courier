#if canImport(PhotoMetadataAgent)
import Foundation
import ImageIO
import Photos
import UIKit
import XCTest
@testable import PhotoMetadataAgent

@MainActor
final class LocalBridgeControllerTests: XCTestCase {
    private var temporaryDirectory: URL!
    private var workspace: ControllerWorkspace!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalBridgeControllerTests-\(UUID().uuidString)", isDirectory: true)
        workspace = ControllerWorkspace(root: temporaryDirectory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    func testMetadataJobCompletesIsOwnerBoundAndDownloadIsOneShot() async throws {
        try await checkMetadataTransfer(interrupted: false)
    }

    func testInterruptedMetadataTransferDoesNotClaimZeroRecordsWereSent() async throws {
        try await checkMetadataTransfer(interrupted: true)
    }

    private func checkMetadataTransfer(interrupted: Bool) async throws {
        try workspace.beginSession()
        let output = temporaryDirectory.appendingPathComponent("result.jsonl")
        let manifest = temporaryDirectory.appendingPathComponent("manifest.json")
        let data = Data("{\"asset_identifier\":\"asset-1\"}\n".utf8)
        try data.write(to: output)
        try Data("{}".utf8).write(to: manifest)
        let exporter = ControllerMetadataExporter(result: PhotoExportResult(
            requestIdentifier: "fixture",
            fileURL: output,
            manifestURL: manifest,
            exportedCount: 1,
            gpsCount: 0,
            skippedExtendedMetadataCount: 0,
            byteCount: data.count,
            sha256: String(repeating: "a", count: 64)
        ))
        let controller = makeController(metadataExporter: exporter)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }

        let owner = client(scopes: [.metadata])
        let accepted = try controller.createMetadataJob(
            .init(start: "2026-07-24", endExclusive: "2026-07-25"),
            client: owner
        )
        let completed = try await waitForCompletion(accepted.jobIdentifier, controller: controller, client: owner)
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertEqual(controller.transfer?.phase, .awaitingDownload)
        XCTAssertEqual(controller.recentActivities.first?.outcome, .idle)

        let resource = try controller.jobResult(identifier: accepted.jobIdentifier, client: owner)
        XCTAssertEqual(controller.transfer?.phase, .sending)
        XCTAssertEqual(resource.byteCount, data.count)
        XCTAssertThrowsError(try controller.jobResult(identifier: accepted.jobIdentifier, client: owner)) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "export_consumed")
        }
        resource.onComplete(.init(bytesSent: interrupted ? data.count / 2 : data.count, expectedBytes: data.count,
                                  reason: interrupted ? .connectionClosed : .completed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try await waitForActivity(accepted.jobIdentifier, in: controller, outcome: interrupted ? .failed : .succeeded, delivered: [])
        XCTAssertEqual(controller.transfer?.phase, interrupted ? .interrupted : .finished)
        if interrupted {
            XCTAssertEqual(controller.recentActivities.first?.summary, String(localized: "Photo details transfer interrupted. Some records may have been sent."))
        } else {
            XCTAssertEqual(controller.transfer?.completed, 1)
        }

        XCTAssertThrowsError(try controller.jobResult(
            identifier: accepted.jobIdentifier,
            client: client(scopes: [.metadata])
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "job_not_owned")
        }
    }

    func testScopeIsRequiredBeforeExporterRuns() throws {
        let controller = makeController()
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }

        XCTAssertThrowsError(try controller.createMetadataJob(
            .init(start: "2026-07-24", endExclusive: "2026-07-25"),
            client: client(scopes: [.preview])
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "scope_not_granted")
        }
        XCTAssertThrowsError(try controller.createImageJob(
            .init(assetIdentifiers: ["asset-1"], representation: .original),
            client: client(scopes: [.preview])
        )) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "scope_not_granted")
        }
    }

    func testApprovedClientRequestRateLimitReturnsStable429() throws {
        let limiter = BridgeRateLimiter(limit: 1, interval: 60)
        let controller = makeController(authenticatedRequestRateLimiter: limiter)
        let approvedClient = client(scopes: [.metadata])

        XCTAssertNoThrow(try controller.enforceRequestRateLimit(client: approvedClient))
        XCTAssertThrowsError(try controller.enforceRequestRateLimit(client: approvedClient)) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.status, 429)
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "request_rate_limited")
        }
    }

    func testLeavingForegroundRevokesPairingTokenAndDeletesWorkspace() async throws {
        let sessionManager = BridgeSessionManager(random: ControllerRandom(tokens: [
            "pairing-secret-for-controller-test",
            "access-token-for-controller-test-1234567890",
        ]))
        let controller = makeController(sessionManager: sessionManager)
        controller.setApplicationActive(true)
        try await waitForBridgeReady(controller)
        let context = BridgeRequestContext(
            remoteAddress: "127.0.0.1",
            localAddress: "127.0.0.1",
            localPort: controller.endpointInfo?.port ?? 0
        )
        let created = try controller.createPairing(
            .init(clientName: "Codex", requestedScopes: [.metadata]),
            context: context
        )
        controller.approvePairing(try XCTUnwrap(controller.pendingPairings.first))
        let token = try XCTUnwrap(controller.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).accessToken)
        XCTAssertNotNil(controller.authorize(token: token, context: context))

        let privateFile = temporaryDirectory.appendingPathComponent("private.jpg")
        try Data("private".utf8).write(to: privateFile)
        controller.setApplicationActive(false)

        XCTAssertNil(controller.authorize(token: token, context: context))
        XCTAssertEqual(controller.serverState, .stopped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateFile.path))
    }

    func testLosingPhotoPermissionRevokesActiveSessionsWhileStayingReadyForPickerOnlyMode() async throws {
        let sessionManager = BridgeSessionManager(random: ControllerRandom(tokens: [
            "pairing-secret-revoke-test",
            "access-token-revoke-test-1234567890123456789",
        ]))
        let exporter = ControllerMetadataExporter(status: .authorized)
        let controller = makeController(metadataExporter: exporter, sessionManager: sessionManager)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }
        try await waitForBridgeReady(controller)

        let context = BridgeRequestContext(
            remoteAddress: "127.0.0.1",
            localAddress: "127.0.0.1",
            localPort: controller.endpointInfo?.port ?? 0
        )
        let created = try controller.createPairing(
            .init(clientName: "Codex", requestedScopes: [.metadata]),
            context: context
        )
        controller.approvePairing(try XCTUnwrap(controller.pendingPairings.first))
        let token = try XCTUnwrap(controller.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).accessToken)
        XCTAssertNotNil(controller.authorize(token: token, context: context))

        exporter.status = .denied
        controller.refreshPhotoAccessStatus()

        XCTAssertEqual(controller.photoAccessStatus, .denied)
        XCTAssertEqual(controller.connectedAgentCount, 0)
        XCTAssertNil(controller.authorize(token: token, context: context))
        XCTAssertTrue(controller.isReadyForAgents)
    }

    func testPhotoAuthorizationStatusMappingCoversAllSystemStates() {
        XCTAssertEqual(PhotoMetadataExporter.mapAuthorizationStatus(.notDetermined), .notDetermined)
        XCTAssertEqual(PhotoMetadataExporter.mapAuthorizationStatus(.limited), .limited)
        XCTAssertEqual(PhotoMetadataExporter.mapAuthorizationStatus(.authorized), .authorized)
        XCTAssertEqual(PhotoMetadataExporter.mapAuthorizationStatus(.denied), .denied)
        XCTAssertEqual(PhotoMetadataExporter.mapAuthorizationStatus(.restricted), .denied)
    }

    func testImageJobWithSkippedPhotosSucceedsAndListsThem() async throws {
        try workspace.beginSession()
        let directory = temporaryDirectory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("0001.jpg")
        try Data("jpeg".utf8).write(to: file)
        let skipped = PhotoImageExportError.imageDataUnavailable("asset-2")
        let exporter = ControllerImageExporter(result: PhotoImageExportResult(
            requestIdentifier: "fixture",
            directoryURL: directory,
            manifestURL: directory.appendingPathComponent("manifest.json"),
            items: [PhotoImageExportItem(
                assetIdentifier: "asset-1",
                filename: "0001.jpg",
                uniformTypeIdentifier: "public.jpeg",
                pixelWidth: 10,
                pixelHeight: 10,
                byteCount: 4,
                sha256: String(repeating: "b", count: 64)
            )],
            failures: [PhotoImageExportFailure(
                assetIdentifier: "asset-2",
                code: skipped.code,
                message: skipped.localizedDescription
            )]
        ))
        let controller = makeController(imageExporter: exporter)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }

        let owner = client(scopes: [.preview])
        let accepted = try controller.createImageJob(
            .init(assetIdentifiers: ["asset-1", "asset-2"], representation: .preview, maximumEdgePixels: 1_600),
            client: owner
        )
        let completed = try await waitForCompletion(accepted.jobIdentifier, controller: controller, client: owner)
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertEqual(completed.files?.map(\.assetIdentifier), ["asset-1"])
        XCTAssertEqual(completed.failedItems, [BridgeJobFailedItemResponse(
            assetIdentifier: "asset-2",
            code: "image_data_unavailable",
            message: skipped.localizedDescription
        )])
        XCTAssertNil(completed.errorCode)

        let download = try controller.jobFile(identifier: accepted.jobIdentifier, sequence: 1, client: owner)
        download.onComplete(.init(bytesSent: 4, expectedBytes: 4, reason: .completed))
        try await waitForActivity(accepted.jobIdentifier, in: controller, outcome: .succeeded, delivered: ["asset-1"])
        XCTAssertEqual(controller.transfer?.phase, .finished)
        XCTAssertEqual(controller.transfer?.total, 1)
    }

    func testImageHistoryKeepsOnlyCompleteDownloadsAfterInterruption() async throws {
        try workspace.beginSession()
        let identifiers = ["first", "second", "third"]
        let data = Data("jpeg".utf8)
        let items = try identifiers.map { identifier in
            let filename = "\(identifier).jpg"
            try data.write(to: temporaryDirectory.appendingPathComponent(filename))
            return PhotoImageExportItem(
                assetIdentifier: identifier, filename: filename, uniformTypeIdentifier: "public.jpeg",
                pixelWidth: 10, pixelHeight: 10, byteCount: data.count, sha256: String(repeating: "b", count: 64)
            )
        }
        let exporter = ControllerImageExporter(result: PhotoImageExportResult(
            requestIdentifier: "fixture", directoryURL: temporaryDirectory,
            manifestURL: temporaryDirectory.appendingPathComponent("manifest.json"), items: items, failures: []
        ))
        let controller = makeController(imageExporter: exporter)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }
        let owner = client(scopes: [.preview])
        let job = try controller.createImageJob(.init(assetIdentifiers: identifiers, representation: .preview), client: owner)
        _ = try await waitForCompletion(job.jobIdentifier, controller: controller, client: owner)
        try await waitForActivity(job.jobIdentifier, in: controller, outcome: .idle, delivered: [])
        XCTAssertEqual(controller.transfer?.phase, .awaitingDownload)
        XCTAssertEqual(controller.transfer?.completed, 0)

        let third = try controller.jobFile(identifier: job.jobIdentifier, sequence: 3, client: owner)
        XCTAssertEqual(controller.transfer?.phase, .sending)
        third.onComplete(.init(bytesSent: data.count, expectedBytes: data.count, reason: .completed))
        try await waitForActivity(job.jobIdentifier, in: controller, outcome: .idle, delivered: ["third"])
        XCTAssertEqual(controller.transfer?.phase, .awaitingDownload)
        XCTAssertEqual(controller.transfer?.completed, 1)

        let second = try controller.jobFile(identifier: job.jobIdentifier, sequence: 2, client: owner)
        second.onComplete(.init(bytesSent: 2, expectedBytes: data.count, reason: .connectionClosed))
        try await waitForActivity(job.jobIdentifier, in: controller, outcome: .failed, delivered: ["third"])
        XCTAssertEqual(controller.transfer?.phase, .interrupted)
        XCTAssertEqual(controller.transfer?.completed, 1)
        XCTAssertThrowsError(try controller.jobFile(identifier: job.jobIdentifier, sequence: 2, client: owner)) {
            XCTAssertEqual(($0 as? BridgeAPIProblem)?.code, "export_consumed")
        }

        let first = try controller.jobFile(identifier: job.jobIdentifier, sequence: 1, client: owner)
        first.onComplete(.init(bytesSent: data.count, expectedBytes: data.count, reason: .completed))
        try await waitForActivity(job.jobIdentifier, in: controller, outcome: .failed, delivered: ["first", "third"])
        XCTAssertEqual(controller.transfer?.phase, .interrupted)
        XCTAssertEqual(controller.transfer?.completed, 2)
        XCTAssertEqual(controller.transfer?.total, 3)
    }

    func testPickedPhotosLimitImageJobsAndHideAlbums() async throws {
        try workspace.beginSession()
        let exporter = CapturingImageExporter()
        let controller = makeController(imageExporter: exporter)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }
        let owner = client(scopes: [.metadata, .preview])

        XCTAssertNil(try controller.session(client: owner).selectedPhotoCount)
        controller.setPickedPhotos(["a", "b", "a"])
        XCTAssertEqual(controller.pickedAssetIdentifiers, ["a", "b"])
        XCTAssertEqual(try controller.session(client: owner).selectedPhotoCount, 2)
        let albums = try await controller.albums(client: owner).albums
        XCTAssertEqual(albums, [])

        let accepted = try controller.createImageJob(
            .init(assetIdentifiers: ["a", "c"], representation: .preview, maximumEdgePixels: 1_600),
            client: owner
        )
        _ = try await waitForCompletion(accepted.jobIdentifier, controller: controller, client: owner)
        XCTAssertEqual(exporter.lastRequest?.allowedIdentifiers, ["a", "b"])

        // Leaving the foreground ends the pick together with the session.
        controller.setApplicationActive(false)
        XCTAssertEqual(controller.pickedAssetIdentifiers, [])
    }

    func testFailedJobsDoNotUseUpTheSessionAllowance() async throws {
        try workspace.beginSession()
        let controller = makeController()
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }
        let owner = client(scopes: [.preview])
        // The default fixture exporter fails every image job.
        for _ in 0...LocalBridgeContract.maximumJobsPerSession {
            let accepted = try controller.createImageJob(
                .init(assetIdentifiers: ["asset-1"], representation: .preview, maximumEdgePixels: 1_600),
                client: owner
            )
            let finished = try await waitForCompletion(accepted.jobIdentifier, controller: controller, client: owner)
            XCTAssertEqual(finished.state, .failed)
        }
    }

    func testReadHistoryFailureUsesLocalizedSummaryInsteadOfAgentMessage() {
        let agentMessage = PhotoExportError.noPhotos.localizedDescription
        let summary = LocalBridgeController.activityFailureSummary(code: PhotoExportError.noPhotos.code)
        let fallback = LocalBridgeController.activityFailureSummary(code: "something_new")
        XCTAssertNotEqual(summary, agentMessage)
        XCTAssertFalse(summary.isEmpty)
        XCTAssertNotEqual(summary, fallback)
        XCTAssertEqual(fallback, String(localized: "Couldn't finish this request"))
    }

    func testDisconnectAgentsRevokesTokensCleansWorkspaceAndKeepsListenerReady() async throws {
        let sessionManager = BridgeSessionManager(random: ControllerRandom(tokens: [
            "pairing-secret-for-disconnect-test",
            "access-token-for-disconnect-test-1234567890",
        ]))
        let controller = makeController(sessionManager: sessionManager)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }
        try await waitForBridgeReady(controller)
        let port = try XCTUnwrap(controller.endpointInfo?.port)

        let context = BridgeRequestContext(remoteAddress: "127.0.0.1", localAddress: "127.0.0.1", localPort: port)
        let created = try controller.createPairing(
            .init(clientName: "Codex", requestedScopes: [.metadata]),
            context: context
        )
        controller.approvePairing(try XCTUnwrap(controller.pendingPairings.first))
        let token = try XCTUnwrap(controller.pollPairing(
            identifier: created.pairingIdentifier,
            pollSecret: created.pollSecret,
            context: context
        ).accessToken)
        XCTAssertEqual(controller.connectedAgentCount, 1)
        controller.setPickedPhotos(["picked-1"])

        let tempFile = temporaryDirectory.appendingPathComponent("in-flight.jpg")
        try Data("image".utf8).write(to: tempFile)

        controller.disconnectAgents()

        XCTAssertEqual(controller.connectedAgentCount, 0)
        XCTAssertTrue(controller.connectedAgentNames.isEmpty)
        XCTAssertNil(controller.authorize(token: token, context: context))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempFile.path))
        XCTAssertTrue(controller.isReadyForAgents)
        XCTAssertEqual(controller.endpointInfo?.port, port)
        XCTAssertEqual(controller.pickedAssetIdentifiers, ["picked-1"])
        XCTAssertEqual(controller.recentActivities.first?.summary, String(localized: "Disconnected"))
    }

    func testAlbumsReturnsExporterAlbumsWhenNoPhotosArePicked() async throws {
        let exporter = ControllerMetadataExporter(albums: [
            BridgeAlbumResponse(albumIdentifier: "album-1", title: "Trips", photoCount: 12),
        ])
        let controller = makeController(metadataExporter: exporter)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }

        let owner = client(scopes: [.metadata])
        let response = try await controller.albums(client: owner)
        XCTAssertEqual(response.albums.count, 1)
        XCTAssertEqual(response.albums.first?.title, "Trips")
    }


    func testOriginalAndLargePreviewExportsRequireSecondaryConfirmation() async throws {
        try workspace.beginSession()
        let directory = temporaryDirectory.appendingPathComponent("confirm-images", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("0001.jpg")
        try Data("jpeg".utf8).write(to: file)
        let exporter = ControllerImageExporter(result: PhotoImageExportResult(
            requestIdentifier: "fixture",
            directoryURL: directory,
            manifestURL: directory.appendingPathComponent("manifest.json"),
            items: [PhotoImageExportItem(
                assetIdentifier: "asset-1",
                filename: "0001.jpg",
                originalFilename: "IMG_0001.JPG",
                uniformTypeIdentifier: "public.jpeg",
                pixelWidth: 100,
                pixelHeight: 100,
                byteCount: 4,
                sha256: String(repeating: "a", count: 64)
            )]
        ))
        let controller = makeController(imageExporter: exporter)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }

        let owner = client(scopes: [.preview, .original])

        // 1. Original export pauses for confirmation and succeeds after approval.
        let origJob = try controller.createImageJob(
            .init(assetIdentifiers: ["asset-1"], representation: .original),
            client: owner
        )
        XCTAssertEqual(origJob.state, .queued)
        XCTAssertEqual(origJob.awaitingConfirmation, true)
        XCTAssertEqual(controller.pendingConfirmations.count, 1)

        controller.approveConfirmation(try XCTUnwrap(controller.pendingConfirmations.first))
        let completed = try await waitForCompletion(origJob.jobIdentifier, controller: controller, client: owner)
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertNil(completed.awaitingConfirmation)

        // 2. Preview batch over 20 photos pauses for confirmation and fails with user_denied when declined.
        let ids = (1...21).map { "asset-\($0)" }
        let bulkJob = try controller.createImageJob(
            .init(assetIdentifiers: ids, representation: .preview),
            client: owner
        )
        XCTAssertEqual(bulkJob.state, .queued)
        XCTAssertEqual(bulkJob.awaitingConfirmation, true)
        XCTAssertEqual(controller.pendingConfirmations.count, 1)

        controller.denyConfirmation(try XCTUnwrap(controller.pendingConfirmations.first))
        let denied = try controller.jobStatus(identifier: bulkJob.jobIdentifier, client: owner)
        XCTAssertEqual(denied.state, .failed)
        XCTAssertEqual(denied.errorCode, "user_denied")
    }

    func testTextSearchJobAndLocationScopeGating() async throws {
        try workspace.beginSession()
        let output = temporaryDirectory.appendingPathComponent("ocr.jsonl")
        let manifest = temporaryDirectory.appendingPathComponent("ocr.manifest.json")
        let payload = Data("{\"asset_identifier\":\"asset-1\",\"matched_text_snippets\":[\"Invoice #42\"]}\n".utf8)
        try payload.write(to: output)
        try Data("{}".utf8).write(to: manifest)

        let searcher = ControllerTextSearcher(result: PhotoExportResult(
            requestIdentifier: "ocr",
            fileURL: output,
            manifestURL: manifest,
            exportedCount: 1,
            gpsCount: 0,
            skippedExtendedMetadataCount: 0,
            byteCount: payload.count,
            sha256: String(repeating: "b", count: 64),
            scannedCount: 42,
            truncated: true
        ))
        let controller = makeController(textSearcher: searcher)
        controller.setApplicationActive(true)
        defer { controller.setApplicationActive(false) }

        let owner = client(scopes: [.metadata])
        let accepted = try controller.createTextSearchJob(
            .init(query: "Invoice", start: "2026-11-01", endExclusive: "2026-11-30"),
            client: owner
        )
        let completed = try await waitForCompletion(accepted.jobIdentifier, controller: controller, client: owner)
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertEqual(completed.kind, .textSearch)
        XCTAssertEqual(completed.scannedCount, 42)
        XCTAssertEqual(completed.truncated, true)
        XCTAssertEqual(searcher.lastRequest?.includeLocation, false)

        let locationOwner = client(scopes: [.metadata, .location])
        let acceptedLoc = try controller.createTextSearchJob(
            .init(query: "Invoice", start: "2026-11-01", endExclusive: "2026-11-30"),
            client: locationOwner
        )
        _ = try await waitForCompletion(acceptedLoc.jobIdentifier, controller: controller, client: locationOwner)
        XCTAssertEqual(searcher.lastRequest?.includeLocation, true)
    }

    func testPermissionlessPickerStoreExportsMetadataAndPreviewAndStripsGPS() async throws {
        try workspace.beginSession()
        let pickedRoot = temporaryDirectory.appendingPathComponent("picked-store", isDirectory: true)
        let pickedStore = PickedPhotoStore(rootDirectory: pickedRoot)
        let metadataExporter = PhotoMetadataExporter(workspace: workspace, pickedStore: pickedStore)
        let imageExporter = PhotoImageExporter(workspace: workspace, pickedStore: pickedStore)

        // Synthesize a real JPEG containing a GPS EXIF dictionary.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let uiImage = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let mutableData = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(mutableData, "public.jpeg" as CFString, 1, nil))
        let gpsProps: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 35.6762,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 139.6503,
                kCGImagePropertyGPSLongitudeRef: "E",
            ]
        ]
        CGImageDestinationAddImage(dest, try XCTUnwrap(uiImage.cgImage), gpsProps as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let jpegWithGPS = mutableData as Data

        // Verify ImageMetadataReader strips {GPS} when includeLocation is false and keeps it when true.
        let reader = ImageMetadataReader()
        let stripped = try reader.read(data: jpegWithGPS, includeLocation: false)
        if case .object(let dict) = stripped.rawMetadata {
            XCTAssertNil(dict["{GPS}"])
        }
        let kept = try reader.read(data: jpegWithGPS, includeLocation: true)
        if case .object(let dict) = kept.rawMetadata {
            XCTAssertNotNil(dict["{GPS}"])
        }

        // Verify permissionless picker mode works end-to-end with status = .notDetermined.
        let mockMeta = ControllerMetadataExporter(status: .notDetermined)
        let controller = makeController(metadataExporter: mockMeta, pickedStore: pickedStore)
        controller.setApplicationActive(true)
        try await waitForBridgeReady(controller)
        let owner = client(scopes: [.metadata, .preview])
        let sessionBefore = try controller.session(client: owner)
        XCTAssertEqual(sessionBefore.libraryAccess, "picked_only")
        XCTAssertNil(sessionBefore.selectedPhotoCount)

        // No library access and no picked photos -> 403 photo_permission_required.
        XCTAssertThrowsError(try controller.createMetadataJob(.init(), client: owner)) { error in
            XCTAssertEqual((error as? BridgeAPIProblem)?.code, "photo_permission_required")
        }

        controller.setPickedPayloads([(data: jpegWithGPS, contentType: .jpeg)])
        XCTAssertEqual(controller.pickedAssetIdentifiers.count, 1)
        let pickedID = try XCTUnwrap(controller.pickedAssetIdentifiers.first)
        XCTAssertTrue(PickedPhotoStore.isPickedIdentifier(pickedID))
        XCTAssertNotNil(controller.pickedThumbnail(for: pickedID))

        // Export metadata from picked photo with includeLocation = false -> 0 GPS.
        let metaRes = try await metadataExporter.export(request: PhotoExportRequest(
            requestIdentifier: "picked-meta",
            startDate: nil,
            endDateExclusive: nil,
            format: .jsonl,
            includeExtendedMetadata: true,
            includeLocation: false,
            restrictedToIdentifiers: [pickedID]
        ))
        XCTAssertEqual(metaRes.exportedCount, 1)
        XCTAssertEqual(metaRes.gpsCount, 0)

        // Export preview from picked photo -> EXIF-free JPEG.
        let imgRes = try await imageExporter.export(request: PhotoImageExportRequest(
            requestIdentifier: "picked-img",
            assetIdentifiers: [pickedID],
            representation: .preview,
            maximumEdgePixels: 512,
            allowedIdentifiers: [pickedID]
        ))
        XCTAssertEqual(imgRes.items.count, 1)

        // Leaving foreground wipes picked files completely.
        controller.setApplicationActive(false)
        XCTAssertTrue(controller.pickedAssetIdentifiers.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pickedRoot.path))
    }


    func testRealOnDeviceVisionOCRMatchesTextAndExcludesUnmatchedPhotos() async throws {
        try workspace.beginSession()
        let pickedRoot = temporaryDirectory.appendingPathComponent("ocr-picked", isDirectory: true)
        let pickedStore = PickedPhotoStore(rootDirectory: pickedRoot)
        let searcher = OnDeviceTextSearcher(workspace: workspace, pickedStore: pickedStore)

        // Render two real images: one with clear printed text, one blank.
        let textImg = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 240)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 240))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 48),
                .foregroundColor: UIColor.black,
            ]
            NSString(string: "INVOICE 98765").draw(at: CGPoint(x: 40, y: 80), withAttributes: attrs)
        }
        let blankImg = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300)).image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        let ids = try pickedStore.replace(with: [
            (data: try XCTUnwrap(textImg.pngData()), contentType: .png),
            (data: try XCTUnwrap(blankImg.pngData()), contentType: .png),
        ])
        XCTAssertEqual(ids.count, 2)

        let result = try await searcher.search(request: PhotoTextSearchRequest(
            requestIdentifier: "ocr-live",
            queries: ["invoice"],
            matchMode: .any,
            startDate: nil,
            endDateExclusive: nil,
            includeLocation: false,
            restrictedToIdentifiers: ids,
            maximumCandidates: 10,
            includeSnippets: true
        ))
        XCTAssertEqual(result.scannedCount, 2)
        XCTAssertEqual(result.truncated, false)
        XCTAssertEqual(result.exportedCount, 1)

        let jsonl = try String(contentsOf: result.fileURL, encoding: .utf8)
        XCTAssertTrue(jsonl.contains(ids[0]))
        XCTAssertFalse(jsonl.contains(ids[1]))
        XCTAssertTrue(jsonl.localizedCaseInsensitiveContains("INVOICE"))
    }

    private func makeController(
        metadataExporter: any PhotoMetadataExporting = ControllerMetadataExporter(),
        imageExporter: any PhotoImageExporting = ControllerImageExporter(),
        textSearcher: any PhotoTextSearching = ControllerTextSearcher(),
        pickedStore: PickedPhotoStore? = nil,
        sessionManager: BridgeSessionManager? = nil,
        authenticatedRequestRateLimiter: BridgeRateLimiter? = nil
    ) -> LocalBridgeController {
        LocalBridgeController(
            metadataExporter: metadataExporter,
            imageExporter: imageExporter,
            textSearcher: textSearcher,
            pickedStore: pickedStore ?? PickedPhotoStore(rootDirectory: temporaryDirectory.appendingPathComponent("picked", isDirectory: true)),
            workspace: workspace,
            sessionManager: sessionManager,
            authenticatedRequestRateLimiter: authenticatedRequestRateLimiter,
            serverConfiguration: .loopbackTest
        )
    }

    private func client(scopes: Set<BridgeAccessScope>) -> BridgeAuthorizedClient {
        BridgeAuthorizedClient(
            identifier: UUID(),
            displayName: "Codex",
            remoteAddress: "127.0.0.1",
            scopes: scopes
        )
    }

    private func waitForCompletion(
        _ identifier: UUID,
        controller: LocalBridgeController,
        client: BridgeAuthorizedClient
    ) async throws -> BridgeJobStatusResponse {
        for _ in 0..<100 {
            let status = try controller.jobStatus(identifier: identifier, client: client)
            if ![BridgeJobState.queued, .running].contains(status.state) { return status }
            await Task.yield()
        }
        XCTFail("Job did not complete")
        return try controller.jobStatus(identifier: identifier, client: client)
    }

    private func waitForActivity(
        _ identifier: UUID,
        in controller: LocalBridgeController,
        outcome: BridgeRecentActivity.Outcome,
        delivered: [String]
    ) async throws {
        for _ in 0..<100 {
            if let activity = controller.recentActivities.first(where: { $0.id == identifier }),
               activity.outcome == outcome, activity.assetIdentifiers == delivered {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let activity = try XCTUnwrap(controller.recentActivities.first { $0.id == identifier })
        XCTAssertEqual(activity.outcome, outcome)
        XCTAssertEqual(activity.assetIdentifiers, delivered)
    }

    private func waitForBridgeReady(_ controller: LocalBridgeController) async throws {
        for _ in 0..<100 {
            if controller.isReadyForAgents { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Bridge did not become ready")
    }
}

private final class ControllerWorkspace: ExportWorkspaceProviding, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root }
    func beginSession() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func currentSessionDirectory() throws -> URL { root }
    func endSession() { try? FileManager.default.removeItem(at: root) }
    func consume(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

private final class ControllerMetadataExporter: PhotoMetadataExporting, @unchecked Sendable {
    var result: PhotoExportResult?
    var status: PhotoAccessStatus
    var albumList: [BridgeAlbumResponse]
    init(
        result: PhotoExportResult? = nil,
        status: PhotoAccessStatus = .authorized,
        albums: [BridgeAlbumResponse] = []
    ) {
        self.result = result
        self.status = status
        self.albumList = albums
    }
    func albums() async -> [BridgeAlbumResponse] { albumList }
    func accessStatus() -> PhotoAccessStatus { status }
    func requestAccess() async -> PhotoAccessStatus { status }
    func export(
        request: PhotoExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoExportResult {
        progress?(1, 1)
        guard var result else { throw PhotoExportError.noPhotos }
        result.requestIdentifier = request.requestIdentifier
        return result
    }
}

private final class ControllerImageExporter: PhotoImageExporting, @unchecked Sendable {
    var result: PhotoImageExportResult?
    init(result: PhotoImageExportResult? = nil) { self.result = result }
    func export(
        request: PhotoImageExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoImageExportResult {
        guard let result else { throw PhotoImageExportError.assetNotFound("fixture") }
        return result
    }
}

private final class CapturingImageExporter: PhotoImageExporting, @unchecked Sendable {
    var lastRequest: PhotoImageExportRequest?
    func export(
        request: PhotoImageExportRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoImageExportResult {
        lastRequest = request
        throw PhotoImageExportError.notSelected("c")
    }
}

private final class ControllerRandom: BridgeRandomGenerating, @unchecked Sendable {
    private var tokens: [String]
    init(tokens: [String]) { self.tokens = tokens }
    func token(byteCount: Int) throws -> String {
        guard !tokens.isEmpty else {
            throw BridgeAPIProblem(status: 500, code: "fixture_exhausted", message: "fixture exhausted")
        }
        return tokens.removeFirst()
    }
}
private final class ControllerTextSearcher: PhotoTextSearching, @unchecked Sendable {
    var result: PhotoExportResult?
    var lastRequest: PhotoTextSearchRequest?
    init(result: PhotoExportResult? = nil) { self.result = result }
    func search(
        request: PhotoTextSearchRequest,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> PhotoExportResult {
        lastRequest = request
        progress?(1, 1)
        guard var result else { throw PhotoExportError.noPhotos }
        result.requestIdentifier = request.requestIdentifier
        return result
    }
}
#endif
