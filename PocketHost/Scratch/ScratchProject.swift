//
//  ScratchProject.swift
//  PocketHost
//
//  A Scratch 3 project (.sb3) is a zip holding a project.json and the assets
//  it names. It is unpacked into a folder under www/scratch, and the player
//  built into the app runs that folder in the browser.
//

import Foundation

enum ScratchProjectError: LocalizedError {
    case notAProject

    var errorDescription: String? {
        switch self {
        case .notAProject:
            return "That .sb3 file has no project.json in it, so it is not a Scratch 3 project."
        }
    }
}

enum ScratchProject {
    /// The folder under the hosted root the unpacked projects live in.
    static let folderName = "scratch"

    /// The address the player opens for an unpacked project.
    static func address(for folder: URL, in store: FileStore, port: Int) -> URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "localhost"
        components.port = port
        components.path = ScratchPlayer.pagePath
        components.queryItems = [URLQueryItem(name: "project", value: store.webPath(for: folder))]
        return components.url
    }
}
