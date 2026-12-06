import SwiftUI

/// Chat-scoped model picker for downloaded local models.
struct LocalModelPickerView: View {
    @Binding var selection: String
    var title: String = "Model"

    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState

    private var models: [LocalModelInfo] {
        appState.localModels.filter { $0.isDownloaded }
    }

    var body: some View {
        NavigationStack {
            List {
                if models.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("No downloaded models", systemImage: "internaldrive")
                        } description: {
                            Text("Download a model from Local Models first. It runs entirely on this device.")
                        }
                    }
                } else {
                    Section {
                        Text("This device has \(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)) of memory. Suitability compares each model's estimate with that.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Section("On this device") {
                        ForEach(models) { model in
                            Button {
                                selection = model.id
                                dismiss()
                            } label: {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(model.displayName)
                                            .font(.headline)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(model.summary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text("\(model.parameters) · \(model.formattedSize) download · \(model.formattedMemory) memory")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        ModelCapabilityChips(model: model)
                                        SuitabilityLabel(model: model)
                                    }
                                    Spacer()
                                    if selection == model.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
