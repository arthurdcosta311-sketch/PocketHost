//
//  NodeRuntime.swift
//  PocketHost
//
//  Runs a hosted Node.js project through the embedded NodeMobile runtime.
//  NodeMobile supports one runtime per app process, so a small control server
//  stays alive while individual project entry points are started and stopped.
//

import Combine
import Darwin
import Foundation
import NodeMobile

struct NodeRuntimeLog: Identifiable, Equatable {
    let id = UUID()
    let text: String
}

/// Progress of the dependency installation that runs before a project starts.
struct NodeDependencyInstall: Equatable {
    enum Phase: Equatable {
        case idle
        case installing
        case finished
        case failed
    }

    var phase: Phase = .idle
    var message: String?
    var packages = 0
    var warnings = 0
    var fromLock = false

    var isRunning: Bool { phase == .installing }
}

/// A package the registry's search returned.
struct NodePackageResult: Identifiable, Equatable {
    let name: String
    let version: String
    let summary: String

    var id: String { name }
}

final class NodeRuntimeManager: ObservableObject {
    enum State: Equatable {
        case idle
        case starting
        case running
        case stopping
        case failed

        var title: String {
            switch self {
            case .idle: return "Stopped"
            case .starting: return "Starting"
            case .running: return "Running"
            case .stopping: return "Stopping"
            case .failed: return "Error"
            }
        }
    }

    @Published private(set) var state: State = .idle {
        didSet {
            if Self.isActive(state) != Self.isActive(oldValue) {
                onActivityChange?(Self.isActive(state))
            }
        }
    }
    @Published private(set) var message: String?
    @Published private(set) var projectPort: Int?
    @Published private(set) var logs: [NodeRuntimeLog] = []
    @Published var entrypoint = UserDefaults.standard.string(forKey: "pockethost.node.entrypoint") ?? "server.js" {
        didSet { UserDefaults.standard.set(entrypoint, forKey: "pockethost.node.entrypoint") }
    }

    /// A `package.json` script to start instead of the entry file, kept as a
    /// name so the project starts the way `npm run <name>` would.
    @Published var scriptName: String? {
        didSet {
            UserDefaults.standard.set(scriptName ?? "", forKey: "pockethost.node.script")
        }
    }

    /// Restart the project by itself when a file under www changes, which is
    /// what makes editing a server on the phone bearable.
    @Published var watchProject: Bool {
        didSet {
            UserDefaults.standard.set(watchProject, forKey: "pockethost.node.watch")
            if watchProject, state == .running {
                startWatching()
            } else {
                stopWatching()
            }
        }
    }

    /// The scripts the project's `package.json` offers, in the order the file
    /// lists them.
    @Published private(set) var scripts: [String] = []

    init() {
        let storedScript = UserDefaults.standard.string(forKey: "pockethost.node.script") ?? ""
        scriptName = storedScript.isEmpty ? nil : storedScript
        watchProject = UserDefaults.standard.bool(forKey: "pockethost.node.watch")
    }

    var onActivityChange: ((Bool) -> Void)?

    @Published private(set) var install = NodeDependencyInstall()
    @Published private(set) var searchResults: [NodePackageResult] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchError: String?

    private var pendingStartScript: String?
    private var searchAfterReady: String?
    private var projectRoot: URL?
    private var runtimeDirectory: URL?
    private var readyFile: URL?
    private var runtimePort: Int?
    private var runtimeToken: String?
    private var runtimeReady = false
    private var engineHasStarted = false
    private var readinessTimer: Timer?
    private var logTimer: Timer?
    private var readinessAttempts = 0
    private var logSequence = 0
    private var isFetchingLogs = false
    private var watchTimer: Timer?
    private var watchSignature: FolderSignature?
    private var watchPausedUntil = Date.distantPast

    var isActive: Bool { Self.isActive(state) }
    var isProjectRunning: Bool { state == .running }
    var isInstalling: Bool { install.isRunning }

    func start(projectRoot: URL, preferredPort: Int) {
        guard state != .starting, state != .running, state != .stopping, !install.isRunning else { return }

        let script = entrypoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenScript = (scriptName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chosenScript.isEmpty || !script.isEmpty else {
            fail("Enter a JavaScript entry file inside www, or pick one of the project's scripts.")
            return
        }

        self.projectRoot = projectRoot.standardizedFileURL
        refreshScripts(root: projectRoot.standardizedFileURL)
        let firstNodePort = NetworkInfo.firstAvailablePort(startingAt: 3000)
        self.projectPort = firstNodePort == preferredPort
            ? NetworkInfo.firstAvailablePort(startingAt: min(firstNodePort + 1, 65535))
            : firstNodePort
        message = nil
        logs.removeAll()
        logSequence = 0
        install = NodeDependencyInstall()
        pendingStartScript = script
        state = .starting

        if runtimeReady {
            beginProjectFlow()
        } else if engineHasStarted {
            fail("The embedded Node.js runtime stopped. Relaunch PocketHost before starting it again.")
        } else {
            launchEngine()
        }
    }

    /// Installs the project's dependencies without starting it.
    func installDependencies(projectRoot: URL) {
        guard state != .running, state != .starting, !install.isRunning else { return }

        let root = projectRoot.standardizedFileURL
        guard Self.hasPackageManifest(at: root) else {
            message = "Add a package.json to the hosted folder before installing dependencies."
            return
        }

        self.projectRoot = root
        pendingStartScript = nil
        message = nil
        logs.removeAll()
        logSequence = 0
        install = NodeDependencyInstall()
        state = .starting

        if runtimeReady {
            requestInstall(root: root, force: false)
        } else if engineHasStarted {
            fail("The embedded Node.js runtime stopped. Relaunch PocketHost before starting it again.")
        } else {
            launchEngine()
        }
    }

    /// Searches the npm registry, starting the engine when it is not up yet.
    func searchPackages(_ query: String, projectRoot: URL) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        self.projectRoot = projectRoot.standardizedFileURL
        isSearching = true
        searchError = nil
        searchResults = []

        if runtimeReady {
            performSearch(text)
        } else if engineHasStarted {
            isSearching = false
            searchError = "The Node.js runtime stopped. Relaunch PocketHost to search again."
        } else {
            searchAfterReady = text
            launchEngine()
        }
    }

    /// Adds a package to package.json and installs it, like `npm install`.
    func addPackage(_ name: String, projectRoot: URL, dev: Bool = false) {
        guard state != .running, !install.isRunning else { return }
        guard Self.hasPackageManifest(at: projectRoot) else {
            message = "Add a package.json to the hosted folder before adding a package."
            return
        }

        let root = projectRoot.standardizedFileURL
        self.projectRoot = root
        pendingStartScript = nil
        install = NodeDependencyInstall(phase: .installing, message: "Adding \(name)…")
        state = .starting
        startLogPolling()

        request(
            path: "/npm/add",
            method: "POST",
            payload: ["directory": root.path, "spec": name, "dev": dev]
        ) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result {
                self.install.phase = .failed
                self.install.message = error.localizedDescription
                self.finishInstall(success: false)
            }
        }
    }

    func clearSearch() {
        searchResults = []
        searchError = nil
        isSearching = false
    }

    func stop() {
        if install.isRunning {
            pendingStartScript = nil
            request(path: "/install/cancel", method: "POST", payload: [:]) { _ in }
            install.phase = .idle
            install.message = "Dependency installation cancelled."
            state = .idle
            stopLogPolling()
            return
        }

        guard state == .running else { return }
        state = .stopping
        stopWatching()
        request(path: "/stop", method: "POST", payload: [:]) { [weak self] result in
            guard let self else { return }
            self.stopLogPolling()

            switch result {
            case .success(let response):
                self.message = response["message"] as? String ?? "Project stopped. The embedded runtime remains ready."
                self.state = .idle
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    private func launchEngine() {
        do {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let directory = support.appendingPathComponent("PocketHost/NodeRuntime", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let bootstrap = directory.appendingPathComponent("bootstrap.js")
            let readyFile = directory.appendingPathComponent("ready.json")
            let installer = directory.appendingPathComponent("npm-install.js")
            try Self.bootstrap.write(to: bootstrap, atomically: true, encoding: .utf8)
            if let source = Self.installerSource() {
                try source.write(to: installer, atomically: true, encoding: .utf8)
            } else {
                try? FileManager.default.removeItem(at: installer)
            }
            try? FileManager.default.createDirectory(at: Self.cacheDirectory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: readyFile)

            let token = UUID().uuidString
            runtimeDirectory = directory
            self.readyFile = readyFile
            runtimeToken = token
            engineHasStarted = true

            let arguments = ["node", bootstrap.path, projectRoot?.path ?? "", readyFile.path, token, Self.cacheDirectory.path]
            let thread = Thread { [weak self] in
                let cArguments: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
                guard cArguments.allSatisfy({ $0 != nil }) else {
                    cArguments.forEach { if let pointer = $0 { free(pointer) } }
                    DispatchQueue.main.async { [weak self] in
                        self?.fail("The Node.js runtime could not prepare its launch arguments.")
                    }
                    return
                }

                let result = cArguments.withUnsafeBufferPointer { buffer -> Int32 in
                    guard let address = buffer.baseAddress else { return -1 }
                    return node_start(Int32(buffer.count), UnsafeMutablePointer(mutating: address))
                }
                cArguments.forEach { if let pointer = $0 { free(pointer) } }

                DispatchQueue.main.async { [weak self] in
                    self?.runtimeDidExit(result)
                }
            }
            thread.name = "com.pockethost.node-runtime"
            thread.stackSize = 2 * 1024 * 1024
            thread.start()
            waitForRuntimeReady()
        } catch {
            fail("Could not prepare the Node.js runtime: \(error.localizedDescription)")
        }
    }

    private func waitForRuntimeReady() {
        readinessAttempts = 0
        readinessTimer?.invalidate()
        readinessTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            self.readinessAttempts += 1
            if let readyFile = self.readyFile,
               let data = try? Data(contentsOf: readyFile),
               let ready = try? JSONDecoder().decode(ReadyFile.self, from: data),
               (1...65535).contains(ready.port) {
                timer.invalidate()
                self.readinessTimer = nil
                self.runtimePort = ready.port
                self.runtimeReady = true
                self.beginProjectFlow()
            } else if self.readinessAttempts >= 300 {
                timer.invalidate()
                self.readinessTimer = nil
                self.fail("Node.js did not start its local control service within 30 seconds.")
            }
        }
    }

    private func startProject(script: String) {
        guard runtimeReady, projectRoot != nil, let projectPort else {
            state = .idle
            stopLogPolling()
            return
        }

        request(
            path: "/start",
            method: "POST",
            payload: [
                "entrypoint": script,
                "script": (scriptName ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                "port": projectPort
            ]
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let response):
                self.message = response["message"] as? String ?? "Node project is running."
                if response["state"] as? String == "idle" {
                    self.state = .idle
                    self.fetchLogs()
                } else {
                    self.state = .running
                    self.startLogPolling()
                    self.startWatching()
                }
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    /// Reads the scripts a project's `package.json` offers, so the app can start
    /// the project the way `npm run <name>` would.
    func refreshScripts(root: URL) {
        let manifest = root.standardizedFileURL.appendingPathComponent("package.json")
        guard let data = try? Data(contentsOf: manifest),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let declared = object["scripts"] as? [String: String]
        else {
            scripts = []
            scriptName = nil
            return
        }

        let names = declared.keys.sorted()
        scripts = names
        if let scriptName, !names.contains(scriptName) {
            self.scriptName = nil
        }
    }

    /// Writes a small `package.json` and `server.js` into a hosted folder that
    /// has no Node project yet, so there is something running after one tap.
    func createStarterProject(at root: URL) {
        let directory = root.standardizedFileURL
        let manifest = directory.appendingPathComponent("package.json")
        let server = directory.appendingPathComponent("server.js")

        do {
            if !FileManager.default.fileExists(atPath: manifest.path) {
                try Self.starterManifest.write(to: manifest, atomically: true, encoding: .utf8)
            }
            if !FileManager.default.fileExists(atPath: server.path) {
                try Self.starterServer.write(to: server, atomically: true, encoding: .utf8)
            }
            entrypoint = "server.js"
            scriptName = nil
            refreshScripts(root: directory)
            message = "Added package.json and server.js to the hosted folder. Tap Run Node project to start it."
        } catch {
            message = "Could not write the starter project: \(error.localizedDescription)"
        }
    }

    // MARK: - Restart on change

    /// Watches the hosted folder while the project runs and restarts it when a
    /// file changes. A restart of its own is not a change to react to, so the
    /// watcher stands down for a few seconds afterwards.
    private func startWatching() {
        stopWatching()
        guard watchProject, state == .running, let root = projectRoot else { return }

        watchSignature = FolderScan.signature(of: root)
        watchPausedUntil = Date.distantPast
        watchTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.checkForChanges()
        }
    }

    private func stopWatching() {
        watchTimer?.invalidate()
        watchTimer = nil
        watchSignature = nil
    }

    private func checkForChanges() {
        guard watchProject, state == .running, let root = projectRoot else {
            stopWatching()
            return
        }
        guard Date() >= watchPausedUntil else { return }

        let signature = FolderScan.signature(of: root)
        defer { watchSignature = signature }
        guard let previous = watchSignature, previous != signature else { return }

        watchPausedUntil = Date().addingTimeInterval(3)
        message = "Files changed. Restarting the Node project…"
        request(path: "/restart", method: "POST", payload: [:]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let response):
                self.message = response["message"] as? String ?? "Node project is running."
                if response["state"] as? String == "running" {
                    self.state = .running
                    self.startLogPolling()
                } else {
                    self.state = .idle
                }
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    /// Installs dependencies when the project has a package.json, then runs it.
    private func beginProjectFlow() {
        if let query = searchAfterReady {
            searchAfterReady = nil
            performSearch(query)
            return
        }

        guard let root = projectRoot else {
            fail("The hosted folder is not available.")
            return
        }

        if Self.hasPackageManifest(at: root) {
            requestInstall(root: root, force: false)
        } else if let script = pendingStartScript {
            startProject(script: script)
        } else {
            state = .idle
            stopLogPolling()
        }
    }

    private func performSearch(_ query: String) {
        request(path: "/npm/search", method: "POST", payload: ["query": query]) { [weak self] result in
            guard let self else { return }
            self.isSearching = false

            switch result {
            case .success(let response):
                let rows = response["results"] as? [[String: Any]] ?? []
                self.searchResults = rows.compactMap { row in
                    guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                    return NodePackageResult(
                        name: name,
                        version: row["version"] as? String ?? "",
                        summary: row["description"] as? String ?? ""
                    )
                }
                if self.searchResults.isEmpty {
                    self.searchError = "No package matched “\(query)”."
                }

            case .failure(let error):
                self.searchError = error.localizedDescription
            }
        }
    }

    private func requestInstall(root: URL, force: Bool) {
        install = NodeDependencyInstall(phase: .installing, message: "Resolving dependencies…")
        startLogPolling()

        request(
            path: "/install",
            method: "POST",
            payload: ["directory": root.path, "force": force, "includeDev": true]
        ) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result {
                self.install.phase = .failed
                self.install.message = error.localizedDescription
                self.finishInstall(success: false)
            }
        }
    }

    private func finishInstall(success: Bool) {
        let script = pendingStartScript
        pendingStartScript = nil

        if success, let script {
            startProject(script: script)
            return
        }

        if success {
            if let root = projectRoot {
                refreshScripts(root: root)
            }
            state = .idle
            message = install.message
        } else {
            state = .failed
            message = install.message
        }
        stopLogPolling()
    }

    private func applyInstall(_ payload: [String: Any]?) {
        guard let payload, let raw = payload["state"] as? String else { return }

        switch raw {
        case "installing":
            guard install.phase != .installing else { return }
            install = NodeDependencyInstall(phase: .installing, message: payload["message"] as? String)
            state = .starting

        case "finished":
            guard install.phase == .installing else { return }
            install.phase = .finished
            install.message = payload["message"] as? String ?? "Dependencies installed."
            if let summary = payload["summary"] as? [String: Any] {
                install.packages = summary["packages"] as? Int ?? 0
                install.warnings = summary["warnings"] as? Int ?? 0
                install.fromLock = summary["fromLock"] as? Bool ?? false
            }
            finishInstall(success: true)

        case "failed":
            guard install.phase == .installing else { return }
            install.phase = .failed
            install.message = payload["message"] as? String ?? "Installing dependencies failed."
            finishInstall(success: false)

        default:
            break
        }
    }

    private func stopLogPolling() {
        logTimer?.invalidate()
        logTimer = nil
    }

    private static func hasPackageManifest(at root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("package.json").path)
    }

    private static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PocketHost/npm-cache", isDirectory: true)
    }

    private static func installerSource() -> String? {
        guard let url = Bundle.main.url(forResource: "npm-install", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return source
    }

    private func startLogPolling() {
        logTimer?.invalidate()
        logTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.fetchLogs()
        }
        fetchLogs()
    }

    private func fetchLogs() {
        guard !isFetchingLogs, runtimeReady, runtimePort != nil else { return }
        isFetchingLogs = true
        request(path: "/logs?after=\(logSequence)", method: "GET", payload: nil) { [weak self] result in
            guard let self else { return }
            self.isFetchingLogs = false
            guard case .success(let response) = result,
                  let rows = response["items"] as? [[String: Any]]
            else { return }

            for row in rows {
                if let sequence = row["sequence"] as? Int { self.logSequence = max(self.logSequence, sequence) }
                if let text = row["text"] as? String { self.logs.append(NodeRuntimeLog(text: text)) }
            }
            if self.logs.count > 100 {
                self.logs.removeFirst(self.logs.count - 100)
            }
            self.applyInstall(response["install"] as? [String: Any])
            if response["state"] as? String == "idle", self.state == .running {
                self.logTimer?.invalidate()
                self.logTimer = nil
                if let exitCode = response["exitCode"] as? Int {
                    self.message = "Node project exited with code \(exitCode). PocketHost remains running."
                }
                self.state = .idle
            }
        }
    }

    private func request(
        path: String,
        method: String,
        payload: [String: Any]?,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    ) {
        guard let runtimePort,
              let url = URL(string: "http://127.0.0.1:\(runtimePort)\(path)")
        else {
            DispatchQueue.main.async {
                completion(.failure(Self.error("The Node.js control service is unavailable.")))
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue(runtimeToken, forHTTPHeaderField: "X-PocketHost-Token")
        if let payload {
            do {
                request.httpBody = try JSONSerialization.data(withJSONObject: payload)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
        }

        URLSession.shared.dataTask(with: request) { data, response, error in
            let result: Result<[String: Any], Error>
            if let error {
                result = .failure(error)
            } else if let response = response as? HTTPURLResponse,
                      let data,
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if (200..<300).contains(response.statusCode) {
                    result = .success(object)
                } else {
                    result = .failure(Self.error(object["error"] as? String ?? "Node.js returned HTTP \(response.statusCode)."))
                }
            } else {
                result = .failure(Self.error("The Node.js control service returned an invalid response."))
            }

            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private func runtimeDidExit(_ code: Int32) {
        runtimeReady = false
        runtimePort = nil
        readinessTimer?.invalidate()
        readinessTimer = nil
        logTimer?.invalidate()
        logTimer = nil
        stopWatching()
        if install.isRunning {
            install.phase = .failed
            install.message = "The Node.js runtime exited before the dependencies were installed."
        }
        pendingStartScript = nil
        fail("The embedded Node.js runtime exited with status \(code). Relaunch PocketHost to start a new runtime.")
    }

    private func fail(_ text: String) {
        message = text
        state = .failed
    }

    private static func isActive(_ state: State) -> Bool {
        state == .starting || state == .running || state == .stopping
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "NodeRuntime", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private struct ReadyFile: Decodable {
        let port: Int
    }

    // MARK: - Starter project

    /// The `package.json` a fresh Node project starts from: a name, a main file
    /// and one script, so `npm run start` is a real thing to pick.
    private static let starterManifest = #"""
    {
      "name": "pockethost-app",
      "version": "1.0.0",
      "private": true,
      "description": "A Node.js server running in PocketHost",
      "main": "server.js",
      "scripts": {
        "start": "node server.js"
      }
    }
    """#

    /// A small server with no dependencies: it answers JSON under /api, serves
    /// the files next to it, and reads its port from PORT, which is what the
    /// app sets before it starts the project.
    private static let starterServer = #"""
    'use strict';

    const fs = require('fs');
    const http = require('http');
    const path = require('path');

    const port = Number(process.env.PORT || 3000);
    const host = process.env.HOST || '0.0.0.0';
    const root = __dirname;

    const types = {
      '.html': 'text/html; charset=utf-8',
      '.css': 'text/css; charset=utf-8',
      '.js': 'application/javascript; charset=utf-8',
      '.json': 'application/json; charset=utf-8',
      '.svg': 'image/svg+xml',
      '.png': 'image/png',
      '.jpg': 'image/jpeg',
      '.txt': 'text/plain; charset=utf-8'
    };

    function sendJSON(response, status, body) {
      const data = Buffer.from(JSON.stringify(body));
      response.writeHead(status, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': data.length,
        'Cache-Control': 'no-store'
      });
      response.end(data);
    }

    function sendFile(response, file) {
      fs.readFile(file, (error, data) => {
        if (error) {
          response.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
          response.end('Not found');
          return;
        }
        response.writeHead(200, {
          'Content-Type': types[path.extname(file).toLowerCase()] || 'application/octet-stream',
          'Content-Length': data.length
        });
        response.end(data);
      });
    }

    const server = http.createServer((request, response) => {
      const url = new URL(request.url, 'http://localhost');
      console.log(request.method + ' ' + url.pathname);

      if (url.pathname === '/api/time') {
        sendJSON(response, 200, { now: new Date().toISOString(), node: process.version });
        return;
      }

      if (url.pathname === '/api/echo') {
        let body = '';
        request.on('data', chunk => { body += chunk; });
        request.on('end', () => {
          sendJSON(response, 200, { method: request.method, query: Object.fromEntries(url.searchParams), body: body });
        });
        return;
      }

      const relative = url.pathname === '/' ? 'index.html' : decodeURIComponent(url.pathname.slice(1));
      const file = path.resolve(root, relative);
      if (file !== root && !file.startsWith(root + path.sep)) {
        response.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8' });
        response.end('Outside the folder');
        return;
      }
      sendFile(response, file);
    });

    server.listen(port, host, () => {
      console.log('Listening on http://' + host + ':' + port);
    });
    """#

    private static let bootstrap = #"""
    'use strict';

    const fs = require('fs');
    const http = require('http');
    const net = require('net');
    const path = require('path');
    const Module = require('module');
    const { pathToFileURL } = require('url');

    const projectRoot = path.resolve(process.argv[2]);
    const readyFile = process.argv[3];
    const token = process.argv[4];
    const cacheDirectory = process.argv[5] || '';
    const installerPath = path.join(__dirname, 'npm-install.js');
    const logBuffer = [];
    const projectServers = new Set();
    const projectTimers = new Map();
    let sequence = 0;
    let projectState = 'idle';
    let installState = 'idle';
    let installMessage = null;
    let installSummary = null;
    let installCancelled = false;
    let active = false;
    let activeModule = null;
    let previousPort;
    let previousHost;
    let previousExitCode;
    let projectExitRequested = false;
    let projectExitCode = 0;
    let projectExitCleanupPromise = null;
    let projectExitSignal = null;
    let resolveProjectExitSignal = null;
    let lastStartOptions = null;

    function writeLog(text) {
      const line = { sequence: ++sequence, text: String(text) };
      logBuffer.push(line);
      if (logBuffer.length > 200) logBuffer.shift();
    }

    function format(value) {
      if (typeof value === 'string') return value;
      try { return JSON.stringify(value); } catch (_) { return String(value); }
    }

    // A project's .env is read before it starts, so PORT, keys and every other
    // setting it declares are in process.env without any dependency on a
    // computer. A value with quotes keeps its spaces; # starts a comment.
    function loadEnvironment() {
      for (const name of ['.env', '.env.local']) {
        const file = path.join(projectRoot, name);
        let text;
        try { text = fs.readFileSync(file, 'utf8'); } catch (_) { continue; }

        let count = 0;
        for (const line of text.split(/\r?\n/)) {
          const trimmed = line.trim();
          if (!trimmed || trimmed.startsWith('#') || trimmed.startsWith(';')) continue;

          const match = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(.*)$/.exec(trimmed);
          if (!match) continue;

          let value = match[2].trim();
          const quote = value[0];
          if ((quote === '"' || quote === "'") && value.length > 1 && value.endsWith(quote)) {
            value = value.slice(1, -1);
            if (quote === '"') value = value.replace(/\\n/g, '\n').replace(/\\t/g, '\t');
          } else {
            value = value.replace(/\s+#.*$/, '').trim();
          }

          process.env[match[1]] = value;
          count += 1;
        }
        writeLog(`[env] ${path.relative(projectRoot, file) || name} set ${count} variable${count === 1 ? '' : 's'}.`);
      }
    }

    // A long-lived engine serves many projects; a project that throws must not
    // take the engine, and every other project, down with it.
    process.on('uncaughtException', error => {
      writeLog(`[error] Uncaught ${error && error.stack ? error.stack : error}`);
    });
    process.on('unhandledRejection', reason => {
      writeLog(`[error] Unhandled rejection: ${reason && reason.stack ? reason.stack : reason}`);
    });

    for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
      const original = console[level].bind(console);
      console[level] = (...values) => {
        writeLog(`[${level}] ${values.map(format).join(' ')}`);
        original(...values);
      };
    }

    const originalListen = net.Server.prototype.listen;
    net.Server.prototype.listen = function (...args) {
      if (active) projectServers.add(this);
      return originalListen.apply(this, args);
    };

    const originalSetTimeout = global.setTimeout.bind(global);
    const originalClearTimeout = global.clearTimeout.bind(global);
    const originalSetInterval = global.setInterval.bind(global);
    const originalClearInterval = global.clearInterval.bind(global);
    const originalSetImmediate = global.setImmediate.bind(global);
    const originalClearImmediate = global.clearImmediate.bind(global);

    global.setTimeout = function (callback, delay, ...args) {
      if (!active) return originalSetTimeout(callback, delay, ...args);
      let handle;
      handle = originalSetTimeout(function (...callbackArgs) {
        projectTimers.delete(handle);
        return callback.apply(this, callbackArgs);
      }, delay, ...args);
      projectTimers.set(handle, originalClearTimeout);
      return handle;
    };
    global.clearTimeout = function (handle) {
      projectTimers.delete(handle);
      return originalClearTimeout(handle);
    };
    global.setInterval = function (callback, delay, ...args) {
      const handle = originalSetInterval(callback, delay, ...args);
      if (active) projectTimers.set(handle, originalClearInterval);
      return handle;
    };
    global.clearInterval = function (handle) {
      projectTimers.delete(handle);
      return originalClearInterval(handle);
    };
    global.setImmediate = function (callback, ...args) {
      if (!active) return originalSetImmediate(callback, ...args);
      let handle;
      handle = originalSetImmediate(function (...callbackArgs) {
        projectTimers.delete(handle);
        return callback.apply(this, callbackArgs);
      }, ...args);
      projectTimers.set(handle, originalClearImmediate);
      return handle;
    };
    global.clearImmediate = function (handle) {
      projectTimers.delete(handle);
      return originalClearImmediate(handle);
    };

    function requestProjectExit(code) {
      if (!active || projectExitRequested || projectState === 'stopping') return;
      projectExitRequested = true;
      const numericCode = code === undefined ? 0 : Number(code);
      projectExitCode = Number.isFinite(numericCode) ? Math.trunc(numericCode) : 1;
      process.exitCode = projectExitCode;
      writeLog(`[runtime] process.exit(${projectExitCode}) requested; stopping only the hosted project.`);
      projectExitCleanupPromise = new Promise(resolve => {
        originalSetImmediate(() => {
          stopProject().then(() => {
            if (resolveProjectExitSignal) resolveProjectExitSignal();
            resolve();
          }, error => {
            writeLog(`[error] Could not stop the Node project: ${error.stack || error}`);
            if (resolveProjectExitSignal) resolveProjectExitSignal();
            resolve();
          });
        });
      });
    }
    process.exit = requestProjectExit;

    function send(response, status, body) {
      const data = Buffer.from(JSON.stringify(body));
      response.writeHead(status, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': data.length,
        'Cache-Control': 'no-store'
      });
      response.end(data);
    }

    function readBody(request) {
      return new Promise((resolve, reject) => {
        let body = '';
        request.on('data', chunk => {
          body += chunk;
          if (body.length > 65536) reject(new Error('Request body is too large.'));
        });
        request.on('end', () => {
          try { resolve(body ? JSON.parse(body) : {}); }
          catch (_) { reject(new Error('Request body must be JSON.')); }
        });
        request.on('error', reject);
      });
    }

    function resolveEntry(input, scriptName) {
      const source = scriptName ? resolveScriptFile(scriptName) : input;
      let entry = path.resolve(projectRoot, String(source || 'server.js'));
      if (entry !== projectRoot && !entry.startsWith(projectRoot + path.sep)) {
        throw new Error('The entry file must stay inside the hosted www folder.');
      }

      let stat;
      try { stat = fs.statSync(entry); }
      catch (_) { throw new Error(`Entry file not found: ${path.relative(projectRoot, entry)}`); }

      if (stat.isDirectory()) {
        const packageFile = path.join(entry, 'package.json');
        let main = 'server.js';
        if (fs.existsSync(packageFile)) {
          try { main = JSON.parse(fs.readFileSync(packageFile, 'utf8')).main || 'index.js'; }
          catch (_) { throw new Error('The project package.json is not valid JSON.'); }
        }
        entry = path.resolve(entry, main);
      } else if (path.basename(entry).toLowerCase() === 'package.json') {
        let main;
        try { main = JSON.parse(fs.readFileSync(entry, 'utf8')).main || 'index.js'; }
        catch (_) { throw new Error('The project package.json is not valid JSON.'); }
        entry = path.resolve(path.dirname(entry), main);
      }

      if (entry !== projectRoot && !entry.startsWith(projectRoot + path.sep)) {
        throw new Error('The package main file must stay inside the hosted www folder.');
      }
      if (!fs.existsSync(entry) || !fs.statSync(entry).isFile()) {
        throw new Error(`Entry file not found: ${path.relative(projectRoot, entry)}`);
      }
      if (!['.js', '.cjs', '.mjs'].includes(path.extname(entry).toLowerCase())) {
        throw new Error('Node projects need a .js, .cjs or .mjs entry file.');
      }
      return entry;
    }

    // A package.json script is what people reach for first, so a project can be
    // started with `npm run start` and the like. iOS cannot spawn a shell, so a
    // script is honoured when its command is `node <file>`, which covers the
    // shape almost every server script uses.
    function resolveScriptFile(name) {
      const manifestPath = path.join(projectRoot, 'package.json');
      if (!fs.existsSync(manifestPath)) {
        throw new Error('There is no package.json in the hosted www folder.');
      }

      let manifest;
      try { manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8')); }
      catch (_) { throw new Error('The project package.json is not valid JSON.'); }

      const declared = manifest && manifest.scripts ? manifest.scripts[name] : undefined;
      if (!declared) {
        const names = Object.keys((manifest && manifest.scripts) || {});
        throw new Error(`package.json has no "${name}" script${names.length ? ` (it has ${names.join(', ')})` : ''}.`);
      }

      const tokens = String(declared).trim().split(/\s+/);
      const runner = path.basename(tokens[0]).replace(/\.(cmd|exe)$/i, '');
      if (!['node', 'nodejs'].includes(runner)) {
        throw new Error(`The "${name}" script runs "${declared}". PocketHost can start a script whose command is "node <file>".`);
      }

      const target = tokens.slice(1).find(token => !token.startsWith('-'));
      if (!target) {
        throw new Error(`The "${name}" script does not name a file to run.`);
      }
      return target;
    }

    function clearProjectModuleCache() {
      for (const filename of Object.keys(require.cache)) {
        if (filename === projectRoot || filename.startsWith(projectRoot + path.sep)) {
          delete require.cache[filename];
        }
      }
    }

    async function stopProject() {
      if (!active) return;
      projectState = 'stopping';
      const exported = activeModule && activeModule.exports;
      if (exported && typeof exported.stop === 'function') {
        try { await exported.stop(); }
        catch (error) { writeLog(`[error] ${error.stack || error}`); }
      }

      active = false;
      for (const [handle, clear] of projectTimers) {
        try { clear(handle); } catch (_) {}
      }
      projectTimers.clear();

      const servers = Array.from(projectServers);
      projectServers.clear();
      await Promise.all(servers.map(server => new Promise(resolve => {
        let finished = false;
        const done = () => {
          if (finished) return;
          finished = true;
          resolve();
        };
        try {
          server.close(done);
          if (typeof server.closeAllConnections === 'function') server.closeAllConnections();
          originalSetTimeout(done, 1500);
        } catch (_) { done(); }
      })));

      clearProjectModuleCache();
      if (previousPort === undefined) delete process.env.PORT;
      else process.env.PORT = previousPort;
      if (previousHost === undefined) delete process.env.HOST;
      else process.env.HOST = previousHost;
      process.exitCode = previousExitCode;
      process.chdir(projectRoot);
      activeModule = null;
      projectState = 'idle';
      writeLog('[runtime] Project stopped. The embedded Node.js engine remains ready.');
    }

    async function startProject(options) {
      if (active) throw new Error('Stop the current Node project before starting another.');
      if (installState === 'installing') throw new Error('Wait for the dependency installation to finish.');
      const scriptName = typeof options.script === 'string' ? options.script.trim() : '';
      const entry = resolveEntry(options.entrypoint, scriptName);
      const port = Number(options.port);
      if (!Number.isInteger(port) || port < 1024 || port > 65535) {
        throw new Error('PocketHost could not reserve a valid project port.');
      }

      lastStartOptions = { entrypoint: options.entrypoint, script: scriptName, port: port };
      projectState = 'starting';
      previousPort = process.env.PORT;
      previousHost = process.env.HOST;
      previousExitCode = process.exitCode;
      projectExitRequested = false;
      projectExitCode = 0;
      projectExitCleanupPromise = null;
      projectExitSignal = new Promise(resolve => { resolveProjectExitSignal = resolve; });
      process.env.PORT = String(port);
      process.env.HOST = '0.0.0.0';
      process.chdir(path.dirname(entry));
      active = true;

      try {
        if (path.extname(entry).toLowerCase() === '.mjs') {
          await import(`${pathToFileURL(entry).href}?pockethost=${Date.now()}`);
        } else {
          const entryModule = new Module(entry);
          entryModule.filename = entry;
          entryModule.paths = Module._nodeModulePaths(path.dirname(entry));
          const previousMain = require.main;
          const previousProcessMain = process.mainModule;
          require.main = entryModule;
          process.mainModule = entryModule;
          try { entryModule.load(entry); }
          finally {
            require.main = previousMain;
            process.mainModule = previousProcessMain;
          }
          activeModule = entryModule;
          const exported = entryModule.exports;
          let startupResult;
          if (typeof exported === 'function') startupResult = exported();
          else if (exported && typeof exported.start === 'function') startupResult = exported.start();
          if (startupResult && typeof startupResult.then === 'function') {
            await Promise.race([startupResult, projectExitSignal]);
          }
        }
        if (projectExitRequested) {
          await projectExitCleanupPromise;
          return {
            message: `Node project exited with code ${projectExitCode}. PocketHost remains running.`,
            state: 'idle',
            exitCode: projectExitCode
          };
        }
        projectState = 'running';
        const label = scriptName
          ? `npm run ${scriptName} (${path.relative(projectRoot, entry)})`
          : path.relative(projectRoot, entry);
        writeLog(`[runtime] Running ${label} with PORT=${port}.`);
        return { message: `Running ${label} on port ${port}.`, state: 'running' };
      } catch (error) {
        writeLog(`[error] ${error.stack || error}`);
        await stopProject();
        projectState = 'error';
        throw new Error(error.message || String(error));
      }
    }

    function loadInstaller() {
      try {
        return require(installerPath);
      } catch (error) {
        throw new Error('The bundled npm installer could not be loaded: ' + (error && error.message ? error.message : error));
      }
    }

    async function runInstall(options) {
      const directory = path.resolve(projectRoot, String(options.directory || ''));
      if (directory !== projectRoot && !directory.startsWith(projectRoot + path.sep)) {
        throw new Error('Dependencies can only be installed inside the hosted www folder.');
      }

      installCancelled = false;
      installState = 'installing';
      installMessage = 'Resolving dependencies…';
      installSummary = null;
      writeLog('[npm] Install requested for ' + path.relative(projectRoot, directory || '.'));

      try {
        const installer = loadInstaller();
        const summary = await installer.install({
          projectRoot: directory,
          cacheDirectory: cacheDirectory || undefined,
          force: options.force === true,
          includeDev: options.includeDev !== false,
          isCancelled: () => installCancelled,
          log: text => writeLog(text)
        });

        installSummary = {
          status: summary.status,
          packages: summary.packages,
          bytes: summary.bytes,
          warnings: summary.warnings.length,
          fromLock: summary.fromLock === true
        };
        installState = 'finished';
        installMessage = summary.status === 'up-to-date'
          ? 'Dependencies are already installed (' + summary.packages + ' packages).'
          : 'Installed ' + summary.packages + ' packages' + (summary.warnings.length
            ? ' with ' + summary.warnings.length + ' note' + (summary.warnings.length === 1 ? '' : 's')
            : '') + '.';
        writeLog('[runtime] ' + installMessage);
      } catch (error) {
        installState = 'failed';
        installMessage = error && error.message ? error.message : String(error);
        installSummary = null;
        writeLog('[error] ' + installMessage);
      }
    }

    async function runAdd(options) {
      const directory = path.resolve(projectRoot, String(options.directory || ''));
      if (directory !== projectRoot && !directory.startsWith(projectRoot + path.sep)) {
        throw new Error('Packages can only be added to a project inside the hosted www folder.');
      }

      installCancelled = false;
      installState = 'installing';
      installMessage = 'Adding ' + String(options.spec || 'a package') + '…';
      installSummary = null;

      try {
        const installer = loadInstaller();
        const summary = await installer.add(directory, String(options.spec || ''), {
          cacheDirectory: cacheDirectory || undefined,
          dev: options.dev === true,
          isCancelled: () => installCancelled,
          log: text => writeLog(text)
        });

        installSummary = {
          status: summary.status,
          packages: summary.packages,
          bytes: summary.bytes,
          warnings: summary.warnings.length,
          fromLock: summary.fromLock === true
        };
        installState = 'finished';
        installMessage = 'Added ' + summary.added.name + ' ' + summary.added.range + ' (' + summary.packages + ' packages installed).';
        writeLog('[runtime] ' + installMessage);
      } catch (error) {
        installState = 'failed';
        installMessage = error && error.message ? error.message : String(error);
        installSummary = null;
        writeLog('[error] ' + installMessage);
      }
    }

    const controlServer = http.createServer(async (request, response) => {
      if (request.socket.remoteAddress !== '127.0.0.1' && request.socket.remoteAddress !== '::ffff:127.0.0.1') {
        send(response, 403, { error: 'Local control requests only.' });
        return;
      }
      if (request.headers['x-pockethost-token'] !== token) {
        send(response, 401, { error: 'Unauthorized.' });
        return;
      }

      const url = new URL(request.url, 'http://127.0.0.1');
      if (request.method === 'GET' && url.pathname === '/health') {
        send(response, 200, { state: projectState });
        return;
      }
      if (request.method === 'GET' && url.pathname === '/logs') {
        const after = Number(url.searchParams.get('after') || 0);
        send(response, 200, {
          items: logBuffer.filter(line => line.sequence > after),
          state: projectState,
          exitCode: projectExitRequested ? projectExitCode : null,
          install: {
            state: installState,
            message: installMessage,
            summary: installSummary
          }
        });
        return;
      }
      if (request.method === 'POST' && url.pathname === '/install') {
        if (active) {
          send(response, 409, { error: 'Stop the Node project before installing dependencies.' });
          return;
        }
        if (installState === 'installing') {
          send(response, 409, { error: 'An installation is already running.' });
          return;
        }

        let options;
        try {
          options = await readBody(request);
        } catch (error) {
          send(response, 400, { error: error.message || String(error) });
          return;
        }

        runInstall(options).catch(error => {
          installState = 'failed';
          installMessage = error && error.message ? error.message : String(error);
          writeLog('[error] ' + installMessage);
        });
        send(response, 202, { state: 'installing' });
        return;
      }
      if (request.method === 'POST' && url.pathname === '/install/cancel') {
        installCancelled = installState === 'installing';
        send(response, 200, { state: installCancelled ? 'cancelling' : installState });
        return;
      }
      if (request.method === 'POST' && url.pathname === '/npm/search') {
        let options;
        try {
          options = await readBody(request);
        } catch (error) {
          send(response, 400, { error: error.message || String(error) });
          return;
        }

        try {
          const installer = loadInstaller();
          const results = await installer.search(options.query, { registry: options.registry });
          send(response, 200, { results: results });
        } catch (error) {
          send(response, 400, { error: error.message || String(error) });
        }
        return;
      }
      if (request.method === 'POST' && url.pathname === '/npm/add') {
        if (active) {
          send(response, 409, { error: 'Stop the Node project before adding a package.' });
          return;
        }
        if (installState === 'installing') {
          send(response, 409, { error: 'An installation is already running.' });
          return;
        }

        let options;
        try {
          options = await readBody(request);
        } catch (error) {
          send(response, 400, { error: error.message || String(error) });
          return;
        }

        runAdd(options).catch(error => {
          installState = 'failed';
          installMessage = error && error.message ? error.message : String(error);
          writeLog('[error] ' + installMessage);
        });
        send(response, 202, { state: 'installing' });
        return;
      }
      if (request.method === 'POST' && url.pathname === '/start') {
        try {
          const options = await readBody(request);
          const result = await startProject(options);
          send(response, 200, result);
        } catch (error) {
          send(response, 400, { error: error.message || String(error) });
        }
        return;
      }
      if (request.method === 'POST' && url.pathname === '/restart') {
        if (!lastStartOptions) {
          send(response, 409, { error: 'No Node project has been started yet.' });
          return;
        }

        try {
          writeLog('[runtime] Restarting the project because files changed.');
          await stopProject();
          const result = await startProject(lastStartOptions);
          send(response, 200, result);
        } catch (error) {
          send(response, 400, { error: error.message || String(error) });
        }
        return;
      }
      if (request.method === 'POST' && url.pathname === '/stop') {
        await stopProject();
        send(response, 200, { message: 'Project stopped. The embedded runtime remains ready.' });
        return;
      }
      send(response, 404, { error: 'No such runtime control route.' });
    });

    loadEnvironment();
    process.chdir(projectRoot);
    controlServer.listen(0, '127.0.0.1', () => {
      fs.writeFileSync(readyFile, JSON.stringify({ port: controlServer.address().port }), { mode: 0o600 });
      writeLog('[runtime] Embedded Node.js control service is ready.');
    });
    """#
}
