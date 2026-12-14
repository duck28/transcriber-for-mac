import SwiftUI

@main
struct TranscriberApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage(TranscriptionModel.menuBarPreference) private var showsMenuBarItem = false

    var body: some Scene {
        Window("Transcriber", id: "main") {
            ContentView()
                .environmentObject(appDelegate.model)
        }
        .commands {
            TranscriberCommands(model: appDelegate.model)
        }

        Settings {
            SettingsView()
                .environmentObject(appDelegate.model)
        }

        MenuBarExtra(isInserted: $showsMenuBarItem) {
            TranscriberMenuBar(model: appDelegate.model)
        } label: {
            MenuBarIcon(model: appDelegate.model)
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var model: TranscriptionModel

    var body: some View {
        Image(systemName: model.isRunning ? "record.circle.fill" : "waveform")
            .accessibilityLabel(model.isRunning ? "Transcriber is recording" : "Transcriber")
    }
}

@MainActor
private struct TranscriberMenuBar: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: TranscriptionModel

    var body: some View {
        if model.isRunning {
            Text("Transcribing")
        } else if model.isStartingRecording {
            Text("Preparing transcription…")
        } else if model.isFinishingRecording {
            Text("Finishing transcription…")
        } else if let activity = model.activity {
            Text(activity.title)
        }
        if !model.isRunning, let error = model.errorMessage {
            Text(error)
        }
        Button(model.isRunning ? "Stop Transcribing" : "Start Transcribing") {
            if !model.isRunning && model.hasUnsavedChanges { showWindow() }
            model.toggle()
        }
        .disabled(!model.canToggleTranscription)
        Button("Show Transcriber", action: showWindow)

        Divider()

        Button("Open Transcript…") {
            showWindow()
            model.chooseTextTranscript()
        }
        .disabled(!model.isIdle)
        Button("Copy Transcript", action: model.copyToClipboard)
            .disabled(model.segments.isEmpty)
        Button("Local AI…") {
            showWindow()
            model.showLocalAI = true
        }
        .disabled(!model.isIdle || model.segments.isEmpty)

        Divider()

        SettingsLink { Text("Settings…") }
        Button("Quit Transcriber") {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.terminate(nil)
        }
    }

    private func showWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = TranscriptionModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.appearance.apply()
        UpdateChecker.shared.checkOnLaunch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !UserDefaults.standard.bool(forKey: TranscriptionModel.menuBarPreference)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.applicationShouldTerminate()
    }
}

private struct TranscriberCommands: Commands {
    @ObservedObject var model: TranscriptionModel

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Check for Updates…") { Task { await UpdateChecker.shared.check(manual: true) } }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Transcript") { model.newTranscript() }
                .keyboardShortcut("n")
                .disabled(!model.canStartNewTranscript)
            Divider()
            Button("Open Transcript…", action: model.chooseTextTranscript)
                .keyboardShortcut("o")
                .disabled(!model.isIdle)
            Button("Transcribe Audio File…", action: model.chooseAudioFile)
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(!model.isIdle || !model.isSelectedLocaleInstalled)
            Button("Import from YouTube…") { model.showYouTubeImport = true }
                .keyboardShortcut("y", modifiers: [.command, .shift])
                .disabled(!model.isIdle || !model.isSelectedLocaleInstalled)
            Divider()
            Toggle("Narrator Mode", isOn: $model.narratorMode)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!model.isIdle)
            Menu("Export Subtitles") {
                ForEach(SubtitleFormat.allCases) { format in
                    Button(format.menuTitle) { model.exportSubtitles(format) }
                }
                if model.finalCutProURL != nil {
                    Divider()
                    Button("Open in Final Cut Pro", action: model.openInFinalCutPro)
                }
            }
            .disabled(!model.canExportSubtitles)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save As…") { model.save() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.segments.isEmpty)
            Button("Rename Transcript…") { model.showRenameTranscript = true }
            Button("Show in Finder", action: model.revealInFinder)
        }
        CommandGroup(replacing: .sidebar) {
            Button(model.showsSidebar ? "Hide Transcripts" : "Show Transcripts") { model.showsSidebar.toggle() }
                .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandGroup(after: .toolbar) {
            Picker("Appearance", selection: $model.appearance) {
                ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
            }
        }
    }
}
