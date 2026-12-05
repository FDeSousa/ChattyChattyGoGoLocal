import Foundation
import SwiftData

/// Builds the app's data store.
enum Persistence {
    static let schema = Schema([Conversation.self, Message.self, Attachment.self])

    enum LoadOutcome {
        case loaded(ModelContainer)
        case failed(String)
    }

    /// Opens the on-device store without any fallback. Failures are
    /// reported to the caller (the app shows a recovery screen) instead of
    /// silently falling back to a disposable in-memory store that would
    /// discard everything written into it.
    static func load() -> LoadOutcome {
        do {
            return .loaded(try ModelContainer(for: schema))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Opens the store, crashing if it cannot be read. Kept for previews/tests
    /// and other call sites that cannot present a recovery UI.
    static func makeContainer() -> ModelContainer {
        switch load() {
        case .loaded(let container):
            return container
        case .failed(let message):
            fatalError("Could not open the conversation store: \(message)")
        }
    }
}
