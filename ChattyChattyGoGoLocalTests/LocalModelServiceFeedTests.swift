import XCTest
@testable import ChattyChattyGoGoLocal

final class LocalModelServiceFeedTests: XCTestCase {
    private func message(_ role: WireMessage.Role, _ content: String, id: UUID = UUID()) -> WireMessage {
        WireMessage(role: role, content: content, id: id)
    }

    private func fedState(
        for messages: [WireMessage],
        instructions: String? = "sys",
        tools: [FunctionToolDefinition] = []
    ) -> SessionFedState {
        SessionFedState(
            ids: messages.map(\.id),
            hashes: messages.map { LocalModelService.messageHash($0) },
            instructionsHash: LocalModelService.instructionsHash(instructions),
            toolsHash: LocalModelService.toolsHash(tools)
        )
    }

    func testAppendOnlyTranscriptReusesSession() {
        let u1 = message(.user, "one")
        let u2 = message(.user, "two")
        let fed = fedState(for: [u1])
        XCTAssertTrue(LocalModelService.isPrefixExtension(
            fed: fed, persisted: [u1, u2],
            instructionsHash: fed.instructionsHash, toolsHash: fed.toolsHash))
    }

    func testGeneratedAssistantPlaceholderIsExemptFromHashCheck() {
        let u1 = message(.user, "one")
        let assistantID = UUID()
        var fed = fedState(for: [u1])
        fed.ids.append(assistantID)
        fed.hashes.append(nil)
        let finalAnswer = message(.assistant, "the full answer", id: assistantID)
        let u2 = message(.user, "two")
        XCTAssertTrue(LocalModelService.isPrefixExtension(
            fed: fed, persisted: [u1, finalAnswer, u2],
            instructionsHash: fed.instructionsHash, toolsHash: fed.toolsHash))
    }

    func testEditedMessageBreaksPrefix() {
        let u1 = message(.user, "original")
        let fed = fedState(for: [u1])
        let edited = message(.user, "edited", id: u1.id!)
        XCTAssertFalse(LocalModelService.isPrefixExtension(
            fed: fed, persisted: [edited],
            instructionsHash: fed.instructionsHash, toolsHash: fed.toolsHash))
    }

    func testDeletedMessageBreaksPrefix() {
        let u1 = message(.user, "one")
        let a1 = message(.assistant, "answer")
        let u2 = message(.user, "two")
        let fed = fedState(for: [u1, a1, u2])
        XCTAssertFalse(LocalModelService.isPrefixExtension(
            fed: fed, persisted: [u1, u2],
            instructionsHash: fed.instructionsHash, toolsHash: fed.toolsHash))
    }

    func testInstructionsChangeBreaksPrefix() {
        let u1 = message(.user, "one")
        let fed = fedState(for: [u1])
        XCTAssertFalse(LocalModelService.isPrefixExtension(
            fed: fed, persisted: [u1],
            instructionsHash: LocalModelService.instructionsHash("different"),
            toolsHash: fed.toolsHash))
    }

    func testMissingIDsBreakPrefix() {
        let fed = fedState(for: [message(.user, "one")])
        let anonymous = WireMessage(role: .user, content: "one")
        XCTAssertFalse(LocalModelService.isPrefixExtension(
            fed: fed, persisted: [anonymous],
            instructionsHash: fed.instructionsHash, toolsHash: fed.toolsHash))
    }

    func testCoalescedMergesConsecutiveSameRole() {
        let u1 = message(.user, "first")
        let u2 = message(.user, "second")
        let a1 = message(.assistant, "answer one")
        let a2 = message(.assistant, "answer two")
        let merged = ChatViewModel.coalesced([u1, u2, a1, a2])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].content, "first\n\nsecond")
        XCTAssertEqual(merged[0].id, u1.id)
        XCTAssertEqual(merged[1].content, "answer one\n\nanswer two")
    }

    func testEveryPresetHasAContextLimit() {
        for model in LocalModelCatalog.presetModels {
            XCTAssertNotNil(
                LocalModelContext.contextLimits[model.id],
                "\(model.id) is missing from the context-limit table")
        }
        // Regression: the 8B entry was once keyed "lamma-…" and never matched.
        XCTAssertEqual(LocalModelContext.contextLimit(for: "llama-3.1-8b-instruct-mlx-4bit"), 131_072)
        XCTAssertEqual(LocalModelContext.contextLimit(for: "smollm3-3b-mlx-4bit"), 65_536)
        XCTAssertEqual(LocalModelContext.contextLimit(for: "lfm2-1.2b-mlx-4bit"), 128_000)
    }

    func testReadySnapshotRequiresResolvableWeights() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapshot-test-\(UUID().uuidString)", isDirectory: true)
        let snapshot = root.appendingPathComponent("snapshots/abc123", isDirectory: true)
        let blobs = root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("tokenizer.json"))
        let blob = blobs.appendingPathComponent("blob1")
        try Data("weights".utf8).write(to: blob)
        try FileManager.default.createSymbolicLink(
            at: snapshot.appendingPathComponent("model.safetensors"),
            withDestinationURL: blob
        )
        XCTAssertTrue(LocalModelDownloadStore.isReadySnapshot(snapshot))

        // Break the symlink target: the snapshot must no longer count as ready.
        try FileManager.default.removeItem(at: blob)
        XCTAssertFalse(LocalModelDownloadStore.isReadySnapshot(snapshot))
    }

    func testSuitabilityThresholdsOnAn8GiBDevice() {
        let eightGiB: UInt64 = 8 * 1_073_741_824
        func model(estimateGB: Double) -> LocalModelInfo {
            LocalModelInfo(
                id: "fixture",
                displayName: "Fixture",
                repositoryID: "org/fixture",
                downloadSizeBytes: Int64(estimateGB * 1e9),
                runtimeMemoryEstimate: Int64(estimateGB * 1e9),
                summary: "",
                bestFor: [],
                parameters: "1B"
            )
        }
        XCTAssertEqual(model(estimateGB: 1.0).suitability(physicalMemoryBytes: eightGiB), .comfortable)
        XCTAssertEqual(model(estimateGB: 3.5).suitability(physicalMemoryBytes: eightGiB), .suitable)
        XCTAssertEqual(model(estimateGB: 5.0).suitability(physicalMemoryBytes: eightGiB), .tight)
        XCTAssertEqual(model(estimateGB: 7.0).suitability(physicalMemoryBytes: eightGiB), .tooLarge)
        // The same model that is tight on 8 GiB is comfortable on 16 GiB.
        XCTAssertEqual(model(estimateGB: 5.0).suitability(physicalMemoryBytes: eightGiB * 2), .comfortable)
    }

    func testCapabilityLine() {
        let tools = LocalModelInfo(
            id: "lfm2-1.2b-mlx-4bit",
            displayName: "LFM2",
            repositoryID: "mlx-community/LFM2-1.2B-4bit",
            downloadSizeBytes: 700_000_000,
            runtimeMemoryEstimate: 900_000_000,
            summary: "",
            bestFor: [],
            parameters: "1.2B",
            toolCalling: true
        )
        XCTAssertEqual(tools.capabilityLine, "Text · 128K context · Tools")
        XCTAssertFalse(tools.isMultimodal)
    }
}
