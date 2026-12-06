//
//  ImageEngine.swift
//  PocketHost
//
//  Draws pictures with the Stable Diffusion model the user picks. The model is
//  downloaded only when the user taps Download, and the picture is saved into
//  the hosted folder.
//

import Foundation
import MLX

@MainActor
final class ImageEngine: ObservableObject {
    enum EngineError: LocalizedError {
        case unsupported
        case noOutput
        case notDownloaded

        var errorDescription: String? {
            switch self {
            case .unsupported: return "This model cannot draw from a text prompt."
            case .noOutput: return "The model produced no picture."
            case .notDownloaded: return "Download the image model first with the Download button."
            }
        }
    }

    static let choices: [StableDiffusionConfiguration.Preset] = [
        .sdTurbo, .sd15, .dreamShaper8, .base, .sdxlTurbo, .ssd1b, .vega,
    ]

    static func title(for preset: StableDiffusionConfiguration.Preset) -> String {
        switch preset {
        case .sdTurbo: return "SD Turbo (fastest)"
        case .sd15: return "Stable Diffusion 1.5"
        case .dreamShaper8: return "DreamShaper 8"
        case .base: return "Stable Diffusion 2.1"
        case .sdxlTurbo: return "SDXL Turbo"
        case .ssd1b: return "SSD-1B"
        case .vega: return "Segmind Vega"
        }
    }

    @Published var preset: StableDiffusionConfiguration.Preset = .sdTurbo
    @Published private(set) var status = ""
    @Published private(set) var isWorking = false

    /// Whether the chosen model's files are already on the phone.
    func isDownloaded(_ preset: StableDiffusionConfiguration.Preset) -> Bool {
        let id = preset.configuration.id
        return LocalModelDownloader.isInstalled(id)
    }

    /// Downloads the chosen model. Runs only when the user taps Download.
    func download() async throws {
        isWorking = true
        defer { isWorking = false }
        status = "Downloading the model"
        try await preset.configuration.download()
        status = ""
    }

    /// Draws `prompt` and saves the picture into `folder`. The model must be
    /// downloaded first.
    func generate(prompt: String, into folder: URL) async throws -> URL {
        isWorking = true
        defer { isWorking = false }

        let configuration = preset.configuration
        guard isDownloaded(preset) else { throw EngineError.notDownloaded }

        status = "Drawing"
        let output = folder.appendingPathComponent("image-\(Int(Date().timeIntervalSince1970)).png")
        try await Task.detached(priority: .userInitiated) {
            guard let generator = try configuration.textToImageGenerator(
                configuration: LoadConfiguration(float16: true)
            ) else {
                throw EngineError.unsupported
            }
            generator.ensureLoaded()

            var parameters = configuration.defaultParameters()
            parameters.prompt = prompt

            var latent: MLXArray?
            for step in generator.generateLatents(parameters: parameters) {
                eval(step)
                latent = step
            }
            guard let latent else { throw EngineError.noOutput }

            let decoded = generator.decode(xt: latent)
            eval(decoded)
            try SDImage((decoded[0] * 255).asType(.uint8)).save(url: output)
        }.value

        status = ""
        return output
    }
}
