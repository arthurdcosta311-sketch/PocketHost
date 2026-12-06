//
//  AIProjectStore.swift
//  PocketHost
//
//  The websites Code with AI has run in PocketHost. Each one keeps its own
//  folder in the hosted www folder and a tab in Code with AI, until it is
//  deleted.
//

import Foundation

struct AIProject: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    /// The folder under www the site's files live in.
    let folder: String
    var updatedAt: Date
}

@MainActor
final class AIProjectStore: ObservableObject {
    @Published private(set) var projects: [AIProject] = []

    private let key = "pockethost.aiProjects"
    private let defaults = UserDefaults.standard

    init() {
        if let data = defaults.data(forKey: key),
           let stored = try? JSONDecoder().decode([AIProject].self, from: data) {
            projects = stored
        }
    }

    /// Writes the files into the project's folder, creating the project the
    /// first time, and returns it.
    func run(_ files: [CodeFile], name: String, existing: AIProject?, store: FileStore) throws -> AIProject {
        let folder = existing?.folder ?? Self.uniqueFolder(for: name, in: store.root)
        let base = store.root.appendingPathComponent(folder, isDirectory: true)

        for file in files {
            guard let target = Self.target(for: file.path, in: base) else { continue }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try store.write(text: file.content, to: target)
        }

        let project = AIProject(
            id: existing?.id ?? UUID(),
            name: existing?.name ?? name,
            folder: folder,
            updatedAt: Date()
        )
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        } else {
            projects.append(project)
        }
        persist()
        return project
    }

    /// Removes the project's folder and its tab.
    func delete(_ project: AIProject, store: FileStore) throws {
        let folder = store.root.appendingPathComponent(project.folder, isDirectory: true)
        if let entry = store.entry(for: folder) {
            try store.delete(entry)
        }
        projects.removeAll { $0.id == project.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(projects) {
            defaults.set(data, forKey: key)
        }
    }

    /// A file path inside the project folder, or nil when it would leave it.
    private static func target(for path: String, in base: URL) -> URL? {
        let parts = path.split(separator: "/")
            .map(String.init)
            .filter { $0 != "." && $0 != ".." && !$0.isEmpty }
        guard !parts.isEmpty else { return nil }

        let url = parts.reduce(base) { $0.appendingPathComponent($1) }.standardizedFileURL
        return url.path.hasPrefix(base.standardizedFileURL.path + "/") ? url : nil
    }

    private static func uniqueFolder(for name: String, in root: URL) -> String {
        let base = slug(name)
        var candidate = base
        var index = 2
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(index)"
            index += 1
        }
        return candidate
    }

    private static func slug(_ text: String) -> String {
        let mapped = text.lowercased().map { character -> String in
            character.isASCII && (character.isLetter || character.isNumber) ? String(character) : "-"
        }
        let joined = mapped.joined().split(separator: "-").joined(separator: "-")
        return joined.isEmpty ? "site" : String(joined.prefix(40))
    }
}
