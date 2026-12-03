import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct ExportView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(AppearancePreference.storageKey) private var appearance = AppearancePreference.system
    @State private var bridge: LocalBridgeController
    @State private var didCopyAgentInstructions = false
    @State private var copyCount = 0
    @State private var disconnectCount = 0
    @State private var copyResetTask: Task<Void, Never>?
    @State private var copyPendingTask: Task<Void, Never>?
    @State private var pickLoadTask: Task<Void, Never>?
    @State private var approvalArmed = false
    @State private var grantedScopes: Set<BridgeAccessScope> = []
    @State private var selectedDateWindow: BridgeDateWindow = .last30Days
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var confirmsClearPicked = false

    init() {
        _bridge = State(initialValue: LocalBridgeController())
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    statusCard
                        .listRowInsets(EdgeInsets(top: 20, leading: 20, bottom: 20, trailing: 20))
                }

                Section {
                    pickPhotosRows
                    NavigationLink {
                        ReadHistoryView(bridge: bridge)
                    } label: {
                        LabeledContent {
                            if !bridge.recentActivities.isEmpty {
                                Text(bridge.recentActivities.count, format: .number)
                            }
                        } label: {
                            Label("Agent Read History", systemImage: "clock.arrow.circlepath")
                        }
                    }
                    libraryAccessRow
                }

                Section("Privacy & Security") {
                    FeatureRow(symbol: "hand.raised.fill", tint: .orange, text: "Works only while the app is open")
                        .listRowSeparator(.hidden)
                        .listRowInsets(Self.featureInsets(top: 12))
                    FeatureRow(symbol: "wifi", tint: .green, text: "No internet; fully local")
                        .listRowSeparator(.hidden)
                        .listRowInsets(Self.featureInsets())
                    FeatureRow(symbol: "lock.doc.fill", tint: .blue, text: "Read only, least-privilege design")
                        .listRowSeparator(.hidden)
                        .listRowInsets(Self.featureInsets())
                    NavigationLink {
                        SkillView(text: skillText)
                    } label: {
                        FeatureRow(symbol: "doc.text.magnifyingglass", tint: .indigo, text: "The skill given to your agent is fully transparent")
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(Self.featureInsets(bottom: 12))
                }

                Section("About") {
                    Text("About this app note")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 4)
                    Picker("Appearance", selection: $appearance) {
                        ForEach(AppearancePreference.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    LabeledContent("Version", value: Self.appVersion)
                    LabeledContent("Developer") { Text(verbatim: "Yufeng Wang") }
                    LabeledContent("Email") {
                        Text(verbatim: Self.contactEmail).textSelection(.enabled)
                    }
                    ExternalLinkRow(title: "Source Code (GitHub)", destination: Self.sourceCodeURL)
                    ExternalLinkRow(title: "Help & Feedback", destination: Self.supportURL)
                    ExternalLinkRow(title: "Privacy & security, explained", destination: Self.privacyPolicyURL)
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .navigationTitle("Photo Courier")
            .navigationBarTitleDisplayMode(.large)
        }
        .sensoryFeedback(.success, trigger: copyCount)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: disconnectCount)
        .alert(
            "Photo Courier is unavailable",
            isPresented: Binding(
                get: { bridge.userFacingError != nil },
                set: { if !$0 { bridge.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { bridge.dismissError() }
        } message: {
            Text(bridge.userFacingError ?? String(localized: "Try again."))
        }
        .task(id: bridge.pendingPairings.map(\.expiresAt).min()) {
            guard let expiry = bridge.pendingPairings.map(\.expiresAt).min() else { return }
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.5))
            guard !Task.isCancelled else { return }
            bridge.refreshPendingPairings()
        }
        .task {
            bridge.prepare()
            bridge.setApplicationActive(scenePhase == .active)
            updateIdleTimer()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                bridge.setApplicationActive(true)
            case .background:
                copyResetTask?.cancel()
                copyPendingTask?.cancel()
                pickLoadTask?.cancel()
                didCopyAgentInstructions = false
                confirmsClearPicked = false
                bridge.setApplicationActive(false)
            default:
                break
            }
            updateIdleTimer()
        }
        .task(id: scenePhase) {
            while scenePhase == .active, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                updateIdleTimer()
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyPendingTask?.cancel()
            pickLoadTask?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            bridge.setApplicationActive(false)
        }
    }

    // MARK: - Picked photos & library access

    @ViewBuilder
    private var pickPhotosRows: some View {
        let count = bridge.pickedAssetIdentifiers.count
        Group {
            if bridge.photoAccessStatus.canRead {
                PhotosPicker(selection: $pickerItems, matching: .images, photoLibrary: .shared()) {
                    Self.pickPhotosLabel(count: count)
                }
            } else {
                PhotosPicker(selection: $pickerItems, matching: .images) {
                    Self.pickPhotosLabel(count: count)
                }
            }
        }
        .foregroundStyle(.primary)
        .onChange(of: pickerItems) { _, items in
            handlePickedItems(items)
        }
        .onChange(of: bridge.pickedAssetIdentifiers.isEmpty) { _, isEmpty in
            if isEmpty, !pickerItems.isEmpty { pickerItems = [] }
        }
        if count > 0 {
            Button(role: .destructive) {
                if bridge.connectedAgentCount > 0 && bridge.photoAccessStatus.canRead {
                    confirmsClearPicked = true
                } else {
                    clearPickedPhotos()
                }
            } label: {
                Text("Clear picked photos").foregroundStyle(Color.destructiveText)
            }
            .confirmationDialog("Clear picked photos?", isPresented: $confirmsClearPicked, titleVisibility: .visible) {
                Button("Clear picked photos", role: .destructive) {
                    clearPickedPhotos()
                }
            } message: {
                Text("The connected agent will be able to read other photos you allowed.")
            }
        }
    }

    @ViewBuilder
    nonisolated private static func pickPhotosLabel(count: Int) -> some View {
        if count == 0 {
            Label("Pick photos for your agent", systemImage: "checkmark.circle")
        } else {
            LabeledContent {
                Text("Change").foregroundStyle(.tint)
            } label: {
                Label("Agent sees only \(count) picked photos", systemImage: "checkmark.circle.fill")
            }
        }
    }

    @ViewBuilder
    private var libraryAccessRow: some View {
        switch bridge.photoAccessStatus {
        case .notDetermined:
            Button {
                Task { await bridge.requestPhotoAccess() }
            } label: {
                LabeledContent {
                    Text("Allow").foregroundStyle(.tint)
                } label: {
                    Label("Search by date & album", systemImage: "photo.on.rectangle.angled")
                }
            }
            .foregroundStyle(.primary)
        case .limited:
            Button(action: manageSelectedPhotos) {
                LabeledContent("Only selected photos are shared") {
                    Text("Manage").foregroundStyle(.tint)
                }
            }
            .foregroundStyle(.primary)
        case .denied:
            Button(action: openSettings) {
                LabeledContent {
                    Text("Settings").foregroundStyle(.tint)
                } label: {
                    Label("Search by date & album", systemImage: "photo.on.rectangle.angled")
                }
            }
            .foregroundStyle(.primary)
        case .authorized:
            EmptyView()
        }
    }

    private func handlePickedItems(_ items: [PhotosPickerItem]) {
        pickLoadTask?.cancel()
        guard !items.isEmpty else {
            bridge.clearPickedPhotos()
            return
        }
        if bridge.photoAccessStatus.canRead {
            let ids = items.compactMap(\.itemIdentifier)
            if ids.count == items.count {
                bridge.setPickedPhotos(ids)
                return
            }
        }
        pickLoadTask = Task {
            var payloads: [(data: Data, contentType: UTType?)] = []
            for item in items {
                guard !Task.isCancelled else { return }
                if let data = try? await item.loadTransferable(type: Data.self) {
                    payloads.append((data: data, contentType: item.supportedContentTypes.first))
                }
            }
            guard !Task.isCancelled else { return }
            bridge.setPickedPayloads(payloads)
        }
    }

    private func clearPickedPhotos() {
        pickLoadTask?.cancel()
        pickerItems = []
        bridge.clearPickedPhotos()
    }

    // MARK: - State

    private enum Screen: Equatable {
        case localNetwork, failed, ready, connected
        case approval(BridgePendingPairing, waiting: Int)
        case confirmation(BridgePendingConfirmation, waiting: Int)
    }

    private var screen: Screen {
        if scenePhase == .background { return .ready }
        switch bridge.serverState {
        case .stopped, .starting: return .ready
        case .waiting: return .localNetwork
        case .failed: return .failed
        case .ready:
            if let pairing = bridge.pendingPairings.first {
                return .approval(pairing, waiting: bridge.pendingPairings.count - 1)
            }
            if let confirmation = bridge.pendingConfirmations.first {
                return .confirmation(confirmation, waiting: bridge.pendingConfirmations.count - 1)
            }
            return bridge.connectedAgentCount > 0 ? .connected : .ready
        }
    }

    private var connection: ConnectionState {
        switch screen {
        case .connected: .connected
        case .approval, .confirmation: .waitingForApproval
        default: .disconnected
        }
    }

    private var isCompactGraphic: Bool {
        switch screen {
        case .approval, .confirmation: true
        default: false
        }
    }

    // MARK: - Status card

    private var statusCard: some View {
        VStack(spacing: isCompactGraphic ? 10 : 12) {
            ConnectionGraphic(state: connection, compact: isCompactGraphic)
            StatusLabel(state: connection)
            sentence
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: Self.statusContentMaxWidth)
            actions
                .padding(.top, 4)
                .frame(maxWidth: Self.statusContentMaxWidth)
        }
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.35), value: screen)
    }

    @ViewBuilder
    private var sentence: some View {
        switch screen {
        case .localNetwork:
            Text("Allow Photo Courier to use the local network in Settings.")
        case .failed:
            Text("Can't connect right now; make sure Wi-Fi is on and try again.")
        case .ready:
            if !bridge.pickedAssetIdentifiers.isEmpty {
                Text("Copy the connection details; your agent will see only the \(bridge.pickedAssetIdentifiers.count) picked photos.")
            } else if bridge.photoAccessStatus.canRead {
                Text("Copy the connection details and paste them into your agent; it can then read the photos on this \(Self.deviceName).")
            } else {
                Text("Pick photos below or allow library search, then copy the connection details into your agent.")
            }
        case .connected:
            let names = bridge.connectedAgentNames.isEmpty
                ? "Agent"
                : bridge.connectedAgentNames.formatted(.list(type: .and))
            if !bridge.pickedAssetIdentifiers.isEmpty {
                Text("\(names) can read only the \(bridge.pickedAssetIdentifiers.count) picked photos until you leave the app.")
            } else if bridge.photoAccessStatus.canRead {
                Text("\(names) can read the photos on this \(Self.deviceName) until you leave the app.")
            } else {
                Text("\(names) is connected. Pick photos below to share them.")
            }
        case .approval(let pairing, _):
            Text("“\(pairing.clientName)” (\(pairing.remoteAddress)) is asking to read:")
        case .confirmation(let confirmation, _):
            if confirmation.representation == .original {
                Text("“\(confirmation.clientName)” wants to export \(confirmation.photoCount) original photos.")
            } else {
                Text("“\(confirmation.clientName)” wants to export \(confirmation.photoCount) photo previews.")
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch screen {
        case .localNetwork:
            PrimaryButton(action: openSettings) { Text("Open Settings") }
        case .failed:
            PrimaryButton { bridge.retryLocalNetwork() } label: { Text("Try Again") }
        case .ready:
            VStack(spacing: 14) {
                let buttonLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                buttonLayout {
                    PrimaryButton(action: copyAgentInstructions) {
                        CopyLabel(copied: didCopyAgentInstructions)
                    }
                    .accessibilityIdentifier("photo_courier.copy_agent_instructions")

                    if let shareText = copiedConnectionMessage {
                        ShareLink(item: shareText) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.headline)
                                .frame(minWidth: 22, minHeight: 22)
                                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                                .accessibilityLabel("Share Connection Details")
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.roundedRectangle(radius: 14))
                        .controlSize(.large)
                        .simultaneousGesture(TapGesture().onEnded {
                            bridge.noteActivity()
                            updateIdleTimer()
                        })
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    HintRow(symbol: "wifi", tint: .green,
                            text: "Same Wi-Fi as your computer, or a cable")
                    HintRow(symbol: Self.deviceSymbol, tint: .blue,
                            text: "Keep this app in the foreground while reading")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .approval(let pairing, let waiting):
            VStack(spacing: 10) {
                ApprovalScopesView(
                    requestedScopes: pairing.requestedScopes,
                    grantedScopes: $grantedScopes
                )

                ApprovalDateWindowPicker(
                    selection: $selectedDateWindow,
                    pickedPhotoCount: bridge.pickedAssetIdentifiers.count,
                    hasLibraryAccess: bridge.photoAccessStatus.canRead
                )

                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.bubble.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("If you allow, “\(pairing.clientName)” may send these photos to the AI service it uses.")
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.footnote)
                .padding(12)
                .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 12))

                PrimaryButton {
                    bridge.approvePairing(
                        pairing,
                        grantedScopes: grantedScopes,
                        dateWindow: selectedDateWindow
                    )
                } label: {
                    Text("Allow")
                }
                .disabled(!approvalArmed || grantedScopes.subtracting([.icloud, .location]).isEmpty)

                Button { bridge.denyPairing(pairing) } label: {
                    Text("Don't Allow").font(.headline).foregroundStyle(Color.primary).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 14))
                .controlSize(.large)

                if waiting > 0 {
                    Text("\(waiting) more requests waiting")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: pairing.id) {
                var initial = pairing.requestedScopes
                initial.remove(.location)
                initial.remove(.original)
                if initial.subtracting([.icloud, .location]).isEmpty {
                    initial = pairing.requestedScopes
                }
                grantedScopes = initial
                selectedDateWindow = .last30Days
                approvalArmed = false
                try? await Task.sleep(for: .milliseconds(800))
                approvalArmed = true
            }
        case .confirmation(let confirmation, let waiting):
            VStack(spacing: 10) {
                if confirmation.representation == .original {
                    HStack(spacing: 10) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .foregroundStyle(Color.statusOrange)
                            .accessibilityHidden(true)
                        Text("Original photos include full resolution and embedded EXIF/GPS.")
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                    .padding(12)
                    .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 12))
                }

                PrimaryButton { bridge.approveConfirmation(confirmation) } label: { Text("Allow Export") }
                    .disabled(!approvalArmed)

                Button { bridge.denyConfirmation(confirmation) } label: {
                    Text("Don't Allow").font(.headline).foregroundStyle(Color.primary).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 14))
                .controlSize(.large)

                if waiting > 0 {
                    Text("\(waiting) more requests waiting")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: confirmation.id) {
                approvalArmed = false
                try? await Task.sleep(for: .milliseconds(800))
                approvalArmed = true
            }
        case .connected:
            VStack(spacing: 10) {
                if let transfer = bridge.transfer {
                    TransferRow(transfer: transfer)
                }
                HStack(spacing: 10) {
                    Image(systemName: Self.deviceSymbol)
                        .foregroundStyle(.blue)
                        .accessibilityHidden(true)
                    Text("Stay in this app; leaving disconnects")
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.subheadline)
                .padding(12)
                .background(Color.blue.opacity(0.1), in: .rect(cornerRadius: 12))

                Button(role: .destructive) {
                    bridge.disconnectAgents()
                    disconnectCount += 1
                    updateIdleTimer()
                } label: {
                    Text("Disconnect")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.destructiveText)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .controlSize(.regular)
            }
        }
    }

    private static var deviceSymbol: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }

    private static var deviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    private static let statusContentMaxWidth: CGFloat = 480

    private static func featureInsets(top: CGFloat = 7, bottom: CGFloat = 7) -> EdgeInsets {
        EdgeInsets(top: top, leading: 20, bottom: bottom, trailing: 20)
    }

    // MARK: - About

    private static let contactEmail = "alanwang424@gmail.com"
    private static let sourceCodeURL = URL(string: "https://github.com/wangyufeng0615/photo-courier")!
    private static let supportURL = URL(string: "https://wangyufeng.org/photo-courier/support/")!
    private static let privacyPolicyURL = URL(string: "https://wangyufeng.org/photo-courier/privacy/")!

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "\(version) (\(build))"
    }

    // MARK: - Actions

    private var copiedConnectionMessage: String? {
        guard let details = bridge.endpointInfo?.agentConnectionDetails else { return nil }
        return String(localized: "Agent connection instructions") + "\n\n" + details
    }

    private func copyAgentInstructions() {
        bridge.noteActivity()
        updateIdleTimer()
        copyPendingTask?.cancel()
        guard let details = bridge.endpointInfo?.agentConnectionDetails else {
            copyPendingTask = Task {
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    if let details = bridge.endpointInfo?.agentConnectionDetails {
                        copy(details)
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                bridge.userFacingError = String(localized: "Try again.")
            }
            return
        }
        copy(details)
    }

    private func copy(_ details: String) {
        UIPasteboard.general.string = String(localized: "Agent connection instructions") + "\n\n" + details
        copyCount += 1
        withAnimation(.snappy) { didCopyAgentInstructions = true }
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied. Now paste it into your agent."))
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { didCopyAgentInstructions = false }
        }
    }

    private var skillText: String {
        var parts = [String(localized: "Agent connection instructions")]
        if let details = bridge.endpointInfo?.agentConnectionDetails {
            parts.append(details)
        }
        if let guide = BridgeWebPage.agentGuide(in: .appLanguage) {
            parts.append(guide)
        }
        return parts.joined(separator: "\n\n")
    }

    private func manageSelectedPhotos() {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var presenter = scene?.keyWindow?.rootViewController else {
            openSettings()
            return
        }
        while let presented = presenter.presentedViewController { presenter = presented }
        bridge.noteActivity()
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = scenePhase == .active && bridge.hasRecentActivity
    }
}

#Preview("App") {
    ExportView()
}

#Preview("App, Simplified Chinese") {
    ExportView()
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}
