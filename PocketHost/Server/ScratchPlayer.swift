//
//  ScratchPlayer.swift
//  PocketHost
//
//  Runs a Scratch 3 project in the browser. The page and the player itself
//  are part of the app and served by the phone, so a project needs neither a
//  network nor a computer: the player reads the folder the project was
//  unpacked into and runs it there.
//

import Foundation

enum ScratchPlayer {
    static let pagePath = "/.pockethost/scratch/"

    static let scriptPath = "/.pockethost/scratch/player.js"

    /// Bumped whenever the page or the player below changes, so a browser that
    /// cached an older copy asks for the new one instead of running it.
    static let version = 1

    static var scriptURL: String { "\(scriptPath)?v=\(version)" }

    /// The page or the player for a path, or nil when the path is another one.
    static func response(
        path: String,
        forHead: Bool,
        pageCache: String,
        scriptCache: String,
        cors: Bool
    ) -> HTTPResponse? {
        if path == scriptPath {
            return scriptResponse(forHead: forHead, cacheControl: scriptCache, cors: cors)
        }

        let pagePaths = [pagePath, "/.pockethost/scratch", pagePath + "index.html"]
        guard pagePaths.contains(path) else { return nil }

        let data = Data(pageHTML.utf8)
        var headers: [String: String] = [
            "Content-Type": "text/html; charset=utf-8",
            "Cache-Control": pageCache,
            "Content-Length": String(data.count)
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        return HTTPResponse(status: .ok, headers: headers, body: forHead ? .empty : .data(data))
    }

    private static func scriptResponse(
        forHead: Bool,
        cacheControl: String,
        cors: Bool
    ) -> HTTPResponse {
        guard let source = script else {
            return HTTPResponder.message(
                .internalServerError,
                title: "The Scratch player is missing",
                detail: "The player script is not part of this build of PocketHost."
            )
        }

        let data = Data(source.utf8)
        var headers: [String: String] = [
            "Content-Type": "application/javascript; charset=utf-8",
            "Cache-Control": cacheControl,
            "Content-Length": String(data.count)
        ]
        if cors { headers["Access-Control-Allow-Origin"] = "*" }

        return HTTPResponse(status: .ok, headers: headers, body: forHead ? .empty : .data(data))
    }

    /// The player script, kept in the app's own resources beside the page.
    private static var script: String? {
        guard let url = Bundle.main.url(forResource: "scratch-player", withExtension: "js") else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - Page

    private static var pageHTML: String {
        #"""
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
        <meta name="color-scheme" content="dark" />
        <title>Scratch project</title>
        <style>
          :root { color-scheme: dark; }
          * { box-sizing: border-box; }
          body {
            margin: 0; min-height: 100vh; background: #060b13; color: #e8eef7;
            font: 400 15px/1.5 -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
          }
          main { padding: 12px; display: flex; flex-direction: column; gap: 10px; }
          #frame { position: relative; width: 100%; max-width: 720px; margin: 0 auto; }
          #stage {
            display: block; width: 100%; height: auto; aspect-ratio: 4 / 3;
            background: #000; border-radius: 14px; touch-action: none;
            -webkit-tap-highlight-color: transparent;
          }
          #bubbles {
            position: absolute; inset: 0; overflow: hidden; pointer-events: none;
            border-radius: 14px;
          }
          .bubble {
            position: absolute; max-width: 46%; padding: 6px 10px; border-radius: 12px;
            background: #f6f8fc; color: #05080f; font-size: 13px; line-height: 1.3;
            border: 2px solid #0b1220; transform: translate(-50%, -100%);
            white-space: pre-wrap; overflow-wrap: anywhere;
          }
          .bubble.think { border-style: dashed; border-radius: 16px; }
          #ask {
            width: 100%; max-width: 720px; margin: 0 auto; padding: 12px;
            border-radius: 14px; background: #0f1724;
            display: flex; flex-direction: column; gap: 8px;
          }
          #ask[hidden] { display: none; }
          #question { margin: 0; font-weight: 600; }
          .row { display: flex; gap: 8px; }
          #answer {
            flex: 1; min-width: 0; padding: 10px 12px; border-radius: 10px;
            border: 1px solid #24344d; background: #060b13; color: #e8eef7; font: inherit;
          }
          button {
            padding: 10px 16px; border: 0; border-radius: 10px; font: inherit;
            font-weight: 600; background: #4da3ff; color: #04101f;
          }
          #status { margin: 0 auto; max-width: 720px; color: #8fa2b8; }
          #status[hidden] { display: none; }
        </style>
        </head>
        <body>
        <main>
          <div id="frame">
            <canvas id="stage" width="480" height="360"></canvas>
            <div id="bubbles"></div>
          </div>
          <form id="ask" hidden>
            <p id="question"></p>
            <div class="row">
              <input id="answer" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false" />
              <button type="submit">Answer</button>
            </div>
          </form>
          <p id="status">Loading the project…</p>
        </main>
        <script src="\#(scriptURL)"></script>
        </body>
        </html>
        """#
    }
}
