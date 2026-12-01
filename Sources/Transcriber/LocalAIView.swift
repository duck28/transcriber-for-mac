import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct LocalAIView: View {
    @EnvironmentObject private var model: TranscriptionModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var workspace: LocalAIWorkspace
    @ObservedObject var speakers: LocalSpeakers
    @Binding var mode: String
    @State private var question = ""
    @State private var language = "English"
    @State private var searchLibrary = false
    @State private var audio: URL?
    @State private var speakerCount = 0
    @State private var saveError: String?
    let onRevealSegment: (UUID) -> Void

    private let modes = ["Notes", "Ask", "Clean up", "Translate", "Speakers"]
    private var isSpeakers: Bool { mode == "Speakers" }
    private var panelSize: CGSize {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1000, height: 900)
        return CGSize(width: max(480, min(820, screen.width - 60)), height: max(320, min(740, screen.height - 80)))
    }
    private var busy: Bool { workspace.isBusy || speakers.isBusy }
    private var output: Binding<String> { isSpeakers ? $speakers.result : $workspace.result }
    private var snapshot: [AISource] {
        model.segments.enumerated().flatMap { index, segment in
            let parts = LocalAIWorkspace.chunks([segment.text], limit: 1800)
            return parts.enumerated().map { part, text in
                AISource(id: "S\(index + 1)" + (parts.count > 1 ? "P\(part + 1)" : ""),
                         label: model.timestamp(for: segment), text: text, segmentID: segment.id)
            }
        }
    }

    var body: some View {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Local AI", systemImage: "sparkles").font(.title2.weight(.semibold))
                    Text("Work with finalized text on this Mac. The original transcript stays intact.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                SettingsLink { Label("Setup", systemImage: "gearshape") }.buttonStyle(.bordered)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("Task", selection: $mode) { ForEach(modes, id: \.self) { Text($0).tag($0) } }
                .pickerStyle(.segmented)
                .onChange(of: mode) { workspace.cancel(); speakers.cancel() }
            if isSpeakers { speakerControls }
            else { textControls }
            if !model.isIdle { Text("Stop transcription before starting a local AI task.").font(.caption).foregroundStyle(.secondary) }
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { workspace.cancel(); speakers.cancel() }
                } else {
                    Button(isSpeakers ? "Analyze Speakers" : actionTitle, action: run)
                        .glassButtonStyle(prominent: true)
                        .disabled(!model.isIdle || (isSpeakers ? (audio == nil || model.segments.isEmpty)
                                  : (model.segments.isEmpty && !(mode == "Ask" && searchLibrary))))
                }
                Text(isSpeakers ? speakers.status : workspace.status)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
            }
            if let error = saveError ?? (isSpeakers ? speakers.error : workspace.error) {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if isSpeakers, !speakers.names.isEmpty {
                DisclosureGroup("Speaker names") {
                    ScrollView {
                        VStack {
                            ForEach(speakers.names.keys.sorted(), id: \.self) { speaker in
                                HStack {
                                    Text(speaker).frame(width: 100, alignment: .leading)
                                    TextField("Name", text: Binding(get: { speakers.names[speaker] ?? speaker },
                                                                   set: { speakers.rename(speaker, to: $0) }))
                                }
                            }
                        }.padding(.top, 6)
                    }.frame(maxHeight: 100)
                    Text("Renaming rebuilds the labeled draft. Make free-text edits after naming speakers.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            TextEditor(text: output)
                .font(.system(.body, design: .monospaced))
                .padding(8)
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)) }
                .accessibilityLabel("Editable AI draft")
                .disabled(busy)
                .frame(height: max(220, panelSize.height - 400))
            if !isSpeakers, !workspace.sources.isEmpty { sourceList }
            HStack {
                Text("Editable derived draft · verify facts against its sources")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(output.wrappedValue, forType: .string)
                }.disabled(output.wrappedValue.isEmpty)
                if isSpeakers {
                    Button("Save Speaker JSON…") { saveJSON() }.disabled(speakers.document == nil || busy)
                }
                Button("Save Draft…") { saveDraft() }.disabled(output.wrappedValue.isEmpty || busy)
            }
          }.padding(22)
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .onAppear {
            switch model.source {
            case let .file(url), let .narration(url): audio = url
            default: break
            }
        }
        .onDisappear { workspace.cancel(); speakers.cancel() }
        .onChange(of: model.transcriptID) {
            workspace.cancel(); speakers.cancel(); dismiss()
        }
    }

    private var actionTitle: String {
        switch mode {
        case "Notes": return "Generate Notes"
        case "Ask": return "Ask Local AI"
        case "Translate": return "Translate"
        default: return "Clean Up Transcript"
        }
    }

    @ViewBuilder private var textControls: some View {
        if mode == "Ask" {
            TextField("What was decided about…?", text: $question, axis: .vertical)
                .lineLimit(1...3).textFieldStyle(.roundedBorder)
            Toggle("Search my transcript folder with local embeddings", isOn: $searchLibrary)
                .font(.callout)
            if searchLibrary {
                Text(model.saveFolder.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } else if mode == "Translate" {
            HStack { Text("Translate into"); TextField("Language", text: $language).textFieldStyle(.roundedBorder) }
        } else {
            Text(mode == "Notes"
                 ? "Summaries, decisions, action items and open questions, linked to their transcript sources."
                 : "Improve punctuation and obvious recognition errors while preserving meaning and source references.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var speakerControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Choose Matching Audio…") { chooseAudio() }
                Text(audio?.lastPathComponent ?? "No audio selected").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Stepper(speakerCount == 0 ? "Speakers: automatic" : "Speakers: \(speakerCount)", value: $speakerCount, in: 0...12)
                    .fixedSize()
            }
            Text("Uses the optional local sherpa-onnx worker and downloaded speaker models. Select audio that starts at the same instant as this transcript. Live phrase labels are approximate; recordings from separate runs must be combined to match the full timeline.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var sourceList: some View {
        DisclosureGroup("Sources (\(workspace.sources.count))") {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(workspace.sources) { source in
                        Button {
                            if let segment = source.segmentID { onRevealSegment(segment) }
                            else if let file = source.file { NSWorkspace.shared.open(file) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("[\(source.id)] \(source.label)").font(.callout.weight(.semibold))
                                Text(source.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }.padding(.vertical, 6)
            }.frame(maxHeight: 120)
        }
    }

    private func run() {
        guard model.isIdle else { return }
        saveError = nil
        if isSpeakers {
            guard let audio else { return }
            speakers.analyze(audio: audio, segments: model.segments, timestamps: model.segments.map { model.timestamp(for: $0) },
                             live: model.source == .live, count: speakerCount)
        } else {
            workspace.generate(mode: mode, question: question, language: language, sources: snapshot,
                               library: mode == "Ask" && searchLibrary ? model.saveFolder : nil)
        }
    }

    private func chooseAudio() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { audio = panel.url }
    }

    private func saveDraft() {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = (model.title.isEmpty ? "Transcript" : model.title) + "." + mode.lowercased().replacingOccurrences(of: " ", with: "-") + ".md"
        panel.directoryURL = model.savedURL?.deletingLastPathComponent() ?? model.saveFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !isOriginal(url) else {
            saveError = "Choose a different file to preserve the original transcript."; return
        }
        do { try output.wrappedValue.write(to: url, atomically: true, encoding: .utf8); saveError = nil }
        catch { saveError = error.localizedDescription }
    }

    private func saveJSON() {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = (model.title.isEmpty ? "Transcript" : model.title) + ".speakers.json"
        panel.directoryURL = model.saveFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !isOriginal(url) else {
            saveError = "Choose a different file to preserve the original transcript."; return
        }
        do { try speakers.exportJSON().write(to: url, options: .atomic); saveError = nil }
        catch { saveError = error.localizedDescription }
    }

    private func isOriginal(_ url: URL) -> Bool {
        guard let original = model.savedURL else { return false }
        return url.resolvingSymlinksInPath().standardizedFileURL.path.caseInsensitiveCompare(
            original.resolvingSymlinksInPath().standardizedFileURL.path) == .orderedSame
    }
}

@MainActor
struct LocalAISettingsView: View {
    @AppStorage("localAIAddress") private var address = "http://127.0.0.1:11434"
    @AppStorage("localAIModel") private var model = ""
    @AppStorage("localAIEmbeddingModel") private var embeddingModel = ""
    @AppStorage("speakerPython") private var python = "python3"
    @AppStorage("speakerModelFolder") private var speakerModels = ""
    @State private var models: [String] = []
    @State private var status = ""
    @State private var refreshing = false
    @State private var refreshTask: Task<Void, Never>?

    var body: some View {
        Section("Local AI · Ollama") {
            TextField("Server address", text: $address)
            TextField("Chat model", text: $model, prompt: Text("Choose an installed instruction model"))
            TextField("Embedding model", text: $embeddingModel, prompt: Text("Needed for semantic library search"))
            HStack {
                Button(refreshing ? "Connecting…" : "Find Installed Models", action: refresh).disabled(refreshing)
                if refreshing { ProgressView().controlSize(.small) }
                Button("Clear Search Index") {
                    Task {
                        do { try await LocalAISearch.shared.clear(); status = "The local search index was cleared." }
                        catch { status = error.localizedDescription }
                    }
                }
            }
            if !models.isEmpty {
                Menu("Use installed model…") {
                    ForEach(models, id: \.self) { name in
                        Menu(name) {
                            Button("For chat and writing") { model = name }
                            Button("For embeddings") { embeddingModel = name }
                        }
                    }
                }
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            Text("Install and start Ollama, then download a chat model and an embedding model in Ollama. Only localhost servers and downloaded local models are accepted. AI runs only when you request it; no transcripts are sent to a cloud service.")
                .font(.caption).foregroundStyle(.secondary)
            Link("Ollama setup", destination: URL(string: "https://docs.ollama.com/quickstart")!)
        }
        Section("Local Speaker Recognition · Optional") {
            TextField("Python executable", text: $python)
            HStack {
                TextField("Model folder", text: $speakerModels)
                Button("Choose…") {
                    let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
                    if panel.runModal() == .OK { speakerModels = panel.url?.path ?? "" }
                }
            }
            Text("Install sherpa-onnx, numpy and soundfile into this Python environment. The model folder must contain segmentation.onnx and embedding.onnx. FFmpeg is also needed for formats soundfile cannot read, such as some M4A recordings. Models and dependencies are never installed automatically.")
                .font(.caption).foregroundStyle(.secondary)
            Text("python3 -m pip install sherpa-onnx numpy soundfile")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Link("Speaker model setup", destination: URL(string: "https://k2-fsa.github.io/sherpa/onnx/speaker-diarization/index.html")!)
        }
        .onDisappear { refreshTask?.cancel() }
    }

    private func refresh() {
        refreshing = true; status = ""; models = []
        refreshTask = Task {
            do {
                let installed = try await LocalAIClient(address: address).models()
                try Task.checkCancellation()
                models = installed
                status = installed.isEmpty ? "No local models found. Download models in Ollama first." : "\(installed.count) local models available."
            } catch {
                if !Task.isCancelled { status = error.localizedDescription }
            }
            refreshing = false
        }
    }
}
