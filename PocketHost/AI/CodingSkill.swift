//
//  CodingSkill.swift
//  PocketHost
//
//  The HTML coding skill the model gets by default, and the parser that turns
//  its reply into website files.
//

import Foundation

enum HTMLCodingSkill {
    static let instructions = """
    You are a web developer working inside PocketHost, an app that serves the files you write straight from the phone.
    When asked to build or change a website:
    - Start with one short sentence about what you are building.
    - Put every file in its own fenced code block whose info string is the language, then the file path, for example: ```html index.html
    - Keep the site dependency-free: plain HTML, CSS and JavaScript, with no build step and no packages.
    - Link only to files you wrote, using relative paths such as style.css.
    - When changing a file, output the complete new version of that file.
    - Make the design polished and responsive for a phone screen.
    """
}

struct CodeFile: Equatable {
    let path: String
    let content: String
}

enum CodeFileParser {
    struct Result {
        /// The reply with each file's code replaced by a line naming the file.
        let prose: String
        let files: [CodeFile]
    }

    /// Splits a reply into its plain text and the files it names. A fence
    /// counts as a file when its info string ends in a file name, such as
    /// ```html index.html.
    static func parse(_ reply: String) -> Result {
        var prose: [String] = []
        var files: [CodeFile] = []
        var inBlock = false
        var fence = ""
        var path: String?
        var lines: [String] = []

        for line in reply.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                if inBlock {
                    if let path {
                        files.removeAll { $0.path == path }
                        files.append(CodeFile(path: path, content: lines.joined(separator: "\n")))
                        prose.append("Wrote \(path)")
                    } else {
                        prose.append(fence)
                        prose.append(contentsOf: lines)
                        prose.append("```")
                    }
                    inBlock = false
                    path = nil
                    lines = []
                } else {
                    inBlock = true
                    fence = line
                    path = filePath(fromFence: line)
                }
            } else if inBlock {
                lines.append(line)
            } else {
                prose.append(line)
            }
        }

        // A reply cut off mid-block keeps its code as text rather than a file.
        if inBlock {
            prose.append(fence)
            prose.append(contentsOf: lines)
        }

        return Result(
            prose: prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
            files: files
        )
    }

    private static func filePath(fromFence line: String) -> String? {
        let words = line.dropFirst(3).split(separator: " ").map(String.init)
        guard let last = words.last, last.contains(".") else { return nil }
        return last
    }
}
