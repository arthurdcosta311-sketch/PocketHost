//
//  FileStore.swift
//  PocketHost
//
//  The files the server hands out. They live in Documents/www, which is also
//  visible in the Files app, so sites can be dropped in from a Mac or iCloud.
//

import Foundation

enum FileStoreError: LocalizedError {
    case invalidName
    case alreadyExists(String)
    case writeFailed
    case readFailed

    var errorDescription: String? {
        switch self {
        case .invalidName:
            return "That name cannot be used."
        case .alreadyExists(let name):
            return "\(name) already exists here."
        case .writeFailed:
            return "The file could not be saved."
        case .readFailed:
            return "The file could not be read as text."
        }
    }
}

final class FileStore: ObservableObject {
    let root: URL

    /// Bumped whenever something on disk changes, so views can refresh.
    @Published private(set) var version = 0

    struct Entry: Identifiable, Equatable {
        let url: URL
        let name: String
        let isDirectory: Bool
        let size: Int64
        let modified: Date

        var id: String { url.path }
        var fileExtension: String { url.pathExtension.lowercased() }

        var isHTML: Bool { ["html", "htm", "xhtml"].contains(fileExtension) }
        var isEditable: Bool { FileStore.isEditable(url) }
        var isImage: Bool {
            [
                "png", "apng", "jpg", "jpeg", "jpe", "gif", "webp", "heic", "heif",
                "avif", "avifs", "svg", "svgz", "bmp", "tiff", "tif", "ico", "icns",
                "jp2", "jxl", "psd", "exr", "hdr", "ktx2", "dds", "tga", "qoi",
                "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "eps", "ai"
            ].contains(fileExtension)
        }

        var sizeText: String {
            isDirectory ? "Folder" : FileStore.sizeText(size)
        }

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.url == rhs.url
        }
    }

    static let editableExtensions: Set<String> = [
        "html", "htm", "xhtml", "css", "scss", "sass", "less", "styl",
        "js", "mjs", "cjs", "jsx", "ts", "tsx", "vue", "svelte", "astro",
        "json", "jsonc", "json5", "jsonl", "ndjson", "geojson", "map", "webmanifest",
        "yml", "yaml", "toml", "ini", "conf", "config", "properties", "env", "lock",
        "txt", "md", "markdown", "csv", "tsv", "log", "srt", "vtt",
        "m3u8", "m3u", "mpd", "pls", "smil",
        "xml", "svg", "plist", "sql", "graphql", "gql", "proto",
        "py", "rb", "php", "sh", "zsh", "bash", "bat", "ps1", "lua", "pl", "r",
        "go", "rs", "java", "kt", "kts", "swift", "c", "h", "hpp", "cpp", "cc", "cs",
        "dockerfile", "containerfile", "gitignore", "gitattributes", "dockerignore",
        "editorconfig", "npmrc", "babelrc", "eslintrc", "prettierrc", "tf", "tfvars",
        "glsl", "frag", "vert", "wgsl", "hlsl", "metal",
        "dart", "scala", "clj", "cljs", "cljc", "edn", "ex", "exs", "erl", "hrl",
        "hs", "lhs", "ml", "mli", "nim", "zig", "v", "sol", "asm", "s", "cmd",
        "fish", "tcl", "awk", "sed", "jl", "m", "mm", "pm", "coffee", "elm",
        "purs", "re", "rei", "groovy", "gradle", "cmake", "mk", "ninja", "bazel",
        "bzl", "nix", "dhall", "jsonnet", "hcl", "nginx", "htaccess", "service",
        "desktop", "xcconfig", "pbxproj", "storyboard", "xib", "strings",
        "stringsdict", "po", "pot", "ipynb", "rmd", "qmd", "adoc", "asciidoc",
        "rst", "textile", "org", "wiki", "podspec", "gemspec", "diff", "patch",
        "manifest", "appcache", "robots", "sitemap", "tex", "latex", "bib", "ris",
        "gpx", "kml", "ics", "vcf", "pem", "crt", "key", "pub", "asc"
    ]

    /// Files that are text even though they carry no extension.
    static let editableNames: Set<String> = [
        "dockerfile", "containerfile", "makefile", "procfile", "gemfile",
        "brewfile", "rakefile", "vagrantfile", "justfile", "license", "licence",
        "readme", "changelog", "authors", "notice", "cmakelists",
        "podfile", "caddyfile", "jenkinsfile", "fastfile", "berksfile",
        "guardfile", "capfile", "thorfile", "procfile.dev", "docker-compose",
        "robots.txt", "humans.txt", "security.txt", ".htaccess"
    ]

    static func isEditable(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let fileExtension = url.pathExtension.lowercased()

        if !fileExtension.isEmpty { return editableExtensions.contains(fileExtension) }
        if editableNames.contains(name) { return true }
        if name.hasPrefix("dockerfile") || name.hasPrefix("containerfile") { return true }
        return name.hasPrefix(".")
    }

    /// Starter contents for a new file, based on what it is going to be.
    static func template(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "html", "htm", "xhtml":
            return htmlTemplate
        case "css", "scss", "sass", "less":
            return "/* \(name) */\n"
        case "js", "mjs", "cjs", "jsx":
            return "// \(name)\n"
        case "ts", "tsx":
            return "// \(name)\n"
        case "json", "jsonc", "json5", "geojson":
            return "{}\n"
        case "md", "markdown":
            return "# \(((name as NSString).deletingPathExtension))\n\n"
        case "svg":
            return svgTemplate(name: name)
        case "yml", "yaml":
            return "# \(name)\n"
        case "toml", "ini", "conf", "properties", "env":
            return "# \(name)\n"
        case "py":
            return "#!/usr/bin/env python3\n# \(name)\n\n"
        case "sh", "bash", "zsh", "fish":
            return "#!/bin/sh\n# \(name)\n\nset -eu\n"
        case "sql":
            return "-- \(name)\n\n"
        case "xml", "plist", "sitemap":
            return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        case "csv":
            return "name,value\n"
        case "tsv":
            return "name\tvalue\n"
        case "txt", "log":
            return ""
        case "vtt":
            return "WEBVTT\n\n"
        case "m3u8":
            return "#EXTM3U\n"
        case "webmanifest", "manifest":
            return "{\n  \"name\": \"\",\n  \"start_url\": \"/\"\n}\n"
        case "graphql", "gql":
            return "# \(name)\n"
        case "rs", "go", "c", "h", "cpp", "cs", "java", "kt", "swift":
            return "// \(name)\n"
        default:
            return ""
        }
    }

    private static func svgTemplate(name: String) -> String {
        let title = (name as NSString).deletingPathExtension
        return """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="100" height="100">
          <title>\(title)</title>
          <rect width="100" height="100" rx="18" fill="#0b1220"/>
          <circle cx="50" cy="50" r="26" fill="none" stroke="#4da3ff" stroke-width="4"/>
        </svg>

        """
    }

    static let htmlTemplate = #"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>New page</title>
    <style>
      body {
        margin: 0; min-height: 100vh; display: grid; place-items: center;
        background: #060b13; color: #e8eef7;
        font: 400 16px/1.6 -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
      }
      main { text-align: center; padding: 24px; }
      h1 { font-size: 28px; letter-spacing: -0.02em; margin: 0 0 10px; }
      p { color: #8fa2b8; margin: 0; }
    </style>
    </head>
    <body>
    <main>
      <h1>It works.</h1>
      <p>Edit this file in PocketHost.</p>
    </main>
    </body>
    </html>
    """#

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        root = documents.appendingPathComponent("www", isDirectory: true)
    }

    // MARK: - Reading

    func contents(of directory: URL) -> [Entry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var entries: [Entry] = []
        for url in urls {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }

            let values = try? url.resourceValues(forKeys: Set(keys))
            entries.append(
                Entry(
                    url: url,
                    name: name,
                    isDirectory: values?.isDirectory ?? false,
                    size: Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? .distantPast
                )
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    func entry(for url: URL) -> Entry? {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        guard values != nil else { return nil }
        return Entry(
            url: url,
            name: url.lastPathComponent,
            isDirectory: values?.isDirectory ?? false,
            size: Int64(values?.fileSize ?? 0),
            modified: values?.contentModificationDate ?? .distantPast
        )
    }

    func readText(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), data.count < 8_000_000 else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(data: data, encoding: .isoLatin1)
    }

    func webPath(for url: URL) -> String {
        WebPath.path(for: url, in: root)
    }

    func totalFileCount() -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var count = 0
        for case let url as URL in enumerator {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDirectory { count += 1 }
        }
        return count
    }

    // MARK: - Writing

    func write(text: String, to url: URL) throws {
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw FileStoreError.writeFailed
        }
        bump()
    }

    /// Replaces everything in the hosted folder with this set of files, used
    /// when a published site is brought back for editing.
    func replaceAll(with files: [(path: String, data: Data)]) throws {
        let manager = FileManager.default
        let base = root.standardizedFileURL.path

        if let contents = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) {
            for url in contents {
                try? manager.removeItem(at: url)
            }
        }

        for file in files {
            let url = root.appendingPathComponent(file.path).standardizedFileURL
            guard url.path.hasPrefix(base + "/") else { continue }

            try? manager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            guard (try? file.data.write(to: url, options: .atomic)) != nil else {
                throw FileStoreError.writeFailed
            }
        }

        bump()
    }

    func createFile(named name: String, in directory: URL, content: String? = nil) throws -> URL {
        var clean = sanitize(name)
        guard !clean.isEmpty else { throw FileStoreError.invalidName }

        // A name with no dot is only assumed to be a page when it is not one of
        // the text files that have never carried an extension.
        if !clean.contains(".") {
            let lower = clean.lowercased()
            let extensionless = Self.editableNames.contains(lower)
                || lower.hasPrefix("dockerfile")
                || lower.hasPrefix("containerfile")
            if !extensionless { clean += ".html" }
        }

        let url = directory.appendingPathComponent(clean)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw FileStoreError.alreadyExists(clean)
        }

        let body = content ?? FileStore.template(for: clean)
        guard (try? body.write(to: url, atomically: true, encoding: .utf8)) != nil else {
            throw FileStoreError.writeFailed
        }
        bump()
        return url
    }

    func createFolder(named name: String, in directory: URL) throws {
        let clean = sanitize(name)
        guard !clean.isEmpty, !clean.hasPrefix(".") else { throw FileStoreError.invalidName }

        let url = directory.appendingPathComponent(clean, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw FileStoreError.alreadyExists(clean)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw FileStoreError.writeFailed
        }
        bump()
    }

    func rename(_ entry: Entry, to newName: String) throws {
        let clean = sanitize(newName)
        guard !clean.isEmpty, !clean.hasPrefix(".") else { throw FileStoreError.invalidName }
        guard !isRoot(entry.url) else { throw FileStoreError.invalidName }

        let destination = entry.url.deletingLastPathComponent().appendingPathComponent(clean)
        guard destination.standardizedFileURL != entry.url.standardizedFileURL else { return }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw FileStoreError.alreadyExists(clean)
        }
        do {
            try FileManager.default.moveItem(at: entry.url, to: destination)
        } catch {
            throw FileStoreError.writeFailed
        }
        bump()
    }

    func delete(_ entry: Entry) throws {
        guard !isRoot(entry.url) else { throw FileStoreError.invalidName }
        do {
            try FileManager.default.removeItem(at: entry.url)
        } catch {
            throw FileStoreError.writeFailed
        }
        bump()
    }

    /// Copies a file or a whole folder picked in the Files app into `directory`.
    /// A zip archive is unpacked into a folder named after it instead, and the
    /// number of files that landed in the folder is returned.
    @discardableResult
    func importItem(at source: URL, into directory: URL) throws -> Int {
        if source.pathExtension.lowercased() == "zip" {
            let folder = uniqueURL(for: source.deletingPathExtension().lastPathComponent, in: directory)
            let count = try ZipArchive.extract(source, into: folder)
            bump()
            return count
        }

        let destination = uniqueURL(for: source.lastPathComponent, in: directory)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            throw FileStoreError.writeFailed
        }
        bump()
        return 1
    }

    /// Unpacks a Scratch 3 project (`.sb3`) into a folder under `scratch/`
    /// and returns that folder, which the player then runs. A project takes
    /// its folder over from the last time it was unpacked, so running it
    /// again does not fill the hosted folder with copies.
    @discardableResult
    func importScratchProject(at source: URL) throws -> URL {
        let parent = root.appendingPathComponent(ScratchProject.folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let name = sanitize(source.deletingPathExtension().lastPathComponent)
        let folder = parent.appendingPathComponent(name.isEmpty ? "project" : name, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)

        let count = try ZipArchive.extract(source, into: folder)
        let manifest = folder.appendingPathComponent("project.json")
        guard count > 0, FileManager.default.fileExists(atPath: manifest.path) else {
            try? FileManager.default.removeItem(at: folder)
            throw ScratchProjectError.notAProject
        }

        bump()
        return folder
    }

    // MARK: - Seeding

    @discardableResult
    func seedIfNeeded() -> Bool {
        ensureRoot()

        let marker = root.appendingPathComponent(".pockethost-seeded")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return false }

        writeSamples(overwriting: false)
        try? Data().write(to: marker)
        bump()
        return true
    }

    func restoreSamples() {
        ensureRoot()
        writeSamples(overwriting: true)
        bump()
    }

    // MARK: - Helpers

    private func writeSamples(overwriting: Bool) {
        let manager = FileManager.default
        for sample in SampleSite.pages {
            let fileURL = root.appendingPathComponent(sample.path)
            let directory = fileURL.deletingLastPathComponent()

            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            if !overwriting, manager.fileExists(atPath: fileURL.path) { continue }
            try? sample.content.write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    private func ensureRoot() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func isRoot(_ url: URL) -> Bool {
        url.standardizedFileURL == root.standardizedFileURL
    }

    private func uniqueURL(for name: String, in directory: URL) -> URL {
        let base = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: base.path) else { return base }

        let ext = base.pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    private func sanitize(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        return trimmed.components(separatedBy: forbidden).joined()
    }

    private func bump() {
        version += 1
    }

    static func sizeText(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 KB" }
        return sizeFormatter.string(fromByteCount: bytes)
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
}
