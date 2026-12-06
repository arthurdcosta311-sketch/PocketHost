//
//  LocalModelDownloader.swift
//  PocketHost
//
//  Fetches an MLX model's files from Hugging Face into the app's own storage
//  the first time it is needed, then the model loads from there.
//

import Foundation

@MainActor
enum LocalModelDownloader {
    enum DownloadError: LocalizedError {
        case listingFailed(String)
        case fileFailed(String)

        var errorDescription: String? {
            switch self {
            case .listingFailed(let repo):
                return "The file list for \(repo) could not be read from Hugging Face."
            case .fileFailed(let file):
                return "\(file) could not be downloaded."
            }
        }
    }

    static func directory(for repoID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(repoID.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    /// True once every file of the repository has been downloaded.
    static func isInstalled(_ repoID: String) -> Bool {
        FileManager.default.fileExists(atPath: directory(for: repoID).appendingPathComponent(".complete").path)
    }

    /// Downloads the repository's files that are not on the device yet.
    static func install(_ repoID: String, progress: @MainActor @escaping (String) -> Void) async throws {
        let listing = URL(string: "https://huggingface.co/api/models/\(repoID)")!
        let (data, response) = try await URLSession.shared.data(from: listing)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let siblings = json["siblings"] as? [[String: Any]] else {
            throw DownloadError.listingFailed(repoID)
        }
        let files = siblings
            .compactMap { $0["rfilename"] as? String }
            .filter { !$0.hasPrefix(".") && $0 != "README.md" }

        let destination = directory(for: repoID)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        for (index, name) in files.enumerated() {
            let target = destination.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: target.path) { continue }
            progress("Downloading \(index + 1) of \(files.count): \(name)")

            let source = URL(string: "https://huggingface.co/\(repoID)/resolve/main/\(name)")!
            let (temporary, fileResponse) = try await URLSession.shared.download(from: source)
            guard (fileResponse as? HTTPURLResponse)?.statusCode == 200 else {
                throw DownloadError.fileFailed(name)
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: temporary, to: target)
        }

        FileManager.default.createFile(atPath: destination.appendingPathComponent(".complete").path, contents: nil)
    }
}
