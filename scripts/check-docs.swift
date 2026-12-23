// Checks that the documents point at things a fresh clone has:
// - every relative link in a Markdown file names a file or folder git holds, and a heading when it has a #fragment;
// - every `docs/….md` path in any text file, such as an error message in a script, names a file git holds;
// - every `SPEC` or `SPEC.md` reference followed by section numbers names numbered headings of SPEC.md.
// A link to a gitignored file, such as one in plans/, fails even where that file exists.
//
// usage: swift scripts/check-docs.swift
import Foundation

let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("check-docs: \(message)\n".utf8))
    exit(2)
}

func exists(_ path: String) -> Bool {
    FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false))
}

/// The path without `.` and `..` segments. NSString.standardizingPath keeps `..` in a relative path.
func normalized(_ path: String) -> String {
    var parts: [Substring] = []
    for part in path.split(separator: "/") where part != "." {
        if part == "..", let last = parts.last, last != ".." { parts.removeLast() } else { parts.append(part) }
    }
    return parts.joined(separator: "/")
}

/// The files git tracks, or would track, that are on disk.
func listedFiles() -> [String] {
    let git = Process()
    git.executableURL = URL(filePath: "/usr/bin/git")
    git.arguments = ["ls-files", "-z", "--cached", "--others", "--exclude-standard"]
    git.currentDirectoryURL = root
    let pipe = Pipe()
    git.standardOutput = pipe
    do { try git.run() } catch { fail("cannot run git: \(error)") }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    git.waitUntilExit()
    guard git.terminationStatus == 0 else { fail("git ls-files failed") }
    return String(decoding: output, as: UTF8.self).split(separator: "\0").map(String.init).filter(exists)
}

/// The file's text, or nil for a binary.
func text(of path: String) -> String? {
    guard let data = FileManager.default.contents(atPath: root.appending(path: path).path(percentEncoded: false)),
        !data.contains(0)
    else { return nil }
    return String(data: data, encoding: .utf8)
}

/// The lines of a Markdown file outside fenced code blocks, by line number.
func proseLines(of markdown: String) -> [(number: Int, text: String)] {
    var fence: Substring?
    var lines: [(Int, String)] = []
    for (index, line) in markdown.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        if let open = fence {
            if trimmed.hasPrefix(open) { fence = nil }
            continue
        }
        if let marker = trimmed.prefixMatch(of: #/```+|~~~+/#) {
            fence = marker.output
            continue
        }
        lines.append((index + 1, String(line)))
    }
    return lines
}

/// The anchors GitHub gives the headings: lowercase, punctuation dropped, spaces as hyphens, and a
/// counter after a repeated one.
func anchors(of markdown: String) -> Set<String> {
    var seen: [String: Int] = [:]
    var result: Set<String> = []
    for (_, line) in proseLines(of: markdown) {
        guard let heading = line.wholeMatch(of: #/#{1,6} +(.+?) *#* */#) else { continue }
        let slug = String(
            heading.output.1.lowercased().compactMap { character -> Character? in
                if character == " " { return "-" }
                return character.isLetter || character.isNumber || character == "-" || character == "_"
                    ? character : nil
            })
        let repeats = seen[slug, default: 0]
        seen[slug] = repeats + 1
        result.insert(repeats == 0 ? slug : "\(slug)-\(repeats)")
    }
    return result
}

let files = listedFiles()
var held = Set(files)
for file in files {
    var folder = (file as NSString).deletingLastPathComponent
    while !folder.isEmpty, held.insert(folder).inserted {
        folder = (folder as NSString).deletingLastPathComponent
    }
}

guard let spec = text(of: "SPEC.md") else { fail("cannot read SPEC.md") }
let sections = Set(
    proseLines(of: spec).compactMap { line in
        line.text.prefixMatch(of: #/#{2,3} (\d+(?:\.\d+)?)[. ]/#).map { String($0.output.1) }
    })

var problems: [String] = []
var linkCount = 0
var pathCount = 0
var referenceCount = 0

let reference = #/\bSPEC(?:\.md)?`? (\d+(?:\.\d+)?(?:(?:,? and |,? or |, )\d+(?:\.\d+)?)*)/#
let docPath = #/(?:^|[^\w\/.-])(docs\/[\w\/.-]+\.md)\b/#
// It starts at `](`, so an image inside a link does not hide the link's own target.
let link = #/\]\(\s*(<[^>]*>|(?:[^()\s]|\([^()\s]*\))+)(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)|^ {0,3}\[(?!\^)[^\]]+\]:\s+(\S+)/#

for path in files where !path.hasPrefix("docs/appserver-schema/") {
    guard let contents = text(of: path) else { continue }

    for (index, line) in contents.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        for match in line.matches(of: reference) {
            for number in match.output.1.matches(of: #/\d+(?:\.\d+)?/#) {
                referenceCount += 1
                if !sections.contains(String(number.output)) {
                    problems.append(
                        "\(path):\(index + 1): '\(match.output.0)' names \(number.output), which is no numbered heading of SPEC.md")
                }
            }
        }
        for match in line.matches(of: docPath) {
            pathCount += 1
            if !held.contains(String(match.output.1)) {
                problems.append("\(path):\(index + 1): '\(match.output.1)' is not a file git holds")
            }
        }
    }

    guard path.hasSuffix(".md") else { continue }
    let folder = (path as NSString).deletingLastPathComponent
    for (number, line) in proseLines(of: contents) {
        // Inline code is blanked, so a link shown as an example is not checked.
        for match in line.replacing(#/`[^`]*`/#, with: "``").matches(of: link) {
            guard var target = (match.output.1 ?? match.output.2).map(String.init) else { continue }
            if target.hasPrefix("<") { target = String(target.dropFirst().dropLast()) }
            if target.firstMatch(of: #/^[A-Za-z][A-Za-z0-9+.-]*:/#) != nil { continue }
            linkCount += 1
            let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let file = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let fragment = parts.count > 1 ? String(parts[1]) : ""
            let joined = file.hasPrefix("/") ? String(file.dropFirst()) : (folder as NSString).appendingPathComponent(file)
            let resolved = file.isEmpty ? path : normalized(joined)
            guard held.contains(resolved) else {
                problems.append("\(path):\(number): link '\(target)' points to \(resolved), which git does not hold")
                continue
            }
            if !fragment.isEmpty, resolved.hasSuffix(".md"), let linked = text(of: resolved),
                !anchors(of: linked).contains(fragment.lowercased())
            {
                problems.append("\(path):\(number): link '\(target)' names #\(fragment), which is no heading of \(resolved)")
            }
        }
    }
}

for problem in problems { print(problem) }
let summary = "\(linkCount) relative links, \(pathCount) docs/ paths, \(referenceCount) SPEC references"
if problems.isEmpty {
    print("check-docs: OK, \(summary)")
} else {
    print("check-docs: \(problems.count) broken in \(summary)")
    exit(1)
}
