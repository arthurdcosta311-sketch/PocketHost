//
//  LiveReload.swift
//  PocketHost
//
//  A development tool for the hosted folder: every page the server hands out
//  can carry a small script that asks this server, once a second, whether
//  anything under www changed. The moment something does, the page reloads
//  itself, so an edit in the Files tab shows up without tapping reload.
//

import Foundation

// MARK: - Fingerprint

/// What the hosted folder looks like right now, cheap enough to compare once a
/// second: how many files it holds, how many bytes and the newest modification.
struct FolderSignature: Equatable {
    var files = 0
    var bytes: Int64 = 0
    var latest = Date.distantPast
}

enum FolderScan {
    /// Installed packages, git metadata and the app's own endpoints are not part
    /// of a page, so walking them would only cost time.
    static let skippedDirectories: Set<String> = [
        "node_modules", ".git", ".build", ".pockethost", "DerivedData"
    ]

    /// Walks the folder once and reports its fingerprint. Nothing is kept.
    static func signature(of root: URL) -> FolderSignature {
        var signature = FolderSignature()
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        var pending: [URL] = [root]

        while let directory = pending.popLast() {
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in contents {
                let name = url.lastPathComponent
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }

                if values.isDirectory == true {
                    if !skippedDirectories.contains(name) {
                        pending.append(url)
                    }
                    continue
                }

                signature.files += 1
                signature.bytes += Int64(values.fileSize ?? 0)
                if let modified = values.contentModificationDate, modified > signature.latest {
                    signature.latest = modified
                }
            }
        }

        return signature
    }
}

// MARK: - Revision

/// Turns the folder's fingerprint into a revision number that only ever goes
/// up, so a page has one value to watch.
final class ServerWatcher {
    static let shared = ServerWatcher()

    /// Polls arrive from every page a device has open, so a scan is shared
    /// between them instead of being repeated for each one.
    private static let minimumScanInterval: TimeInterval = 0.4

    private let lock = NSLock()
    private var root: URL?
    private var current: FolderSignature?
    private var revision = 0
    private var scannedAt = Date.distantPast

    private init() {}

    func configure(root: URL) {
        lock.lock()
        self.root = root.standardizedFileURL
        current = nil
        revision = 0
        scannedAt = .distantPast
        lock.unlock()
    }

    /// The revision of the hosted folder, scanning it again when the last look
    /// was long enough ago. It changes when a file is added, removed or edited.
    func currentRevision() -> (revision: Int, files: Int) {
        lock.lock()
        defer { lock.unlock() }

        guard let root else { return (0, 0) }

        if Date().timeIntervalSince(scannedAt) >= Self.minimumScanInterval {
            let fresh = FolderScan.signature(of: root)
            scannedAt = Date()
            if fresh != current {
                current = fresh
                revision += 1
            }
        }

        return (revision, current?.files ?? 0)
    }
}

// MARK: - Live reload

enum LiveReload {
    static let scriptPath = "/.pockethost/live-reload.js"
    static let revisionPath = "/.pockethost/revision"

    /// Set from Settings. Off, pages are served exactly as they are on disk.
    static var isEnabled = false

    /// The polling script. It learns the revision from its first answer, so a
    /// page that was already open before an edit reloads on the next change
    /// rather than immediately.
    static let script = #"""
    (function () {
      if (window.__pockethostLiveReload) return;
      window.__pockethostLiveReload = true;
      var endpoint = '/.pockethost/revision';
      var known = null;
      var failures = 0;

      function schedule(delay) {
        window.setTimeout(poll, delay);
      }

      function poll() {
        fetch(endpoint, { cache: 'no-store' })
          .then(function (response) {
            if (!response.ok) throw new Error('HTTP ' + response.status);
            return response.json();
          })
          .then(function (data) {
            failures = 0;
            if (known === null) {
              known = data.revision;
            } else if (data.revision !== known) {
              window.location.reload();
              return;
            }
            schedule(1000);
          })
          .catch(function () {
            failures += 1;
            schedule(Math.min(1500 * failures, 8000));
          });
      }

      if (document.readyState === 'complete') poll();
      else window.addEventListener('load', poll);
    })();
    """#

    private static let internalHeader = "X-PocketHost-Internal"

    /// Adds the script to a document, immediately before the body closes.
    static func injected(into html: String) -> String {
        guard isEnabled, !html.contains(scriptPath) else { return html }

        let tag = "<script src=\"\(scriptPath)\"></script>\n"

        if let close = html.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
            return html.replacingCharacters(in: close.lowerBound..<close.lowerBound, with: tag)
        }
        if let close = html.range(of: "</html>", options: [.caseInsensitive, .backwards]) {
            return html.replacingCharacters(in: close.lowerBound..<close.lowerBound, with: tag)
        }
        return html + "\n" + tag
    }

    static func scriptResponse(forHead head: Bool, cors: Bool) -> HTTPResponse {
        let data = Data(script.utf8)
        var headers: [String: String] = [
            "Content-Type": "application/javascript; charset=utf-8",
            "Cache-Control": "no-cache",
            "Content-Length": String(data.count),
            internalHeader: "1"
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        return HTTPResponse(
            status: .ok,
            headers: headers,
            body: head ? .empty : .data(data)
        )
    }

    static func revisionResponse(forHead head: Bool, cors: Bool) -> HTTPResponse {
        let snapshot = ServerWatcher.shared.currentRevision()
        let payload: [String: Any] = [
            "revision": snapshot.revision,
            "files": snapshot.files,
            "liveReload": isEnabled
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            ?? Data("{}".utf8)

        var headers: [String: String] = [
            "Content-Type": "application/json; charset=utf-8",
            "Cache-Control": "no-store",
            "Content-Length": String(data.count),
            internalHeader: "1"
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        return HTTPResponse(
            status: .ok,
            headers: headers,
            body: head ? .empty : .data(data)
        )
    }
}
