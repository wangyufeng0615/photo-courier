import SwiftUI
import UIKit

enum ConnectionState {
    case disconnected, waitingForApproval, connected

    var color: Color {
        switch self {
        case .disconnected: .secondary
        case .waitingForApproval: .statusOrange
        case .connected: .statusGreen
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .disconnected: "Not connected"
        case .waitingForApproval: "Waiting for your OK"
        case .connected: "Connected"
        }
    }
}

/// iPhone/iPad and computer joined by a line: grey dashes until an agent asks, orange dashes
/// drifting toward the phone while it waits for you, then a green line that draws itself across
/// and carries a soft glint toward the computer while connected.
struct ConnectionGraphic: View {
    @ScaledMetric private var scaledSize: CGFloat = 40
    let state: ConnectionState
    var compact = false

    private static let gap: CGFloat = 14
    private static let lineWidth: CGFloat = 64

    /// Grows with Dynamic Type but stops before crowding out the sentence at accessibility sizes.
    private var deviceSize: CGFloat {
        let cap: CGFloat = compact ? 42 : 56
        let base = compact ? scaledSize * 0.8 : scaledSize
        return min(base, cap)
    }

    /// Matching side slots keep the connecting line centered on the card's axis while reporting
    /// the graphic's full width to SwiftUI layout so icons never clip at large Dynamic Type sizes.
    private var sideSlotWidth: CGFloat { deviceSize * 1.35 }

    var body: some View {
        HStack(spacing: Self.gap) {
            Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                .font(.system(size: deviceSize * 0.9))
                .frame(width: sideSlotWidth, alignment: .trailing)

            ConnectionLine(state: state)
                .frame(width: Self.lineWidth, height: 6)

            Image(systemName: "laptopcomputer")
                .font(.system(size: deviceSize))
                .frame(width: sideSlotWidth, alignment: .leading)
        }
        .foregroundStyle(state == .disconnected ? Color.secondary : Color.primary)
        .frame(height: deviceSize * 1.2)
        .animation(.smooth(duration: 0.35), value: state)
        .accessibilityHidden(true)
    }
}

private struct ConnectionLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var changedAt = Date.distantPast
    let state: ConnectionState

    private static let lineWidth: CGFloat = 3
    private static let dash: [CGFloat] = [2, 7]
    private static let drawDuration: TimeInterval = 0.5
    private static let glintPeriod: TimeInterval = 2.8
    private static let glintTravel: TimeInterval = 1.6

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || state == .disconnected)) { timeline in
            Canvas { context, size in
                draw(in: &context, size: size, at: timeline.date)
            }
        }
        .onChange(of: state) { _, _ in changedAt = .now }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, at date: Date) {
        let inset = Self.lineWidth / 2
        let y = size.height / 2
        let line = Path { path in
            path.move(to: CGPoint(x: inset, y: y))
            path.addLine(to: CGPoint(x: size.width - inset, y: y))
        }
        let dashed = StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, dash: Self.dash)
        let solid = StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round)
        let animates = !reduceMotion
        let elapsed = date.timeIntervalSince(changedAt)

        switch state {
        case .disconnected:
            context.stroke(line, with: .color(.secondary), style: dashed)

        case .waitingForApproval:
            let cycle = Self.dash.reduce(0, +)
            let phase = animates ? CGFloat(date.timeIntervalSinceReferenceDate * 12).truncatingRemainder(dividingBy: cycle) : 0
            var style = dashed
            style.dashPhase = phase
            context.stroke(line, with: .color(.orange), style: style)

        case .connected:
            let progress = animates ? min(1, max(0, elapsed / Self.drawDuration)) : 1
            if progress < 1 {
                context.stroke(line, with: .color(.secondary), style: dashed)
            }
            let eased = 1 - pow(1 - progress, 3)
            context.stroke(line.trimmedPath(from: 0, to: eased), with: .color(.green), style: solid)

            guard animates, progress >= 1 else { return }
            let t = (elapsed - Self.drawDuration).truncatingRemainder(dividingBy: Self.glintPeriod) / Self.glintTravel
            guard (0...1).contains(t) else { return }
            let x = inset + (size.width - Self.lineWidth) * t
            let radius: CGFloat = 10
            let glow = Gradient(colors: [.clear, .white.opacity(0.65), .clear])
            context.stroke(
                line,
                with: .linearGradient(glow, startPoint: CGPoint(x: x - radius, y: y), endPoint: CGPoint(x: x + radius, y: y)),
                style: solid
            )
        }
    }
}

extension Color {
    static let statusGreen = adaptive(light: UIColor(red: 0.11, green: 0.47, blue: 0.20, alpha: 1), dark: .systemGreen)
    static let statusOrange = adaptive(light: UIColor(red: 0.70, green: 0.31, blue: 0.0, alpha: 1), dark: .systemOrange)
    static let destructiveText = adaptive(light: UIColor(red: 0.77, green: 0.09, blue: 0.11, alpha: 1),
                                          dark: UIColor(red: 1.0, green: 0.47, blue: 0.45, alpha: 1))
    static let primaryAction = Color(UIColor(red: 0.0, green: 0.38, blue: 0.84, alpha: 1))
    static let supportingText = adaptive(light: UIColor(red: 0.33, green: 0.33, blue: 0.36, alpha: 1),
                                         dark: UIColor(red: 0.72, green: 0.72, blue: 0.76, alpha: 1))

    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }
}

struct StatusLabel: View {
    @ScaledMetric(relativeTo: .subheadline) private var dotSize: CGFloat = 8
    let state: ConnectionState

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(state.color).frame(width: dotSize, height: dotSize)
            Text(state.label)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(state == .disconnected ? Color.secondary : state.color)
        .accessibilityElement(children: .combine)
    }
}

/// Interactive scope list on the approval card. Users can turn off optional capabilities
/// (GPS location, original files, iCloud downloads, or previews) before tapping Allow.
struct ApprovalScopesView: View {
    @ScaledMetric(relativeTo: .subheadline) private var iconWidth: CGFloat = 18
    let requestedScopes: Set<BridgeAccessScope>
    @Binding var grantedScopes: Set<BridgeAccessScope>

    private var visibleScopes: [BridgeAccessScope] {
        var scopes: [BridgeAccessScope] = []
        if requestedScopes.contains(.metadata) { scopes.append(.metadata) }
        if requestedScopes.contains(.preview) { scopes.append(.preview) }
        // Show location toggle whenever metadata is requested (default OFF) so users stay in control of GPS.
        if requestedScopes.contains(.metadata) || requestedScopes.contains(.location) {
            scopes.append(.location)
        }
        if requestedScopes.contains(.original) { scopes.append(.original) }
        if requestedScopes.contains(.icloud) { scopes.append(.icloud) }
        return scopes
    }

    private func isMandatory(_ scope: BridgeAccessScope) -> Bool {
        let otherBaseScopes = grantedScopes.subtracting([.icloud, .location, scope])
        return otherBaseScopes.isEmpty && grantedScopes.contains(scope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(visibleScopes, id: \.self) { scope in
                let isElevated = scope == .original || (scope == .location && requestedScopes.contains(.location))
                let binding = Binding<Bool>(
                    get: { grantedScopes.contains(scope) },
                    set: { enabled in
                        if enabled {
                            grantedScopes.insert(scope)
                            if scope == .location {
                                grantedScopes.insert(.metadata)
                            }
                        } else {
                            grantedScopes.remove(scope)
                            if scope == .metadata {
                                grantedScopes.remove(.location)
                            }
                        }
                    }
                )
                Toggle(isOn: binding) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol(for: scope))
                            .foregroundStyle(isElevated ? Color.statusOrange : Color.secondary)
                            .frame(width: iconWidth)
                            .accessibilityHidden(true)
                        Text(title(for: scope))
                            .fontWeight(isElevated ? .semibold : .regular)
                            .foregroundStyle(isElevated ? Color.primary : Color.supportingText)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.subheadline)
                }
                .toggleStyle(.switch)
                .tint(scope == .original ? Color.statusOrange : Color.primaryAction)
                .disabled(isMandatory(scope))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemFill).opacity(0.55), in: .rect(cornerRadius: 12))
    }

    private func symbol(for scope: BridgeAccessScope) -> String {
        switch scope {
        case .metadata: "calendar.badge.clock"
        case .location: "location"
        case .preview: "photo"
        case .original: "photo.badge.exclamationmark"
        case .icloud: "icloud.and.arrow.down"
        }
    }

    private func title(for scope: BridgeAccessScope) -> LocalizedStringKey {
        switch scope {
        case .metadata: "photo info (date, size)"
        case .location: "photo location (GPS)"
        case .preview: "photo previews (no EXIF)"
        case .original: "original photos"
        case .icloud: "iOS may download photos from your iCloud"
        }
    }
}

/// Compact session range selector on the approval card. Locked to picked photos when active.
struct ApprovalDateWindowPicker: View {
    @Binding var selection: BridgeDateWindow
    let pickedPhotoCount: Int
    let hasLibraryAccess: Bool

    var body: some View {
        if pickedPhotoCount > 0 {
            Label("Agent sees only \(pickedPhotoCount) picked photos", systemImage: "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(Color.supportingText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemFill).opacity(0.55), in: .rect(cornerRadius: 12))
        } else if !hasLibraryAccess {
            Label("No library access — pick photos below to share", systemImage: "lock.shield")
                .font(.footnote)
                .foregroundStyle(Color.supportingText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemFill).opacity(0.55), in: .rect(cornerRadius: 12))
        } else {
            Picker("Date range", selection: $selection) {
                Text("7 days").tag(BridgeDateWindow.last7Days)
                Text("30 days").tag(BridgeDateWindow.last30Days)
                Text("All allowed").tag(BridgeDateWindow.allAllowed)
            }
            .pickerStyle(.segmented)
        }
    }
}

// MARK: - Buttons

struct PrimaryButton<Content: View>: View {
    var action: () -> Void
    @ViewBuilder var label: Content

    var body: some View {
        Button(action: action) {
            label
                .font(.headline)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 14))
        .controlSize(.large)
        .tint(Color.primaryAction)
    }
}

struct CopyLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric private var iconSize: CGFloat = 22
    let copied: Bool

    var body: some View {
        ZStack {
            row(symbol: "doc.on.doc", title: "Copy Connection Details")
                .opacity(copied ? 0 : 1)
            row(symbol: "checkmark", title: "Copied. Paste into Your Agent")
                .opacity(copied ? 1 : 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(copied ? Text("Copied. Paste into Your Agent") : Text("Copy Connection Details"))
    }

    private func row(symbol: String, title: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .frame(width: iconSize, height: iconSize)
            Text(title)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.82)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
        }
    }
}

struct TransferRow: View {
    let transfer: BridgeTransferStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                switch transfer.phase {
                case .finished:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.statusGreen)
                        .accessibilityHidden(true)
                case .interrupted, .awaitingConfirmation:
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Color.statusOrange)
                        .accessibilityHidden(true)
                case .awaitingDownload:
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                default:
                    ProgressView().controlSize(.small)
                }
                Text(transfer.label)
                    .monospacedDigit()
                Spacer(minLength: 0)
            }
            if showsBar {
                ProgressView(value: Double(transfer.completed), total: Double(max(transfer.total, 1)))
                    .accessibilityHidden(true)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityProgressValue)
        .animation(.smooth(duration: 0.25), value: transfer)
    }

    private var showsBar: Bool {
        transfer.total > 0 && [.preparing, .awaitingDownload, .sending, .scanningText].contains(transfer.phase)
    }

    private var accessibilityProgressValue: String {
        guard showsBar else { return "" }
        return "\(transfer.completed.formatted())/\(transfer.total.formatted())"
    }
}
