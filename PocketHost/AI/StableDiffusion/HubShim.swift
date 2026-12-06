//
//  HubShim.swift
//  PocketHost
//
//  A small stand-in for the HubApi the vendored Stable Diffusion port was
//  written against. It fetches only the files of the preset the user chose,
//  and only when they ask to draw with it, into Application Support.
//

import Foundation

public struct SDRepo: Sendable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}


public struct HubApi: Sendable {
    enum DownloadError: LocalizedError {
        case badResponse(String)

        var errorDescription: String? {
            switch self {
            case .badResponse(let path):
                return "The model file \(path) could not be downloaded."
            }
        }
    }

    public init() {}

    /// Where a repository's files live on this device.
    public func localRepoLocation(_ repo: SDRepo) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("StableDiffusion", isDirectory: true)
            .appendingPathComponent(repo.id.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    /// Downloads the listed files that are not on the device yet.
    public func snapshot(
        from repo: SDRepo,
        matching patterns: [String],
        progressHandler: @escaping (Progress) -> Void
    ) async throws {
        let directory = localRepoLocation(repo)
        let progress = Progress(totalUnitCount: Int64(patterns.count))
        progressHandler(progress)

        for path in patterns {
            let destination = directory.appendingPathComponent(path)
            if !FileManager.default.fileExists(atPath: destination.path) {
                guard let source = URL(string: "https://huggingface.co/\(repo.id)/resolve/main/\(path)") else {
                    throw DownloadError.badResponse(path)
                }
                let (temporary, response) = try await URLSession.shared.download(from: source)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw DownloadError.badResponse(path)
                }
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
            progress.completedUnitCount += 1
            progressHandler(progress)
        }
    }
}
