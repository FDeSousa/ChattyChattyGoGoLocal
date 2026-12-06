import Foundation

/// Roughly how many tokens a string takes, using the usual characters-per-token rule.
extension String {
    static func estimateTokens(in text: String) -> Int {
        Int((Double(text.count) / 4).rounded(.up))
    }
}

/// Kept for call sites that used to address the estimator on `ModelInfo`.
typealias TokenEstimator = String

/// Context-window assumptions for local models.
enum LocalModelContext {
    static let defaultContextLimit = 32_000
    /// Certain prompts from some tool calls are illustrative; see the preset rows
    /// in `LocalModelCatalog` for the authoritative list.
    static let contextLimits: [String: Int] = [
        "qwen3-0.6b-mlx-4bit": 32_768,
        "llama-3.2-1b-instruct-mlx-4bit": 131_072,
        "gemma-3-1b-it-mlx-4bit": 32_768,
        "deepseek-r1-distill-qwen-1.5b-mlx-4bit": 131_072,
        "lfm2-1.2b-mlx-4bit": 128_000,
        "qwen3-1.7b-mlx-4bit": 32_768,
        "smollm3-3b-mlx-4bit": 65_536,
        "qwen2.5-3b-instruct-mlx-4bit": 32_768,
        "llama-3.2-3b-instruct-mlx-4bit": 131_072,
        "phi-4-mini-instruct-mlx-4bit": 131_072,
        "phi-4-mini-reasoning-mlx-4bit": 131_072,
        "qwen3-4b-mlx-4bit": 32_768,
        "llama-3.1-8b-instruct-mlx-4bit": 131_072,
        "hermes-3-llama-3.1-8b-mlx-4bit": 131_072,
        "lfm3-1.7b-mlx-4bit": 262_144,
        "minicpm5-2b-mlx": 131_072,
        "qwen3.5-0.8b-mlx-4bit": 262_144,
        "qwen3.5-2b-mlx-4bit": 262_144,
        "gemma-3n-e2b-it-lm-mlx-4bit": 32_768
    ]

    static func contextLimit(for modelID: String) -> Int {
        contextLimits[modelID] ?? defaultContextLimit
    }
}

/// Decides which part of a conversation is sent to the model.
enum ContextWindow {
    /// Tokens reserved for the answer, so the request does not fill the window.
    static let outputReserve = 4_096
    /// Never trim below this many messages, even if the window is full.
    static let minimumKeptMessages = 4

    struct Result: Sendable, Equatable {
        let kept: [WireMessage]
        let trimmed: Int
        /// Rough token count of the request that would actually be sent.
        let estimatedTokens: Int
    }

    /// Keeps the newest messages that fit the model's context window.
    ///
    /// The system prompt is not part of the list; the caller sends it separately and it
    /// is accounted for here.
    static func fit(
        _ messages: [WireMessage],
        systemPrompt: String?,
        modelID: String,
        additionalTokens: Int = 0
    ) -> Result {
        let budget = max(1_000, LocalModelContext.contextLimit(for: modelID) - outputReserve)
        var used = String.estimateTokens(in: systemPrompt ?? "") + max(0, additionalTokens)

        var kept: [WireMessage] = []
        var index = messages.count - 1
        while index >= 0 {
            let message = messages[index]
            let cost = estimate(message) + 8
            if used + cost > budget, kept.count >= minimumKeptMessages {
                break
            }
            kept.append(message)
            used += cost
            index -= 1
        }
        kept.reverse()

        return Result(
            kept: kept,
            trimmed: index + 1,
            estimatedTokens: used
        )
    }

    /// Rough token cost of one wire message, including attachment payloads
    /// (extracted document text and base64 media at ~4 characters/token).
    private static func estimate(_ message: WireMessage) -> Int {
        var characters = message.content.count
        characters += message.toolCallID?.count ?? 0
        characters += message.toolName?.count ?? 0
        for call in message.toolCalls {
            characters += call.name.count + call.arguments.count
        }
        for attachment in message.attachments {
            switch attachment {
            case .document(let text):
                characters += text.count
            case .image(_, let base64), .video(_, let base64), .audio(_, let base64):
                characters += base64.count
            }
        }
        return Int((Double(characters) / 4).rounded(.up))
    }
}
