import Foundation

@main
struct PlainTextTranscriptTests {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcriber-text-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let savedFile = folder.appendingPathComponent("Earlier transcript.TXT")
        let original = "Meeting\r\nSource: recording.m4a\r\n\r\n[00:01] Anna: Entscheid\r\n[01:02:03.4] Alex: café\r\n  Follow-up\r\n"
        try original.write(to: savedFile, atomically: true, encoding: .utf8)
        let opened = try PlainTextTranscript(url: savedFile)
        precondition(opened.text == original)
        precondition(opened.passages.map(\.timestamp) == [nil, "00:01", "01:02:03.4"])
        precondition(opened.passages.map(\.text) == [
            "Meeting\nSource: recording.m4a", "Anna: Entscheid", "Alex: café\n  Follow-up"
        ])
        precondition(try! Data(contentsOf: savedFile) == Data(original.utf8))

        let markdown = folder.appendingPathComponent("Notes.md")
        let notes = "# Agenda\n\n- Review\n- Release"
        try notes.write(to: markdown, atomically: true, encoding: .utf16)
        let openedNotes = try PlainTextTranscript(url: markdown)
        precondition(openedNotes.text == notes)
        precondition(openedNotes.passages.count == 2 && openedNotes.passages.allSatisfy { $0.timestamp == nil })

        do {
            _ = try PlainTextTranscript(url: savedFile, text: " \r\n\t\n")
            preconditionFailure("Whitespace-only transcripts must be rejected")
        } catch PlainTextTranscript.ReadingError.empty {}

        do {
            _ = try PlainTextTranscript(url: folder.appendingPathComponent("Recording.m4a"))
            preconditionFailure("Audio files must continue through the audio importer")
        } catch PlainTextTranscript.ReadingError.unsupportedFormat {}

        print("Passed text transcript checks for timestamps, CRLF, Unicode, Markdown, and invalid files")
    }
}
