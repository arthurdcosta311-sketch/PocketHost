//
//  LocalChatEngine.swift
//  PocketHost
//
//  Runs the coding model the user provides, on the phone with MLX. Nothing is
//  downloaded until the user asks for it with Download. The HTML coding skill
//  is part of every session. Nothing checks the model's size against memory.
//

import Foundation
import MLXLLM
import MLXLMCommon
import MLXLMTransformers

@MainActor
final class LocalChatEngine: ObservableObject {
    enum State: Equatable {
        case noModel
        case downloading(String)
        case downloaded
        case loading
        case ready
        case generating
        case failed(String)
    }

    private static let repoKey = "pockethost.codingModelRepo"

    /// The Hugging Face repository the user provided, such as
    /// `mlx-community/Qwen2.5-Coder-3B-Instruct-4bit`.
    @Published var repoID: String {
        didSet {
            UserDefaults.standard.set(repoID, forKey: Self.repoKey)
            if repoID.trimmingCharacters(in: .whitespacesAndNewlines) != loadedRepoID {
                unload()
            }
        }
    }

    @Published private(set) var state: State
    /// The reply as it streams in, before it is complete.
    @Published private(set) var partialReply = ""

    private var session: ChatSession?
    private var loadedRepoID: String?

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.repoKey) ?? ""
        repoID = saved
        let id = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty {
            state = .noModel
        } else if LocalModelDownloader.isInstalled(id) {
            state = .downloaded
        } else {
            state = .noModel
        }
    }

    var trimmedRepoID: String {
        repoID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isBusy: Bool {
        switch state {
        case .downloading, .loading, .generating: return true
        case .noModel, .downloaded, .ready, .failed: return false
        }
    }

    /// Whether the model is on the phone and can be loaded.
    var isInstalled: Bool {
        !trimmedRepoID.isEmpty && LocalModelDownloader.isInstalled(trimmedRepoID)
    }

    var statusText: String {
        switch state {
        case .noModel:
            return trimmedRepoID.isEmpty
                ? "Enter a Hugging Face model ID above, such as mlx-community/Qwen2.5-Coder-3B-Instruct-4bit."
                : "Download this model to use it."
        case .downloading(let text):
            return text
        case .downloaded:
            return "Downloaded. It loads when you send the first message."
        case .loading:
            return "Loading the model…"
        case .ready:
            return "Model ready"
        case .generating:
            return "Writing…"
        case .failed(let text):
            return text
        }
    }

    /// Downloads the model the user provided. Runs only when they tap Download.
    func download() async {
        let id = trimmedRepoID
        guard !id.isEmpty, !isBusy else { return }
        if LocalModelDownloader.isInstalled(id) {
            state = .downloaded
            return
        }
        state = .downloading("Preparing \(id)")
        do {
            try await LocalModelDownloader.install(id) { text in
                self.state = .downloading(text)
            }
            state = .downloaded
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Loads the downloaded model into memory, once per model.
    func ensureLoaded() async throws {
        let id = trimmedRepoID
        if session != nil, loadedRepoID == id { return }
        guard LocalModelDownloader.isInstalled(id) else {
            throw LocalAIError.notDownloaded
        }
        state = .loading
        do {
            let container = try await loadModelContainer(
                from: LocalModelDownloader.directory(for: id))
            session = ChatSession(
                container,
                instructions: HTMLCodingSkill.instructions,
                generateParameters: GenerateParameters(maxTokens: 4096, temperature: 0.4)
            )
            loadedRepoID = id
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Sends one message and returns the whole reply.
    func reply(to prompt: String) async throws -> String {
        guard let session else { throw LocalAIError.notLoaded }
        state = .generating
        partialReply = ""
        defer {
            partialReply = ""
            if state == .generating { state = .ready }
        }

        var output = ""
        for try await chunk in session.streamResponse(to: prompt) {
            output += chunk
            partialReply = output
        }
        return output
    }

    private func unload() {
        session = nil
        loadedRepoID = nil
        state = isInstalled ? .downloaded : .noModel
    }
}

enum LocalAIError: LocalizedError {
    case notLoaded
    case notDownloaded

    var errorDescription: String? {
        switch self {
        case .notLoaded:
            return "The model is not loaded yet."
        case .notDownloaded:
            return "Download the model first with the Download button."
        }
    }
}
