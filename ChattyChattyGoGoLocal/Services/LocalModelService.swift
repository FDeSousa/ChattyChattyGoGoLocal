import Foundation
import HuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
import UIKit

enum LocalModelServiceError: LocalizedError, Sendable {
    case downloadFailed(String)
    case loadFailed(String)
    case notDownloaded(String)
    case invalidRepositoryID(String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let details):
            "Could not download the model. \(details)"
        case .loadFailed(let details):
            "Could not load the model. \(details)"
        case .notDownloaded(let name):
            "\(name) is not downloaded yet. Open Local Models to download it."
        case .invalidRepositoryID(let id):
            "Invalid Hugging Face repository ID: '\(id)'. Expected format 'namespace/name'."
        }
    }
}

/// Adapters that replace the `MLXHuggingFace` macros (this Xcode build does not
/// support the macro compiler plugin reliably), wiring `HubClient` downloads
/// and `swift-transformers` tokenizers into `MLXLMCommon`.
private struct HubBridge: MLXLMCommon.Downloader {
    private let upstream: HuggingFace.HubClient

    init(_ upstream: HuggingFace.HubClient) {
        self.upstream = upstream
    }

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Foundation.Progress) -> Void
    ) async throws -> URL {
        guard let repoID = HuggingFace.Repo.ID(rawValue: id) else {
            throw LocalModelServiceError.invalidRepositoryID(id)
        }
        let revision = revision ?? "main"
        let url = try await upstream.downloadSnapshot(
            of: repoID,
            revision: revision,
            matching: patterns,
            progressHandler: { @MainActor progress in
                progressHandler(progress)
            }
        )
        LocalModelDownloadStore.record(repositoryID: id, snapshotPath: url.path)
        return url
    }
}

/// Tokenizer access is serialized: MLX may call from generation workers while
/// another conversation renders its prompt, and not every swift-transformers
/// backend documents itself thread-safe.
private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer
    private let lock = NSLock()

    init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        return upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

private struct TransformersLoader: MLXLMCommon.TokenizerLoader {
    init() {}

    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return TokenizerBridge(upstream)
    }
}

/// What a persistent `ChatSession` has already consumed, keyed by persisted
/// message identity. A session may be reused only when the new request's
/// messages are an exact prefix-extension of this record (same ids, same
/// content hashes, same instructions and tools); anything else — an edit, a
/// deletion, a regeneration, a trimmed window — rebuilds the session from
/// the persisted transcript. The last entry may be the generated assistant
/// placeholder, whose hash is unknown until the reply exists (`nil`).
struct SessionFedState: Equatable, Sendable {
    var ids: [UUID?]
    var hashes: [Int?]
    var instructionsHash: Int
    var toolsHash: Int
}

/// MLX-backed chat generation with one persistent session per conversation.
///
/// A `ChatSession` retains its KV cache across turns. Reuse is verified by
/// message identity + content hash (see `SessionFedState`), never by count,
/// so editing or deleting history can never silently corrupt the transcript
/// the model sees. Tool-result turns continue the same session.
@MainActor
final class LocalModelService {
    static let shared = LocalModelService()

    private var containers: [String: ModelContainer] = [:]
    /// One session per conversation ID + model ID.
    private var sessions: [String: ChatSession] = [:]
    private var fedStates: [String: SessionFedState] = [:]
    /// Conversations with a generation currently in flight. `ChatSession` is
    /// not thread-safe, so a second stream for the same key is refused.
    private var inFlightKeys: Set<String> = []
    /// In-flight loads, so concurrent requests for one model share a single
    /// download/container instead of double-loading the weights.
    private var loadingTasks: [String: Task<ModelContainer, Error>] = [:]

    private let hubClient: HuggingFace.HubClient

    private var downloader: any MLXLMCommon.Downloader { HubBridge(hubClient) }
    private var tokenizerLoader: any MLXLMCommon.TokenizerLoader { TransformersLoader() }

    init() {
        LocalModelDownloadStore.migrateLegacyCacheIfNeeded()
        hubClient = HubClient(cache: HubCache(cacheDirectory: LocalModelDownloadStore.hubCacheDirectory))
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.unloadAll()
                CodeHighlighter.shared.clearCache()
            }
        }
    }

    private func sessionKey(modelID: String, conversationID: UUID) -> String {
        "\(modelID)::\(conversationID.uuidString)"
    }

    // MARK: - Lifecycle

    /// Drop cached sessions and containers. Stored model files remain.
    func unloadAll() {
        sessions.removeAll()
        containers.removeAll()
        fedStates.removeAll()
    }

    /// Drop everything held for one model (its container and sessions).
    func unload(modelID: String) {
        containers.removeValue(forKey: modelID)
        dropSessions(forModel: modelID)
    }

    /// Drop the session for one conversation (deleted, edited, regenerated,
    /// or its model changed): the next turn rebuilds it from persisted history.
    func dropSession(conversationID: UUID) {
        let suffix = "::\(conversationID.uuidString)"
        sessions = sessions.filter { !$0.key.hasSuffix(suffix) }
        fedStates = fedStates.filter { !$0.key.hasSuffix(suffix) }
    }

    func dropSessions(forModel modelID: String) {
        let prefix = "\(modelID)::"
        sessions = sessions.filter { !$0.key.hasPrefix(prefix) }
        fedStates = fedStates.filter { !$0.key.hasPrefix(prefix) }
    }

    // MARK: - Loading

    /// Downloads the model when necessary and loads it for inference.
    /// Concurrent loads of the same model coalesce into one, and loading a
    /// model evicts every other resident container so at most one model's
    /// weights stay in memory (switching models reloads from the page cache).
    func load(
        model: LocalModelInfo,
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> ModelContainer {
        if let cached = containers[model.id] { return cached }
        if let existing = loadingTasks[model.id] {
            return try await existing.value
        }
        let task = Task { try await self.loadInternal(model: model, onProgress: onProgress) }
        loadingTasks[model.id] = task
        do {
            let container = try await task.value
            loadingTasks.removeValue(forKey: model.id)
            return container
        } catch {
            loadingTasks.removeValue(forKey: model.id)
            throw error
        }
    }

    private func loadInternal(
        model: LocalModelInfo,
        onProgress: (@MainActor (Double) -> Void)?
    ) async throws -> ModelContainer {
        if let cached = containers[model.id] { return cached }

        let configuration: ModelConfiguration
        if let directory = model.downloadedDirectory,
           LocalModelDownloadStore.isReadySnapshot(directory) {
            configuration = ModelConfiguration(directory: directory)
        } else {
            // Never trust a preset directory that is not actually ready:
            // fall through to the downloader (this is what lets a custom
            // import with no files yet download instead of failing).
            configuration = ModelConfiguration(id: model.repositoryID, revision: model.revision ?? "main")
        }

        do {
            let container = try await loadModelContainer(
                from: downloader,
                using: tokenizerLoader,
                configuration: configuration,
                useLatest: false,
                progressHandler: { progress in
                    let fraction = min(1, max(0, progress.fractionCompleted))
                    Task { @MainActor in onProgress?(fraction) }
                }
            )
            // One resident model at a time: evict the previous model's
            // container and sessions before recording the new one.
            for otherID in containers.keys where otherID != model.id {
                unload(modelID: otherID)
            }
            containers[model.id] = container
            return container
        } catch let error as LocalModelServiceError {
            throw error
        } catch let error as URLError {
            throw LocalModelServiceError.downloadFailed(error.localizedDescription)
        } catch {
            throw LocalModelServiceError.loadFailed(error.localizedDescription)
        }
    }

    // MARK: - Session-feed verification (pure, testable)

    nonisolated static func messageHash(_ message: WireMessage) -> Int {
        var hasher = Hasher()
        hasher.combine(message.role.rawValue)
        hasher.combine(message.content)
        hasher.combine(message.attachments)
        hasher.combine(message.toolCalls)
        hasher.combine(message.toolCallID)
        hasher.combine(message.toolName)
        return hasher.finalize()
    }

    nonisolated static func toolsHash(_ tools: [FunctionToolDefinition]) -> Int {
        var hasher = Hasher()
        hasher.combine(tools.count)
        for tool in tools {
            hasher.combine(tool.name)
            hasher.combine(tool.description)
            if let data = try? JSONValue.encode(tool.parameters) {
                hasher.combine(String(decoding: data, as: UTF8.self))
            }
        }
        return hasher.finalize()
    }

    nonisolated static func instructionsHash(_ instructions: String?) -> Int {
        var hasher = Hasher()
        hasher.combine(instructions ?? "")
        return hasher.finalize()
    }

    /// True when `persisted` extends exactly what the session consumed:
    /// same ids in the same order, same content hashes (the generated
    /// placeholder entry is exempt), same instructions and tools.
    nonisolated static func isPrefixExtension(
        fed: SessionFedState,
        persisted: [WireMessage],
        instructionsHash: Int,
        toolsHash: Int
    ) -> Bool {
        guard fed.instructionsHash == instructionsHash, fed.toolsHash == toolsHash else { return false }
        guard persisted.count >= fed.ids.count else { return false }
        for index in fed.ids.indices {
            guard let persistedID = persisted[index].id, persistedID == fed.ids[index] else { return false }
            if let expected = fed.hashes[index], messageHash(persisted[index]) != expected {
                return false
            }
        }
        return true
    }

    // MARK: - Streaming

    /// Streams one chat turn as `StreamEvent`s (content, reasoning, usage,
    /// tool calls). The caller drives the loop on the main actor.
    ///
    /// `request.messages` is the persisted (possibly window-fit) transcript
    /// ending with the new user turn. A verified session receives only the
    /// messages it has not consumed; any divergence rebuilds the session
    /// from `request.messages` so the model always sees the true history.
    func stream(
        _ request: ChatRequest,
        conversationID: UUID
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let key = sessionKey(modelID: request.model.id, conversationID: conversationID)
                    guard !inFlightKeys.contains(key) else {
                        throw LocalModelServiceError.loadFailed("This conversation is already generating a reply.")
                    }
                    inFlightKeys.insert(key)
                    defer { inFlightKeys.remove(key) }

                    let container = try await load(model: request.model)
                    let persisted = request.messages
                    let all = mlxMessages(from: persisted)

                    let tools: [ToolSpec]? = request.tools.isEmpty ? nil : request.tools.map { definition in
                        [
                            "type": "function",
                            "function": [
                                "name": definition.name,
                                "description": definition.description,
                                "parameters": sendableParameters(definition.parameters)
                            ]
                        ] as [String: any Sendable]
                    }
                    let instructions = Self.instructionsHash(request.systemPrompt)
                    let definitionHash = Self.toolsHash(request.tools)

                    let session: ChatSession
                    let turnMessages: [Chat.Message]
                    if let existing = sessions[key],
                       let fed = fedStates[key],
                       Self.isPrefixExtension(
                           fed: fed, persisted: persisted,
                           instructionsHash: instructions, toolsHash: definitionHash
                       ) {
                        session = existing
                        turnMessages = Array(all.dropFirst(fed.ids.count))
                        session.tools = tools
                    } else {
                        // New or diverged transcript: rebuild from persisted
                        // history so edits/deletes/regenerates are honored.
                        sessions.removeValue(forKey: key)
                        fedStates.removeValue(forKey: key)
                        let history = Array(all.dropLast())
                        session = ChatSession(
                            container,
                            instructions: request.systemPrompt,
                            history: history,
                            tools: tools
                        )
                        sessions[key] = session
                        turnMessages = Array(all.suffix(1))
                    }

                    // Floor of 4096: reasoning models can spend the whole
                    // budget inside <think> and return a blank answer.
                    session.generateParameters = GenerateParameters(
                        maxTokens: max(4096, Preferences.maxTokens),
                        temperature: Float(request.temperature ?? 0.6),
                        topP: 0.95
                    )

                    if !turnMessages.isEmpty {
                        for try await generation in session.streamDetails(to: turnMessages) {
                            try Task.checkCancellation()
                            switch generation {
                            case .reasoning(let text):
                                if !text.isEmpty { continuation.yield(.reasoning(text)) }
                            case .chunk(let text):
                                if !text.isEmpty { continuation.yield(.content(text)) }
                            case .toolCall(let toolCall):
                                let call = FunctionToolCall(
                                    id: toolCall.id ?? UUID().uuidString,
                                    name: toolCall.function.name,
                                    arguments: argumentsString(toolCall.function.arguments)
                                )
                                continuation.yield(.toolCalls([call]))
                            case .info(let info):
                                continuation.yield(.usage(TokenUsage(inputTokens: info.promptTokenCount, outputTokens: info.generationTokenCount)))
                            case .rejectedToolCall:
                                continuation.yield(.failure("The model produced a tool call this app could not use. Try rephrasing, or turn off app tools for this chat."))
                                continuation.finish()
                                return
                            @unknown default:
                                break
                            }
                        }
                        // Record consumption only for a cleanly finished turn.
                        var ids = persisted.map(\.id)
                        var hashes: [Int?] = persisted.map { Self.messageHash($0) }
                        if let pending = request.pendingAssistantID {
                            ids.append(pending)
                            hashes.append(nil)
                        }
                        fedStates[key] = SessionFedState(
                            ids: ids, hashes: hashes,
                            instructionsHash: instructions, toolsHash: definitionHash
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Continues the same session with one round of tool results (all calls
    /// from the previous round together, in a single generation), preserving
    /// its cache.
    func continueWithToolResults(
        conversationID: UUID,
        model: LocalModelInfo,
        results: [(toolCallID: String, toolName: String, result: String)]
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let key = sessionKey(modelID: model.id, conversationID: conversationID)
                    guard !inFlightKeys.contains(key) else {
                        throw LocalModelServiceError.loadFailed("This conversation is already generating a reply.")
                    }
                    inFlightKeys.insert(key)
                    defer { inFlightKeys.remove(key) }

                    guard let session = sessions[key] else {
                        throw LocalModelServiceError.loadFailed("No active model session for this conversation.")
                    }
                    let toolMessages: [Chat.Message] = results.map {
                        .tool($0.result, id: $0.toolCallID, name: $0.toolName)
                    }
                    for try await generation in session.streamDetails(to: toolMessages) {
                        try Task.checkCancellation()
                        switch generation {
                        case .reasoning(let text):
                            if !text.isEmpty { continuation.yield(.reasoning(text)) }
                        case .chunk(let text):
                            if !text.isEmpty { continuation.yield(.content(text)) }
                        case .toolCall(let toolCall):
                            let call = FunctionToolCall(
                                id: toolCall.id ?? UUID().uuidString,
                                name: toolCall.function.name,
                                arguments: argumentsString(toolCall.function.arguments)
                            )
                            continuation.yield(.toolCalls([call]))
                        case .info(let info):
                            continuation.yield(.usage(TokenUsage(inputTokens: info.promptTokenCount, outputTokens: info.generationTokenCount)))
                        case .rejectedToolCall:
                            continuation.yield(.failure("The model produced a tool call this app could not use. Try rephrasing, or turn off app tools for this chat."))
                            continuation.finish()
                            return
                        @unknown default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Conversions

    private func mlxMessages(from messages: [WireMessage]) -> [Chat.Message] {
        messages.map { message in
            switch message.role {
            case .user:
                return .user(foldedContent(message))
            case .assistant:
                return .assistant(foldedContent(message))
            case .system:
                return .system(message.content)
            case .tool:
                return .tool(message.content, id: message.toolCallID, name: message.toolName)
            }
        }
    }

    /// Text-only local models cannot see attachments, so documents fold in
    /// as their extracted text, and media becomes an explicit marker the
    /// model can act on (images via the `ocr_image` tool).
    private func foldedContent(_ message: WireMessage) -> String {
        var text = message.content
        for attachment in message.attachments {
            switch attachment {
            case .document(let extracted):
                if !extracted.isEmpty {
                    text += "\n\n[Attached document]\n" + extracted
                }
            case .image:
                text += "\n\n[Image attached — use the ocr_image tool to read its text.]"
            case .video:
                text += "\n\n[Video attached — this local text model cannot watch video.]"
            case .audio:
                text += "\n\n[Audio attached — this local text model cannot listen to audio.]"
            }
        }
        return text
    }

    private func argumentsString(_ value: [String: MLXLMCommon.JSONValue]) -> String {
        let json = value.mapValues { jsonValueToAny($0) }
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    private func jsonValueToAny(_ value: MLXLMCommon.JSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let n): return n
        case .double(let d): return d
        case .string(let s): return s
        case .array(let items): return items.map { jsonValueToAny($0) }
        case .object(let dict): return dict.mapValues { jsonValueToAny($0) }
        }
    }

    private func sendableParameters(_ value: JSONValue) -> any Sendable {
        switch value {
        case .object(let dict):
            let mapped = dict.mapValues { sendableParameters($0) }
            return mapped as [String: any Sendable]
        case .array(let items):
            return items.map { sendableParameters($0) } as [any Sendable]
        case .string(let s): return s
        case .int(let n): return n
        case .double(let d): return d
        case .bool(let b): return b
        case .null: return NSNull()
        }
    }
}
