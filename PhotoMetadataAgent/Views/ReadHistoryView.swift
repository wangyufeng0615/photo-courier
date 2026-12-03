import Photos
import SwiftUI
import UIKit

struct ReadHistoryView: View {
    let bridge: LocalBridgeController
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmsClear = false

    var body: some View {
        Group {
            if bridge.recentActivities.isEmpty {
                ContentUnavailableView(
                    "No Read History",
                    systemImage: "clock",
                    description: Text("Agent requests will show up here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
            } else {
                List {
                    Section {
                        ForEach(bridge.recentActivities) { activity in
                            if activity.assetIdentifiers.isEmpty {
                                HistoryRow(activity: activity)
                            } else {
                                NavigationLink {
                                    SharedPhotosView(bridge: bridge, activityIdentifier: activity.id)
                                } label: {
                                    HistoryRow(activity: activity)
                                }
                            }
                        }
                    } footer: {
                        Text("History is kept only while the app is open and is cleared when you leave.")
                            .foregroundStyle(Color.supportingText)
                    }
                }
                .listStyle(.insetGrouped)
                // The history stays while the app is merely inactive (the app switcher, Control
                // Center), so it is hidden then: the app switcher snapshot shows none of it.
                .opacity(scenePhase == .active ? 1 : 0)
            }
        }
        .navigationTitle("Agent Read History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) { confirmsClear = true } label: {
                    // The system red on the toolbar glass falls below 4.5:1 in light mode.
                    Text("Clear").foregroundStyle(bridge.recentActivities.isEmpty ? Color.secondary : Color.destructiveText)
                }
                    .disabled(bridge.recentActivities.isEmpty)
                    // Attached here so the iOS 26 popover points at the button that opened it.
                    .confirmationDialog("Clear Read History?", isPresented: $confirmsClear, titleVisibility: .visible) {
                        Button("Clear History", role: .destructive) {
                            withAnimation { bridge.clearActivityHistory() }
                        }
                    }
            }
        }
    }
}

private struct HistoryRow: View {
    let activity: BridgeRecentActivity
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activity.summary)
                    Text("\(activity.clientName) · \(activity.timestamp, style: .time)")
                        .font(.footnote)
                        .foregroundStyle(Color.supportingText)
                }
                .fixedSize(horizontal: false, vertical: true)
                if !activity.assetIdentifiers.isEmpty {
                    thumbnailStrip
                        .opacity(scenePhase == .active ? 1 : 0)
                }
            }
            // Take the whole row, so the text wraps at the row's width and not the strip's.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(
            activity.assetIdentifiers.isEmpty
                ? Text("")
                : Text("Double-tap to view \(activity.assetIdentifiers.count) photos")
        )
    }

    /// Fits up to 5 thumbnails on standard widths and gracefully narrows on compact screens
    /// or large Dynamic Type sizes so the "+N" badge never truncates.
    private var thumbnailStrip: some View {
        ViewThatFits(in: .horizontal) {
            strip(maxVisible: 5)
            strip(maxVisible: 4)
            strip(maxVisible: 3)
        }
    }

    private func strip(maxVisible: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(activity.assetIdentifiers.prefix(maxVisible), id: \.self) { identifier in
                PhotoThumbnail(assetIdentifier: identifier, side: 36)
            }
            let more = activity.assetIdentifiers.count - maxVisible
            if more > 0 {
                Text(verbatim: "+\(more)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: 36, height: 36)
                    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 6))
            }
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch activity.outcome {
        case .idle:
            Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
        case .pending:
            ProgressView()
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.statusGreen)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.statusOrange)
        case .denied:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }
    }
}

/// Every photo one request delivered, as an edge-aligned square grid with tap-to-preview.
private struct SharedPhotosView: View {
    let bridge: LocalBridgeController
    let activityIdentifier: UUID
    @Environment(\.scenePhase) private var scenePhase
    @State private var assetsByIdentifier: [String: PHAsset] = [:]
    @State private var previewIdentifier: IdentifiableAsset?

    private var activity: BridgeRecentActivity? {
        bridge.recentActivities.first { $0.id == activityIdentifier }
    }

    private var identifiers: [String] {
        activity?.assetIdentifiers ?? []
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 4)], spacing: 4) {
                ForEach(identifiers, id: \.self) { identifier in
                    Button {
                        previewIdentifier = IdentifiableAsset(id: identifier)
                    } label: {
                        PhotoThumbnail(
                            assetIdentifier: identifier,
                            asset: assetsByIdentifier[identifier],
                            side: nil
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
            // Covered whenever the app is not frontmost, so the app switcher snapshot shows no photos.
            .opacity(scenePhase == .active ? 1 : 0)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(activity?.summary ?? String(localized: "Agent Read History"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: identifiers) {
            assetsByIdentifier = await LocalPhotoAssetLoader.fetchAssets(identifiers: identifiers)
        }
        .sheet(item: $previewIdentifier) { selected in
            PhotoPreviewSheet(
                assetIdentifier: selected.id,
                asset: assetsByIdentifier[selected.id]
            )
        }
    }
}

private struct IdentifiableAsset: Identifiable {
    let id: String
}

/// A square thumbnail of a photo the agent received. Loads only what is already on the
/// device, supports cancellation, and never keeps the image beyond the view.
private struct PhotoThumbnail: View {
    let assetIdentifier: String
    var asset: PHAsset? = nil
    /// Pass a fixed point size for compact strips, or `nil` to fill an adaptive grid cell.
    let side: CGFloat?
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let side {
                Color(.tertiarySystemFill)
                    .frame(width: side, height: side)
            } else {
                Color(.tertiarySystemFill)
                    .aspectRatio(1, contentMode: .fit)
            }
        }
        .overlay {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .clipped()
        .clipShape(.rect(cornerRadius: 6))
        .task(id: assetIdentifier) {
            let targetSide = side ?? 160
            image = await LocalPhotoAssetLoader.loadImage(
                assetIdentifier: assetIdentifier,
                asset: asset,
                targetSize: CGSize(width: targetSide * displayScale, height: targetSide * displayScale),
                contentMode: .aspectFill
            )
        }
        .accessibilityHidden(side != nil)
    }
}

/// Full-screen read-only preview for checking exactly which photo an agent received.
private struct PhotoPreviewSheet: View {
    let assetIdentifier: String
    let asset: PHAsset?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @State private var image: UIImage?

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    if scenePhase == .active {
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .padding(12)
                        } else {
                            ProgressView()
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: assetIdentifier) {
                    let maxDimension = max(max(proxy.size.width, proxy.size.height), 400) * displayScale
                    image = await LocalPhotoAssetLoader.loadImage(
                        assetIdentifier: assetIdentifier,
                        asset: asset,
                        targetSize: CGSize(width: maxDimension, height: maxDimension),
                        contentMode: .aspectFit
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// Safe, cancellable on-device image loader for read-history thumbnails and previews.
/// Uses `PhotoRequestState` so a duplicate Photos callback can never double-resume a continuation.
private enum LocalPhotoAssetLoader {
    private enum LoadError: Error { case unavailable }

    static func fetchAssets(identifiers: [String]) async -> [String: PHAsset] {
        let libraryIDs = identifiers.filter { !PickedPhotoStore.isPickedIdentifier($0) }
        guard !libraryIDs.isEmpty else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            let result = PHAsset.fetchAssets(withLocalIdentifiers: libraryIDs, options: nil)
            var map: [String: PHAsset] = [:]
            result.enumerateObjects { asset, _, _ in
                map[asset.localIdentifier] = asset
            }
            return map
        }.value
    }

    static func loadImage(
        assetIdentifier: String,
        asset: PHAsset?,
        targetSize: CGSize,
        contentMode: PHImageContentMode
    ) async -> UIImage? {
        if PickedPhotoStore.isPickedIdentifier(assetIdentifier) {
            let edge = Int(max(targetSize.width, targetSize.height))
            if edge <= 240, let thumb = PickedPhotoStore.shared.thumbnail(for: assetIdentifier) {
                return thumb
            }
            return await Task.detached(priority: .userInitiated) {
                PickedPhotoStore.shared.previewUIImage(for: assetIdentifier, maximumEdgePixels: edge)
            }.value
        }
        let resolvedAsset: PHAsset?
        if let asset {
            resolvedAsset = asset
        } else {
            resolvedAsset = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject
            }.value
        }
        guard let resolvedAsset, !Task.isCancelled else { return nil }

        let state = PhotoRequestState<UIImage>()
        let manager = PHImageManager.default()
        return try? await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = false
                let requestID = manager.requestImage(
                    for: resolvedAsset,
                    targetSize: targetSize,
                    contentMode: contentMode,
                    options: options
                ) { image, info in
                    if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                        state.resolve(.failure(CancellationError()))
                    } else if let degraded = info?[PHImageResultIsDegradedKey] as? Bool, degraded {
                        return
                    } else if let image {
                        state.resolve(.success(image))
                    } else {
                        state.resolve(.failure(LoadError.unavailable))
                    }
                }
                state.setCancellationAction {
                    manager.cancelImageRequest(requestID)
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}
