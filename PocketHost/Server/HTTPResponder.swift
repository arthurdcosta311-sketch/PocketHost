//
//  HTTPResponder.swift
//  PocketHost
//
//  Turns an HTTP request into a response: files, folder listings, redirects
//  and errors, with byte-range support for media.
//

import Foundation

struct HTTPResponder {
    let root: URL
    let directoryListing: Bool
    let cors: Bool

    /// Whether the device that fetched a file is allowed to keep it. On, the
    /// bytes live in the client's own cache instead of on this phone.
    let cachesOnDevice: Bool

    private enum RangeResult {
        case satisfiable(Int64, Int64)
        case unsatisfiable
    }

    // MARK: - Dispatch

    func respond(to request: HTTPRequest, body: Data? = nil) -> HTTPResponse {
        withCORS(dispatch(to: request, body: body), request: request)
    }

    /// API clients need the cross-origin pieces on every answer, including
    /// errors and preflights, or a range request from a page fails with a CORS
    /// error the player can only report as "cannot load".
    private func withCORS(_ response: HTTPResponse, request: HTTPRequest) -> HTTPResponse {
        guard cors else { return response }

        var response = response
        response.headers["Access-Control-Allow-Origin"] = "*"
        response.headers["Access-Control-Expose-Headers"] = "Content-Length, Content-Range, Accept-Ranges, ETag, Last-Modified"

        if request.method == "OPTIONS" {
            response.headers["Access-Control-Allow-Methods"] = "GET, HEAD, OPTIONS"
            response.headers["Access-Control-Allow-Headers"] = request.headers["access-control-request-headers"]
                ?? "Range, Content-Type, If-None-Match, If-Modified-Since"
            response.headers["Access-Control-Max-Age"] = "86400"
        }

        return response
    }

    private func dispatch(to request: HTTPRequest, body: Data? = nil) -> HTTPResponse {
        if request.path == WebCrypto.endpointPath {
            switch request.method {
            case "POST":
                if let body, !body.isEmpty {
                    return WebCrypto.handle(body)
                }
                return WebCrypto.handle(query: request.query)
            case "GET", "HEAD":
                return WebCrypto.handle(query: request.query)
            case "OPTIONS":
                return WebCrypto.options()
            default:
                break
            }
        }

        if request.path == WebCryptoShim.scriptPath,
           request.method == "GET" || request.method == "HEAD" {
            return WebCryptoShim.response(
                forHead: request.method == "HEAD",
                cacheControl: Self.cacheControl(mimeType: "application/javascript", onDevice: cachesOnDevice),
                cors: cors
            )
        }

        // Live reload: the script a page polls with and the revision it reads.
        // Both are answered here, so a page never leaves this phone for them.
        if request.method == "GET" || request.method == "HEAD" {
            if request.path == LiveReload.scriptPath {
                return LiveReload.scriptResponse(forHead: request.method == "HEAD", cors: cors)
            }
            if request.path == LiveReload.revisionPath {
                return LiveReload.revisionResponse(forHead: request.method == "HEAD", cors: cors)
            }
        }

        // The Scratch player is part of the app, so a project runs without
        // anything being fetched from the internet.
        if request.method == "GET" || request.method == "HEAD",
           let scratch = ScratchPlayer.response(
               path: request.path,
               forHead: request.method == "HEAD",
               pageCache: Self.cacheControl(mimeType: "text/html", onDevice: cachesOnDevice),
               scriptCache: Self.cacheControl(mimeType: "application/javascript", onDevice: cachesOnDevice),
               cors: cors
           ) {
            return scratch
        }

        if request.method == "OPTIONS" {
            var headers: [String: String] = [
                "Allow": request.path == WebCrypto.endpointPath ? "GET, HEAD, POST, OPTIONS" : "GET, HEAD, OPTIONS",
                "Cache-Control": "no-store",
                "Content-Length": "0"
            ]
            if cors {
                headers["Access-Control-Allow-Origin"] = "*"
                headers["Access-Control-Allow-Methods"] = "GET, HEAD, OPTIONS"
                headers["Access-Control-Allow-Headers"] = request.headers["access-control-request-headers"]
                    ?? "Range, Content-Type, If-None-Match, If-Modified-Since"
                headers["Access-Control-Max-Age"] = "86400"
            }
            return HTTPResponse(status: .noContent, headers: headers, body: .empty)
        }

        guard request.method == "GET" || request.method == "HEAD" else {
            var response = Self.message(
                .methodNotAllowed,
                title: "Method not allowed",
                detail: "PocketHost answers GET and HEAD, plus POST, GET and OPTIONS on its own crypto endpoint."
            )
            response.headers["Allow"] = "GET, HEAD, POST, OPTIONS"
            return response
        }

        if let api = StreamAPI.handle(request, cors: cors) {
            return api
        }

        guard let decoded = request.target.removingPercentEncoding,
              !decoded.contains("\0"),
              decoded.count < 4096
        else {
            return Self.message(
                .badRequest,
                title: "Bad request",
                detail: "The requested path could not be decoded."
            )
        }

        let pathOnly = decoded.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? "/"
        let path = pathOnly.hasPrefix("/") ? pathOnly : "/" + pathOnly
        let relative = String(path.dropFirst())
        let rootURL = root.standardizedFileURL
        let candidate = rootURL.appendingPathComponent(relative.isEmpty ? "." : relative).standardizedFileURL
        let rootPath = rootURL.path

        guard candidate.path == rootPath || candidate.path.hasPrefix(rootPath + "/") else {
            return Self.message(
                .forbidden,
                title: "Outside the hosted folder",
                detail: "That path points outside the folder PocketHost is serving."
            )
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) else {
            return Self.message(
                .notFound,
                title: "Not found",
                detail: "There is no file at \(path) in the hosted folder."
            )
        }

        if isDirectory.boolValue {
            if !path.hasSuffix("/") {
                var location = path + "/"
                if let query = request.query { location += "?" + query }
                return HTTPResponse(
                    status: .movedPermanently,
                    headers: ["Location": location, "Content-Length": "0"],
                    body: .empty
                )
            }

            if Self.wantsJSON(request) {
                return jsonListingResponse(at: candidate, path: path, method: request.method)
            }

            for indexName in ["index.html", "index.htm", "index.xhtml"] {
                let indexURL = candidate.appendingPathComponent(indexName)
                if FileManager.default.fileExists(atPath: indexURL.path) {
                    return fileResponse(at: indexURL, request: request)
                }
            }

            guard directoryListing else {
                return Self.message(
                    .forbidden,
                    title: "No index page",
                    detail: "This folder has no index.html and directory listings are turned off in Settings."
                )
            }

            return listingResponse(at: candidate, path: path, method: request.method)
        }

        return fileResponse(at: candidate, request: request)
    }

    // MARK: - Files

    private func fileResponse(at url: URL, request: HTTPRequest) -> HTTPResponse {
        let mimeType = MIMEType.type(forPath: url.path)

        let total = Self.fileSize(at: url)
        let modified = Self.modificationDate(at: url)

        // The bytes that go out are not always the bytes on disk: documents get
        // the Web Crypto shim and preload hints added. The validator has to
        // carry that revision, or a client holding a page from before those
        // edits revalidates as current and never receives the shim.
        let etag = "\"\(total)-\(Int(modified.timeIntervalSince1970))-\(Self.representationRevision)\""

        var headers: [String: String] = [
            "Content-Type": mimeType,
            "Cache-Control": Self.cacheControl(mimeType: mimeType, onDevice: cachesOnDevice),
            "Accept-Ranges": "bytes",
            "ETag": etag,
            "Last-Modified": Self.httpDate(modified)
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        // A client that already holds this copy gets nothing but a 304, which
        // is what makes repeat navigations feel instant.
        if request.headers["range"] == nil,
           Self.isNotModified(request: request, etag: etag, modified: modified) {
            headers["Content-Length"] = "0"
            return HTTPResponse(status: .notModified, headers: headers, body: .empty)
        }

        var status = HTTPStatus.ok
        var offset: Int64 = 0
        var length = total

        if let rangeHeader = request.headers["range"] {
            switch Self.parseRange(rangeHeader, total: total) {
            case .satisfiable(let start, let end):
                offset = start
                length = end - start + 1
                status = .partialContent
                headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
            case .unsatisfiable:
                headers["Content-Range"] = "bytes */\(total)"
                headers["Content-Length"] = "0"
                return HTTPResponse(status: .rangeNotSatisfiable, headers: headers, body: .empty)
            case .none:
                break
            }
        }

        // Files are streamed in chunks, so a response costs the same memory
        // whatever its size. There is no ceiling to police: every file the
        // folder holds is served as it is.
        headers["Content-Length"] = String(length)

        // A page is where its runtimes become knowable, and where the Web Crypto
        // shim has to be in place before anything else on it runs. Preload hints
        // and the shim travel out with the document; nothing is stored here.
        if offset == 0,
           length == total,
           total > 0,
           total <= RuntimePreloader.maximumDocumentBytes,
           mimeType.hasPrefix("text/html"),
           let raw = try? Data(contentsOf: url),
           let source = String(data: raw, encoding: .utf8) {
            var html = DisplayHints.injected(into: source)

            // Live reload goes in last, so a page reloads itself as soon as an
            // edit lands, whether the device is the one editing or not.
            html = LiveReload.injected(into: html)

            if let prepared = RuntimePreloader.shared.preparedDocument(
                html: html,
                documentPath: request.path,
                root: root,
                modified: modified
            ) {
                html = prepared
            }

            let document = Data(html.utf8)
            headers["Content-Length"] = String(document.count)
            return HTTPResponse(
                status: .ok,
                headers: headers,
                body: request.method == "HEAD" ? .empty : .data(document)
            )
        }

        guard request.method != "HEAD" else {
            return HTTPResponse(status: status, headers: headers, body: .empty)
        }

        guard length > 0 else {
            return HTTPResponse(status: status, headers: headers, body: .data(Data()))
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Self.message(
                .internalServerError,
                title: "Could not read the file",
                detail: "PocketHost found \(url.lastPathComponent) but could not open it."
            )
        }

        if offset > 0 {
            do {
                try handle.seek(toOffset: UInt64(offset))
            } catch {
                try? handle.close()
                return Self.message(
                    .internalServerError,
                    title: "Could not read the file",
                    detail: "Seeking inside \(url.lastPathComponent) failed."
                )
            }
        }

        return HTTPResponse(status: status, headers: headers, body: .file(handle, UInt64(length)))
    }

    // MARK: - Listing

    private func listingResponse(at directory: URL, path: String, method: String) -> HTTPResponse {
        let entries = listingEntries(in: directory)
        let html = ServerPages.listingHTML(path: path, entries: entries)

        var headers: [String: String] = [
            "Content-Type": "text/html; charset=utf-8",
            "Cache-Control": "no-store",
            "Content-Length": String(html.utf8.count)
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        return HTTPResponse(
            status: .ok,
            headers: headers,
            body: method == "HEAD" ? .empty : .data(Data(html.utf8))
        )
    }

    /// The same listing as `listingResponse`, as JSON, so an API client can
    /// discover what a folder holds without parsing HTML.
    private func jsonListingResponse(at directory: URL, path: String, method: String) -> HTTPResponse {
        let entries = listingEntries(in: directory)
        let base = path.hasSuffix("/") ? path : path + "/"

        let rows: [[String: Any]] = entries.map { entry in
            [
                "name": entry.name,
                "path": base + entry.name + (entry.isDirectory ? "/" : ""),
                "directory": entry.isDirectory,
                "size": entry.size,
                "modified": entry.modified.map { Self.iso8601.string(from: $0) } ?? ""
            ]
        }

        let payload: [String: Any] = [
            "path": path,
            "count": rows.count,
            "entries": rows
        ]

        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]))
            ?? Data("{}".utf8)

        var headers: [String: String] = [
            "Content-Type": "application/json; charset=utf-8",
            "Cache-Control": "no-store",
            "Content-Length": String(data.count)
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        return HTTPResponse(
            status: .ok,
            headers: headers,
            body: method == "HEAD" ? .empty : .data(data)
        )
    }

    private func listingEntries(in directory: URL) -> [ServerPages.ListingEntry] {
        var entries: [ServerPages.ListingEntry] = []
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]

        if let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) {
            for url in contents {
                let name = url.lastPathComponent
                if name.hasPrefix(".") { continue }
                let values = try? url.resourceValues(forKeys: keys)
                entries.append(
                    ServerPages.ListingEntry(
                        name: name,
                        isDirectory: values?.isDirectory ?? false,
                        size: Int64(values?.fileSize ?? 0),
                        modified: values?.contentModificationDate
                    )
                )
            }
        }

        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - Errors

    static func message(_ status: HTTPStatus, title: String, detail: String) -> HTTPResponse {
        let html = ServerPages.messageHTML(statusCode: status.code, title: title, detail: detail)
        return HTTPResponse(
            status: status,
            headers: [
                "Content-Type": "text/html; charset=utf-8",
                "Cache-Control": "no-store",
                "Content-Length": String(html.utf8.count)
            ],
            body: .data(Data(html.utf8))
        )
    }

    // MARK: - Ranges

    private static func parseRange(_ header: String, total: Int64) -> RangeResult? {
        guard header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(header.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(",") else { return nil }

        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let startText = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endText = String(parts[1]).trimmingCharacters(in: .whitespaces)

        if startText.isEmpty {
            guard let suffix = Int64(endText), suffix > 0, total > 0 else { return .unsatisfiable }
            return .satisfiable(max(0, total - suffix), total - 1)
        }

        guard let start = Int64(startText) else { return nil }
        guard start < total else { return .unsatisfiable }

        if endText.isEmpty { return .satisfiable(start, total - 1) }
        guard let end = Int64(endText) else { return nil }
        guard end >= start else { return .unsatisfiable }

        return .satisfiable(start, min(end, total - 1))
    }

    // MARK: - Helpers

    /// `?format=json`, or an `Accept` header asking for JSON, gets the machine
    /// readable listing instead of the HTML one.
    static func wantsJSON(_ request: HTTPRequest) -> Bool {
        if let query = request.query?.lowercased(), query.contains("format=json") {
            return true
        }
        return (request.headers["accept"] ?? "").lowercased().contains("application/json")
    }

    private static let iso8601 = ISO8601DateFormatter()

    /// Bumped whenever what this server sends for a document stops matching the
    /// file on disk, so every cached copy is fetched again after the change.
    static let representationRevision = "r3"

    /// Pages always revalidate, so an edit shows up on the next load. Every
    /// other file is kept by the device that fetched it: a repeat navigation
    /// within a minute asks for nothing at all, and after that the client shows
    /// its own copy straight away and revalidates in the background.
    static func cacheControl(mimeType: String, onDevice: Bool) -> String {
        guard onDevice else { return "no-store" }
        if mimeType.hasPrefix("text/html") { return "no-cache" }

        // Streaming manifests change constantly, and a stale one breaks playback,
        // so they are always revalidated.
        if mimeType.contains("mpegurl") || mimeType.contains("dash+xml") {
            return "no-cache"
        }

        return "public, max-age=60, stale-while-revalidate=86400"
    }

    private static func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func modificationDate(at url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate ?? .distantPast
    }

    private static func httpDate(_ date: Date) -> String {
        httpDateFormatter.string(from: date)
    }

    private static func isNotModified(request: HTTPRequest, etag: String, modified: Date) -> Bool {
        if let ifNoneMatch = request.headers["if-none-match"] {
            let tags = ifNoneMatch
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if tags.contains(etag) || tags.contains("*") { return true }
        }

        if let ifModifiedSince = request.headers["if-modified-since"],
           let date = httpDateFormatter.date(from: ifModifiedSince) {
            return modified.timeIntervalSince1970 <= date.timeIntervalSince1970
        }

        return false
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()
}
