import SwiftUI

/// The complete, unedited text an agent receives, so the user can check it.
struct SkillView: View {
    let text: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("This is exactly what your agent receives, word for word.")
                    .font(.subheadline)
                    .foregroundStyle(Color.supportingText)
                Text(verbatim: text)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            }
            // Long monospaced lines stay readable on an iPad or an unfolded iPhone Duo.
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(20)
        }
        .navigationTitle("Full Skill")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One short requirement under the copy button: a tinted symbol and a sentence.
struct HintRow: View {
    /// Same width for every symbol, so the sentences start on one line.
    @ScaledMetric(relativeTo: .footnote) private var iconWidth: CGFloat = 18
    let symbol: String
    let tint: Color
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: iconWidth)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(Color.supportingText)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
    }
}

/// Settings-style row: a tinted icon tile centred against one line of detail.
struct FeatureRow: View {
    @ScaledMetric private var tileSize: CGFloat = 30
    let symbol: String
    let tint: Color
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: tileSize * 0.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: tileSize, height: tileSize)
                .background(tint.gradient, in: .rect(cornerRadius: tileSize * 0.24))
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Opens a web page in Safari; the trailing arrow marks it as leaving the app.
struct ExternalLinkRow: View {
    let title: LocalizedStringKey
    let destination: URL

    var body: some View {
        Link(destination: destination) {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}
