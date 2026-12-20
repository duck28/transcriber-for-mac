import Foundation
import Testing
@testable import Transcriber

struct TranscriberTests {
    private func withTempFolder(_ name: String, _ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcriber-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    // MARK: - PlainTextTranscript

    @Test func plainTextTranscriptParsesTimestampsUnicodeAndMarkdown() async throws {
        try await withTempFolder("plain-text") { folder in
            let savedFile = folder.appendingPathComponent("Earlier transcript.TXT")
            let original = "Meeting\r\nSource: recording.m4a\r\n\r\n[00:01] Anna: Entscheid\r\n[01:02:03.4] Alex: café\r\n  Follow-up\r\n"
            try original.write(to: savedFile, atomically: true, encoding: .utf8)
            let opened = try PlainTextTranscript(url: savedFile)
            #expect(opened.text == original)
            #expect(opened.passages.map(\.timestamp) == [nil, "00:01", "01:02:03.4"])
            #expect(opened.passages.map(\.text) == [
                "Meeting\nSource: recording.m4a",
                "Anna: Entscheid",
                "Alex: café\n  Follow-up",
            ])

            let markdown = folder.appendingPathComponent("Notes.md")
            let notes = "# Agenda\n\n- Review\n- Release"
            try notes.write(to: markdown, atomically: true, encoding: .utf16)
            let openedNotes = try PlainTextTranscript(url: markdown)
            #expect(openedNotes.text == notes)
            #expect(openedNotes.passages.count == 2)
            #expect(openedNotes.passages.allSatisfy { $0.timestamp == nil })

            #expect(throws: PlainTextTranscript.ReadingError.empty) {
                _ = try PlainTextTranscript(url: savedFile, text: " \r\n\t\n")
            }
            #expect(throws: PlainTextTranscript.ReadingError.unsupportedFormat) {
                _ = try PlainTextTranscript(url: folder.appendingPathComponent("Recording.m4a"))
            }
        }
    }

    // MARK: - TranscriptFolder

    @Test func transcriptFolderErrorsAndOperations() async throws {
        #expect(
            TranscriptFolder.FolderError.exists("Demo").errorDescription
                == "There's already an item named “Demo” there."
        )

        try await withTempFolder("folder") { folder in
            let inner = try TranscriptFolder.createFolder(in: folder, named: "Inner")
            #expect(FileManager.default.fileExists(atPath: inner.path))

            #expect(throws: (any Error).self) {
                _ = try TranscriptFolder.move(inner, into: inner)
            }

            let talk = folder.appendingPathComponent("Talk.txt")
            let subs = folder.appendingPathComponent("Talk.srt")
            let taken = folder.appendingPathComponent("Meeting.txt")
            try "text".write(to: talk, atomically: true, encoding: .utf8)
            try "subs".write(to: subs, atomically: true, encoding: .utf8)
            try "taken".write(to: taken, atomically: true, encoding: .utf8)

            let renamed = try TranscriptFolder.renameTranscript(talk, to: "Meeting")
            #expect(renamed.lastPathComponent == "Meeting 2.txt")
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Meeting 2.srt").path))
            #expect(!FileManager.default.fileExists(atPath: subs.path))

            #expect(throws: (any Error).self) {
                _ = try TranscriptFolder.rename(renamed, to: "bad/name")
            }
        }
    }

    // MARK: - TranscriptTiming

    @Test func transcriptTimingFormattingAndThreadSafety() async {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let liveTiming = TranscriptTiming(source: .live, startDate: baseDate)
        let fileTiming = TranscriptTiming(source: .file(URL(fileURLWithPath: "/tmp/a.m4a")), startDate: baseDate)
        let narrationTiming = TranscriptTiming(source: .narration(URL(fileURLWithPath: "/tmp/a.m4a")), startDate: baseDate)

        #expect(fileTiming.timestamp(for: TranscriptSegment(offset: 65, text: "a")) == "01:05")
        #expect(fileTiming.timestamp(for: TranscriptSegment(offset: 3665, text: "a")) == "1:01:05")
        #expect(narrationTiming.timestamp(for: TranscriptSegment(offset: 12.4, text: "a")) == "00:12.4")

        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<8 {
                group.addTask {
                    for step in 0..<200 {
                        let stamp = liveTiming.timestamp(for: TranscriptSegment(offset: TimeInterval(i * 100 + step), text: "x"))
                        if stamp.count != 8 { return false }
                    }
                    return true
                }
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }

    // MARK: - LocalAIStructured & LocalAIClient

    @Test func localAIStructuredValidatesCitationsAndOwners() throws {
        let evidence = [
            AISource(id: "S1", label: "00:05", text: "Ana will prepare the checklist on Friday."),
            AISource(id: "S2", label: "00:20", text: "We decided to wait for budget approval."),
        ]
        let validNotes = """
        {
          "summary": [{"text": "Release checklist is being prepared.", "sources": ["S1"]}],
          "decisions": [{"text": "Wait for budget approval.", "sources": ["S2"]}],
          "action_items": [
            {"text": "Prepare checklist", "owner": "Ana", "deadline": "Friday", "sources": ["S1"]},
            {"text": "Follow up", "owner": "Mallory", "deadline": "Monday", "sources": ["S2"]}
          ],
          "open_questions": []
        }
        """
        let rendered = try LocalAIStructured.renderNotes(validNotes, evidence: evidence)
        #expect(rendered.contains("Owner: Ana · Due: Friday"))
        #expect(!rendered.contains("Mallory"))
        #expect(!rendered.contains("Monday"))

        let fabricated = """
        {"answer": "Yes", "sources": ["S99"], "insufficient_evidence": false}
        """
        #expect(throws: (any Error).self) {
            _ = try LocalAIStructured.renderAnswer(fabricated, evidence: evidence)
        }
    }

    @Test func localAIClientLoopbackValidation() throws {
        let localhost = try LocalAIClient(address: "http://localhost:11434")
        #expect(localhost.baseURL.host == "127.0.0.1")
        _ = try LocalAIClient(address: "http://127.0.0.1:11434")
        _ = try LocalAIClient(address: "http://[::1]:11434")

        for invalid in [
            "http://example.com:11434",
            "http://127.0.0.1.evil.test:11434",
            "http://user@127.0.0.1:11434",
            "http://127.0.0.1:11434/api",
            "http://127.0.0.1:11434/?q=1",
        ] {
            #expect(throws: (any Error).self) {
                _ = try LocalAIClient(address: invalid)
            }
        }
    }

    // MARK: - LocalAISearch.library

    @Test func librarySearchIndexesTxtAndMarkdownAndSkipsBadFiles() async throws {
        try await withTempFolder("library") { folder in
            try "[00:05] Approved the release.\n".write(
                to: folder.appendingPathComponent("meeting.txt"), atomically: true, encoding: .utf8
            )
            try "[00:12] Markdown transcript entry.\n".write(
                to: folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8
            )
            // Oversized (>2 MB) and invalid binary .txt files should be skipped without aborting the scan.
            try Data(repeating: 0x41, count: 2_100_000).write(to: folder.appendingPathComponent("huge.txt"))
            try Data([0xFF, 0xFE, 0x00, 0xD8, 0x00]).write(to: folder.appendingPathComponent("corrupt.txt"))

            let passages = try await LocalAISearch.shared.library(folder)
            #expect(passages.count == 2)
            let names = Set(passages.compactMap { $0.file?.lastPathComponent })
            #expect(names == ["meeting.txt", "notes.md"])
        }
    }

    // MARK: - Subtitles

    @Test func subtitleBuilderAndWriters() {
        let words = [
            TimedWord(text: "Hello", start: 0.0, end: 0.4),
            TimedWord(text: "world.", start: 0.45, end: 0.9),
            TimedWord(text: "Second", start: 2.0, end: 2.4),
            TimedWord(text: "sentence.", start: 2.45, end: 2.9),
        ]
        let cues = SubtitleBuilder.cues(from: words, style: .standard)
        #expect(cues.count == 2)
        #expect(cues[0].text == "Hello world.")
        #expect(cues[1].text == "Second sentence.")

        let srt = SubtitleWriter.srt(cues)
        #expect(srt.contains("00:00:00,000 -->"))
        #expect(srt.contains("Hello world."))

        let vtt = SubtitleWriter.webVTT(cues)
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(vtt.contains("00:00:00.000 -->"))
    }
}
