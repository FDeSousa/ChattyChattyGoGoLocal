import SwiftUI

/// Capability chips for a model: input modalities, context size, and a
/// Tools badge when MLX knows the model's tool-call format. Chips wrap
/// onto multiple lines — nothing here is ever truncated.
struct ModelCapabilityChips: View {
    let model: LocalModelInfo

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                chips
            }
            VStack(alignment: .leading, spacing: 4) {
                chips
            }
        }
    }

    private var chips: some View {
        Group {
            ForEach(model.inputModalities, id: \.self) { modality in
                chip(modality, systemImage: Self.icon(for: modality))
            }
            chip(model.formattedContext, systemImage: "text.book.pages")
            if model.toolCalling {
                chip("Tools", systemImage: "wrench.and.screwdriver")
            }
        }
    }

    private func chip(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    private static func icon(for modality: String) -> String {
        switch modality {
        case "Text": "textformat"
        case "Image": "photo"
        case "Video": "film"
        case "Audio": "waveform"
        default: "dot.square"
        }
    }
}

/// This-device suitability for a model, from the device check. Colour and
/// icon carry the verdict; the label wraps instead of truncating.
struct SuitabilityLabel: View {
    let model: LocalModelInfo

    var body: some View {
        let suitability = model.suitability
        Label(suitability.label, systemImage: suitability.systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(color(for: suitability))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func color(for suitability: DeviceSuitability) -> Color {
        switch suitability {
        case .comfortable, .suitable: .green
        case .tight: .orange
        case .tooLarge: .red
        }
    }
}
