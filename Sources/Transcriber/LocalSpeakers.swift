import AppKit
import Combine
import Darwin
import Foundation

struct SpeakerTurn: Codable, Sendable {
    let start: Double
    let end: Double
    let speaker: String
}

struct SpeakerDocument: Codable, Sendable {
    let version: Int
    let segments: [SpeakerTurn]
}

/// One optional Python worker at a time. Closing the sheet or pressing Cancel stops the worker.
final class LocalSpeakerProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        if running?.isRunning == true { running?.terminate() }
        lock.unlock()
        if let running {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if running.isRunning { kill(running.processIdentifier, SIGKILL) }
            }
        }
    }

    func run(audio: URL, modelFolder: String, python: String, count: Int) async throws -> SpeakerDocument {
        guard let script = Bundle.main.url(forResource: "transcriber_diarize", withExtension: "py") else {
            throw LocalAIError.message("The speaker worker is missing. Rebuild the app with build.sh to bundle scripts/transcriber_diarize.py.")
        }
        let folder = URL(fileURLWithPath: (modelFolder as NSString).expandingTildeInPath, isDirectory: true)
        for name in ["segmentation.onnx", "embedding.onnx"] {
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) else {
                throw LocalAIError.message("Choose a speaker model folder containing segmentation.onnx and embedding.onnx in Settings.")
            }
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-speakers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = temporary.appendingPathComponent("speakers.json")
        let log = temporary.appendingPathComponent("worker.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: log)
        defer { try? logHandle.close() }
        let worker = Process()
        let executable = (python.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard !executable.isEmpty else { throw LocalAIError.message("Set the Python executable in Settings.") }
        var arguments = [script.path, "--audio", audio.path, "--model-dir", folder.path,
                         "--output", output.path, "--speakers", String(count)]
        if executable.hasPrefix("/") { worker.executableURL = URL(fileURLWithPath: executable) }
        else { worker.executableURL = URL(fileURLWithPath: "/usr/bin/env"); arguments.insert(executable, at: 0) }
        worker.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "\(home)/.local/bin"]
        if executable.hasPrefix("/") {
            extraPaths.insert(URL(fileURLWithPath: executable).deletingLastPathComponent().path, at: 0)
        }
        environment["PATH"] = (extraPaths + [environment["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        worker.environment = environment
        worker.standardOutput = logHandle
        worker.standardError = logHandle
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                worker.terminationHandler = { process in
                    self.lock.lock(); let wasCancelled = self.cancelled; self.process = nil; self.lock.unlock()
                    if wasCancelled { continuation.resume(throwing: CancellationError()) }
                    else if process.terminationStatus == 0 { continuation.resume() }
                    else {
                        let details = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                        continuation.resume(throwing: LocalAIError.message("Speaker analysis failed. \(String(details.suffix(4000)))"))
                    }
                }
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                process = worker
                do { try worker.run(); lock.unlock() }
                catch { process = nil; worker.terminationHandler = nil; lock.unlock(); continuation.resume(throwing: error); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + 1800) { [weak self, weak worker] in
                    if worker?.isRunning == true { self?.cancel() }
                }
            }
        } onCancel: { self.cancel() }
        try Task.checkCancellation()
        let data = try Data(contentsOf: output)
        guard data.count < 20_000_000 else { throw LocalAIError.message("The speaker result is too large.") }
        let result = try JSONDecoder().decode(SpeakerDocument.self, from: data)
        guard result.version == 1, result.segments.count <= 100_000,
              result.segments.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && !$0.speaker.isEmpty }) else {
            throw LocalAIError.message("The speaker worker returned invalid time ranges.")
        }
        return result
    }
}

@MainActor
final class LocalSpeakers: ObservableObject {
    @Published var result = ""
    @Published var names: [String: String] = [:]
    @Published var status = ""
    @Published var error: String?
    @Published var isBusy = false
    private(set) var document: SpeakerDocument?
    private var lines: [(time: String, label: String, text: String)] = []
    private var task: Task<Void, Never>?
    private var worker: LocalSpeakerProcess?
    private var generation = UUID()

    func cancel() {
        let wasBusy = isBusy
        generation = UUID()
        task?.cancel(); worker?.cancel()
        task = nil; worker = nil; isBusy = false
        if wasBusy { status = "Cancelled" }
    }

    func reset() { cancel(); result = ""; names = [:]; document = nil; lines = []; error = nil; status = "" }

    func analyze(audio: URL, segments: [TranscriptSegment], timestamps: [String], live: Bool, count: Int) {
        cancel()
        let token = UUID(); generation = token
        let process = LocalSpeakerProcess(); worker = process
        isBusy = true; error = nil; status = "Finding speakers locally…"
        let defaults = UserDefaults.standard
        let python = defaults.string(forKey: "speakerPython") ?? "python3"
        let models = defaults.string(forKey: "speakerModelFolder") ?? ""
        task = Task {
            do {
                let analysis = try await process.run(audio: audio, modelFolder: models, python: python, count: count)
                try Task.checkCancellation()
                guard generation == token else { return }
                document = analysis
                names = Dictionary(uniqueKeysWithValues: Set(analysis.segments.map(\.speaker)).map { ($0, $0) })
                let finalTime = analysis.segments.map(\.end).max() ?? 0
                lines = segments.enumerated().map { index, segment in
                    // Live timestamps mark phrase completion; imported timestamps mark phrase start.
                    let liveOffset = segment.audioOffset ?? segment.offset
                    let previousLiveOffset = index > 0 ? (segments[index - 1].audioOffset ?? segments[index - 1].offset) : 0
                    let start = live ? (previousLiveOffset <= liveOffset ? previousLiveOffset : 0) : segment.offset
                    let end = live ? max(start + 0.01, liveOffset)
                        : (segment.end ?? (index + 1 < segments.count ? segments[index + 1].offset : max(finalTime, start + 1)))
                    var overlap: [String: Double] = [:]
                    for turn in analysis.segments {
                        overlap[turn.speaker, default: 0] += max(0, min(end, turn.end) - max(start, turn.start))
                    }
                    let best = overlap.max { $0.value < $1.value }
                    let label = (best?.value ?? 0) > 0 ? best!.key : "Unassigned"
                    return (timestamps[index], label, segment.text)
                }
                rebuild()
                status = "Ready · \(names.count) speakers · labels use maximum audio overlap"
            } catch {
                guard generation == token else { return }
                if Task.isCancelled || error is CancellationError { status = "Cancelled" }
                else { self.error = error.localizedDescription; status = "Could not analyze speakers" }
            }
            if generation == token { isBusy = false; task = nil; worker = nil }
        }
    }

    func rename(_ speaker: String, to name: String) { names[speaker] = name; rebuild() }
    private func rebuild() {
        result = lines.map { "[\($0.time)] \(names[$0.label] ?? $0.label): \($0.text)" }.joined(separator: "\n\n")
    }

    func exportJSON() throws -> Data {
        guard let document else { throw LocalAIError.message("Analyze speakers first.") }
        struct Export: Encodable { let version: Int; let segments: [SpeakerTurn]; let names: [String: String]; let transcript: String }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Export(version: 1, segments: document.segments, names: names, transcript: result))
    }
}
