import HuggingFace
import SwiftUI

/// The local-model library: presets sized for constrained Apple Silicon, plus
/// a custom Hugging Face repository importer.
@MainActor
struct LocalModelsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext
    @State private var customRepositoryID = ""
    @State private var customError: String?
    @State private var downloadingID: String?
    @State private var downloadProgress: Double = 0
    @State private var isImportingCustom = false

    var body: some View {
        List {
            Section {
                Text("Models run entirely on this device. Downloads come from Hugging Face and are stored in the app's files. Pick presets that fit your memory budget — start with the smallest.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("This device") {
                LabeledContent("Memory", value: Self.memoryDescription)
                LabeledContent("Free space", value: Self.freeSpaceDescription)
                let fitting = appState.localModels.filter { $0.suitability == .comfortable || $0.suitability == .suitable }.count
                LabeledContent("Models that fit", value: "\(fitting) of \(appState.localModels.count)")
                Text("Suitability compares each model's memory estimate with this device's RAM. Models are grouped presets first, then your imports.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Section("Device-friendly presets") {
                ForEach(appState.localModels) { model in
                    LocalModelRow(
                        model: model,
                        isDefault: appState.defaultModelID == model.id,
                        isDownloading: downloadingID == model.id,
                        progress: downloadProgress,
                        onDownload: { download(model) },
                        onDelete: { delete(model) },
                        onSelect: {
                            appState.setDefaultModel(model.id)
                        }
                    )
                }
            }

            Section("Import a Hugging Face model") {
                TextField("Repository ID, e.g. mlx-community/Llama-3.2-3B-Instruct-4bit", text: $customRepositoryID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let error = customError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button {
                    importCustom()
                } label: {
                    Label("Download model", systemImage: "arrow.down.circle")
                }
                .disabled(customRepositoryID.trimmingCharacters(in: .whitespaces).isEmpty || downloadingID != nil)
                if isImportingCustom {
                    ProgressView(value: downloadProgress) {
                        Text("Downloading…")
                    }
                    .progressViewStyle(.linear)
                }
                Text("Only MLX-format repositories with safetensors weights can run. The repository ID is accepted — the app derives the rest from the model card.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Section("Storage") {
                let total = appState.localModels.filter { $0.isDownloaded }.reduce(Int64(0)) { $0 + $1.downloadSizeBytes }
                LabeledContent("Models on this device", value: ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                Text("Deleting a model frees its storage. Chats and their transcripts stay on device either way.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .navigationTitle("Local Models")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { appState.refreshLocalModels() }
    }

    private func download(_ model: LocalModelInfo) {
        downloadingID = model.id
        downloadProgress = 0
        customError = nil
        Task {
            do {
                _ = try await LocalModelService.shared.load(model: model) { fraction in
                    if abs(fraction - downloadProgress) >= 0.01 || fraction >= 1 {
                        downloadProgress = fraction
                    }
                }
                appState.refreshLocalModels()
                appState.setDefaultModel(model.id)
            } catch {
                customError = error.localizedDescription
            }
            downloadingID = nil
            downloadProgress = 0
        }
    }

    private func delete(_ model: LocalModelInfo) {
        // Refuse while this model is downloading; the row also disables it.
        guard downloadingID != model.id else { return }
        LocalModelService.shared.unload(modelID: model.id)
        LocalModelDownloadStore.deleteRepository(model.repositoryID)
        appState.refreshLocalModels()
    }

    private func importCustom() {
        let repositoryID = customRepositoryID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !repositoryID.isEmpty else { return }
        customError = nil
        guard HuggingFace.Repo.ID(rawValue: repositoryID) != nil else {
            customError = "Repository IDs look like `mlx-community/Qwen3-4B-4bit`."
            return
        }
        // No preset directory: the loader must download via the repository
        // ID (a non-existent local directory would skip the downloader and
        // fail). Downloaded state is derived from the hub cache on refresh.
        let model = LocalModelInfo(
            id: repositoryID,
            displayName: repositoryID.components(separatedBy: "/").last ?? repositoryID,
            repositoryID: repositoryID,
            downloadSizeBytes: 0,
            runtimeMemoryEstimate: 0,
            summary: "Custom Hugging Face model.",
            bestFor: ["Custom evaluation"],
            parameters: "Unknown"
        )
        downloadingID = model.id
        isImportingCustom = true
        downloadProgress = 0
        Task {
            do {
                _ = try await LocalModelService.shared.load(model: model) { fraction in
                    if abs(fraction - downloadProgress) >= 0.01 || fraction >= 1 {
                        downloadProgress = fraction
                    }
                }
                appState.refreshLocalModels()
                appState.setDefaultModel(model.id)
            } catch {
                customError = error.localizedDescription
            }
            downloadingID = nil
            isImportingCustom = false
            downloadProgress = 0
        }
    }
}

extension LocalModelsView {
    fileprivate static var memoryDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)
    }

    fileprivate static var freeSpaceDescription: String {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage else { return "—" }
        return ByteCountFormatter.string(fromByteCount: capacity, countStyle: .file)
    }
}

private struct LocalModelRow: View {
    let model: LocalModelInfo
    let isDefault: Bool
    let isDownloading: Bool
    let progress: Double
    let onDownload: () -> Void
    let onDelete: () -> Void
    let onSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(model.displayName)
                    .font(.headline)
                if isDefault {
                    Text("DEFAULT")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
                Text(model.parameters)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Text(model.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Label(model.formattedSize, systemImage: "externaldrive")
                Label(model.formattedMemory + " memory", systemImage: "memorychip")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)

            ModelCapabilityChips(model: model)
            SuitabilityLabel(model: model)

            if isDownloading {
                ProgressView(value: progress) {
                    Text("Downloading…")
                }
                .progressViewStyle(.linear)
            } else if model.isDownloaded {
                HStack(spacing: 10) {
                    Button("Use this model") { onSelect() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Delete", role: .destructive) { onDelete() }
                        .buttonStyle(.plain)
                        .controlSize(.small)
                        .disabled(isDownloading)
                }
            } else {
                Button("Download") { onDownload() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

#Preview("Local models", traits: .fixedLayout(width: 440, height: 956)) {
    NavigationStack {
        LocalModelsView()
            .environment(AppState())
    }
}
