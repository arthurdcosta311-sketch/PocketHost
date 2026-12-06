//
//  LlamaEngine.swift
//  PocketHost
//
//  Runs the GGUF coding model the user provides, on the phone with llama.cpp.
//  Nothing is downloaded: the user picks a .gguf file from Files, it is copied
//  into the app's own storage, and it loads from there. Nothing checks the
//  model's size against the phone's memory.
//

import Foundation
import llama

enum LlamaError: LocalizedError {
    case loadFailed
    case tokenizeFailed
    case decodeFailed
    case notLoaded

    var errorDescription: String? {
        switch self {
        case .loadFailed:
            return "That GGUF file could not be loaded."
        case .tokenizeFailed:
            return "The message could not be turned into tokens."
        case .decodeFailed:
            return "The model could not read the prompt."
        case .notLoaded:
            return "Choose a GGUF model first."
        }
    }
}

/// One loaded model and its context. Only one task uses it at a time, so it can
/// cross the concurrency boundary to run off the main thread.
final class LlamaSession: @unchecked Sendable {
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer

    init(model: OpaquePointer, context: OpaquePointer, vocab: OpaquePointer) {
        self.model = model
        self.context = context
        self.vocab = vocab
    }

    /// Writes `prompt` in the ChatML the coding models are trained on.
    static func chatPrompt(system: String, message: String) -> String {
        "<|im_start|>system\n\(system)<|im_end|>\n"
            + "<|im_start|>user\n\(message)<|im_end|>\n"
            + "<|im_start|>assistant\n"
    }

    func reply(to prompt: String, maxTokens: Int32, onPiece: @escaping (String) -> Void) throws -> String {
        // Every message starts from an empty context.
        if let memory = llama_get_memory(context) {
            llama_memory_clear(memory, true)
        }

        var tokens = [llama_token](repeating: 0, count: prompt.utf8.count + 16)
        let count = llama_tokenize(
            vocab, prompt, Int32(prompt.utf8.count), &tokens, Int32(tokens.count), true, true)
        guard count > 0 else { throw LlamaError.tokenizeFailed }
        tokens.removeLast(tokens.count - Int(count))

        var batch = llama_batch_get_one(&tokens, Int32(tokens.count))
        guard llama_decode(context, batch) == 0 else { throw LlamaError.decodeFailed }

        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())
        guard let chain else { throw LlamaError.decodeFailed }
        defer { llama_sampler_free(chain) }
        llama_sampler_chain_add(chain, llama_sampler_init_top_k(40))
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.95, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(0.3))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(0))

        let eos = llama_vocab_eos(vocab)
        var output = ""
        var generated: Int32 = 0
        while generated < maxTokens {
            let token = llama_sampler_sample(chain, context, -1)
            if token == eos { break }
            llama_sampler_accept(chain, token)

            let piece = piece(for: token)
            output += piece
            onPiece(piece)

            var single = token
            var next = llama_batch_get_one(&single, 1)
            if llama_decode(context, next) != 0 { break }
            generated += 1
        }
        return output
    }

    private func piece(for token: llama_token) -> String {
        var buffer = [CChar](repeating: 0, count: 16)
        var written = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        if written < 0 {
            buffer = [CChar](repeating: 0, count: Int(-written) + 1)
            written = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        }
        guard written > 0 else { return "" }
        return String(cString: buffer)
    }

    func close() {
        llama_free(context)
        llama_model_free(model)
    }
}

@MainActor
final class LlamaEngine: ObservableObject {
    enum State: Equatable {
        case noModel
        case loading
        case ready
        case generating
        case failed(String)
    }

    @Published private(set) var state: State = .noModel
    /// The reply as it streams in, before it is complete.
    @Published private(set) var partialReply = ""
    @Published private(set) var fileName: String?

    private var session: LlamaSession?

    var isBusy: Bool { state == .loading || state == .generating }
    /// Whether a model is in memory and can answer.
    var isLoaded: Bool { session != nil }

    var statusText: String {
        switch state {
        case .noModel:
            return "Choose a .gguf model from Files. Nothing is downloaded to this phone."
        case .loading:
            return "Loading the model…"
        case .ready:
            return fileName.map { "\($0) is ready" } ?? "Model ready"
        case .generating:
            return "Writing…"
        case .failed(let text):
            return text
        }
    }

    static func directory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("CodingModel", isDirectory: true)
    }

    /// Copies the file the user picked into the app's own storage and loads it.
    func adopt(url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        state = .loading
        partialReply = ""
        do {
            let folder = Self.directory()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(url.lastPathComponent)
            if destination.path != url.path {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: url, to: destination)
            }
            try await load(path: destination.path, name: url.lastPathComponent)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func load(path: String, name: String) async throws {
        unload()
        state = .loading

        let loaded = try await Task.detached(priority: .userInitiated) {
            () throws -> (OpaquePointer, OpaquePointer, OpaquePointer) in
            llama_backend_init()

            var params = llama_model_default_params()
            params.n_gpu_layers = 999
            guard let model = llama_model_load_from_file(path, params) else {
                throw LlamaError.loadFailed
            }
            guard let vocab = llama_model_get_vocab(model) else {
                llama_model_free(model)
                throw LlamaError.loadFailed
            }
            var contextParams = llama_context_default_params()
            contextParams.n_ctx = 8192
            contextParams.n_batch = 2048
            guard let context = llama_init_from_model(model, contextParams) else {
                llama_model_free(model)
                throw LlamaError.loadFailed
            }
            return (model, context, vocab)
        }.value

        session = LlamaSession(model: loaded.0, context: loaded.1, vocab: loaded.2)
        fileName = name
        state = .ready
    }

    /// Sends one message and returns the whole reply.
    func reply(to message: String, attached: [String] = []) async throws -> String {
        guard let session else { throw LlamaError.notLoaded }
        state = .generating
        partialReply = ""

        let body = (attached + [message]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let prompt = LlamaSession.chatPrompt(
            system: HTMLCodingSkill.instructions,
            message: body)

        defer {
            partialReply = ""
            if state == .generating { state = .ready }
        }

        let output = try await Task.detached(priority: .userInitiated) {
            try session.reply(to: prompt, maxTokens: 4096) { piece in
                Task { @MainActor in
                    self.partialReply += piece
                }
            }
        }.value
        return output
    }

    private func unload() {
        session?.close()
        session = nil
        fileName = nil
        state = .noModel
    }
}
