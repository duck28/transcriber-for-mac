import Foundation
import UniformTypeIdentifiers

/// Separates readable passages from a text file without altering the original content.
struct PlainTextTranscript: Sendable {
    struct Passage: Sendable {
        let timestamp: String?
        let text: String
    }

    enum ReadingError: LocalizedError {
        case unsupportedFormat, notText, empty

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "Choose a plain-text or Markdown transcript."
            case .notText: "This file couldn't be read as plain text. Save it as UTF-8 and try again."
            case .empty: "This transcript doesn't contain any text."
            }
        }
    }

    static let supportedTypes: [UTType] = [.plainText] + ["md", "markdown"].compactMap { UTType(filenameExtension: $0) }
    private static let textExtensions: Set<String> = ["txt", "text", "md", "markdown"]
    private static let timestampRow = try! NSRegularExpression(
        pattern: #"^\[(\d{1,9}:(?:[0-5]\d:)?[0-5]\d(?:[.,]\d{1,3})?)\][ \t]+(.+)$"#
    )

    var url: URL
    let text: String
    let passages: [Passage]

    static func supports(_ url: URL) -> Bool {
        if textExtensions.contains(url.pathExtension.lowercased()) { return true }
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return false }
        return type.conforms(to: .plainText)
    }

    init(url: URL) throws {
        try Task.checkCancellation()
        guard Self.supports(url) else { throw ReadingError.unsupportedFormat }
        let file = url.resolvingSymlinksInPath()
        let values = try file.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw ReadingError.unsupportedFormat }
        var encoding = String.Encoding.utf8
        let contents = try String(contentsOf: file, usedEncoding: &encoding)
        try Task.checkCancellation()
        guard !contents.unicodeScalars.contains(where: { $0.value == 0 }) else { throw ReadingError.notText }
        try self.init(url: url, text: contents)
    }

    init(url: URL, text: String) throws {
        self.url = url
        self.text = text
        var passages: [Passage] = []
        var lines: [String] = []
        var timestamp: String?

        func finishPassage() {
            if !lines.isEmpty {
                passages.append(Passage(timestamp: timestamp, text: lines.joined(separator: "\n")))
            }
            lines.removeAll(keepingCapacity: true)
            timestamp = nil
        }

        text.enumerateLines { rawLine, stop in
            guard !Task.isCancelled else {
                stop = true
                return
            }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                finishPassage()
            } else if line.first == "[",
                      let match = Self.timestampRow.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let stamp = Range(match.range(at: 1), in: line),
                      let body = Range(match.range(at: 2), in: line) {
                finishPassage()
                timestamp = String(line[stamp])
                lines.append(String(line[body]))
            } else {
                lines.append(rawLine)
            }
        }
        try Task.checkCancellation()
        finishPassage()

        guard !passages.isEmpty else { throw ReadingError.empty }
        self.passages = passages
    }
}
