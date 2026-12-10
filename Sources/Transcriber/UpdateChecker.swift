import AppKit
import Foundation
import SwiftUI

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()
    static let releases = URL(string: "https://github.com/duck28/transcriber-for-mac/releases")!
    @Published private(set) var latestVersion: String?
    @Published private(set) var updateAvailable = false
    @Published private(set) var isChecking = false
    @Published private(set) var status = ""
    @Published var dismissed = false
    private var checkedOnLaunch = false
    private var releaseURL: URL?
    var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.1" }

    func checkOnLaunch() {
        guard !checkedOnLaunch else { return }
        checkedOnLaunch = true
        let automatic = UserDefaults.standard.object(forKey: "automaticallyCheckUpdates") as? Bool ?? true
        if automatic { Task { await check() } }
    }

    func check(manual: Bool = false) async {
        guard !isChecking else { return }
        isChecking = true
        status = "Checking GitHub Releases…"
        defer { isChecking = false }
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/duck28/transcriber-for-mac/releases/latest")!)
            request.timeoutInterval = 15
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Transcriber-Mac/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 404 {
                latestVersion = nil; updateAvailable = false; status = "No public releases are available yet."
            } else {
                guard (200..<300).contains(http.statusCode), data.count < 2_000_000 else {
                    throw LocalAIError.message("GitHub Releases returned HTTP \(http.statusCode). Try again later.")
                }
                let release = try JSONDecoder().decode(Release.self, from: data)
                guard !release.draft, !release.prerelease, let latest = Self.version(release.tag_name),
                      let current = Self.version(currentVersion) else {
                    throw LocalAIError.message("The latest release does not have a stable version number.")
                }
                latestVersion = release.tag_name
                updateAvailable = latest.lexicographicallyPrecedes(current) == false && latest != current
                // Construct the destination from our fixed repository and a validated numeric tag.
                releaseURL = Self.releases.appendingPathComponent("tag").appendingPathComponent(release.tag_name)
                status = updateAvailable ? "Transcriber \(release.tag_name) is available. You have \(currentVersion)."
                    : "Transcriber \(currentVersion) is up to date."
                if updateAvailable { dismissed = false }
            }
        } catch { status = "Could not check for updates: \(error.localizedDescription)" }
        if manual {
            let alert = NSAlert(); alert.messageText = "Transcriber Updates"; alert.informativeText = status
            if updateAvailable { alert.addButton(withTitle: "View Release"); alert.addButton(withTitle: "Later") }
            else { alert.addButton(withTitle: "OK") }
            if alert.runModal() == .alertFirstButtonReturn, updateAvailable { openRelease() }
        }
    }

    func openRelease() { NSWorkspace.shared.open(releaseURL ?? Self.releases) }

    nonisolated static func version(_ tag: String) -> [Int]? {
        var value = tag
        if value.hasPrefix("v") || value.hasPrefix("V") { value.removeFirst() }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3, components.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        let numbers = components.compactMap { Int($0) }
        return numbers.count == 3 ? numbers : nil
    }

    private struct Release: Decodable { let tag_name: String; let prerelease: Bool; let draft: Bool }
}

@MainActor
struct UpdateSettingsView: View {
    @ObservedObject private var checker = UpdateChecker.shared
    @AppStorage("automaticallyCheckUpdates") private var automatic = true
    var body: some View {
        Section("Updates") {
            Toggle("Check for updates when Transcriber starts", isOn: $automatic)
            LabeledContent("Version", value: checker.currentVersion)
            Button(checker.isChecking ? "Checking…" : "Check for Updates…") { Task { await checker.check(manual: true) } }
                .disabled(checker.isChecking)
            if !checker.status.isEmpty { Text(checker.status).font(.caption).foregroundStyle(.secondary) }
            if checker.updateAvailable { Button("View Release", action: checker.openRelease) }
            Text("Checks the public Transcriber for Mac releases on GitHub. Updates are downloaded and installed only when you choose to do so.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
