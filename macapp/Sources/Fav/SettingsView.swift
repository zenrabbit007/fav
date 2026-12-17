import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: Settings
    @State private var testResult = ""
    @State private var testing = false
    @State private var mountInfo = ""
    @State private var showingToken = false

    var body: some View {
        Form {
            Section("Share to index") {
                TextField("Mount point", text: $settings.sharePath)
                HStack(spacing: 8) {
                    Button("Choose…") { chooseShare() }
                    Button(testing ? "Checking…" : "Detect from share") { detect() }
                        .disabled(testing)
                    Spacer()
                }
                if !mountInfo.isEmpty {
                    Text(mountInfo)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Server") {
                TextField("Server host or IP", text: $settings.host)
                TextField("Port", value: $settings.port, format: .number.grouping(.never))
                Toggle("Use TLS (https)", isOn: $settings.useTLS)
                TextField("Certificate SHA-256 (optional)", text: $settings.fingerprint)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                HStack(spacing: 8) {
                    if showingToken {
                        TextField("Token (optional)", text: $settings.token)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                    } else {
                        SecureField("Token (optional)", text: $settings.token)
                    }
                    Button(showingToken ? "Hide" : "Show") { showingToken.toggle() }
                        .disabled(settings.token.isEmpty)
                    Button("Clear") { settings.clearToken() }
                        .disabled(settings.token.isEmpty)
                }
                Text("The token is kept in ~/Library/Application Support/Fav/token (readable only by you) and is only sent as the X-Token header. Detect from share adopts host, port, TLS, token and certificate pin from <share>/.fav/server.json when the server publishes it; otherwise get the values from the server with sudo cat /etc/smbsearch/env. A certificate fingerprint pins the server and makes a private CA unnecessary — leave it empty to use the system trust store.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Paths") {
                TextField("Index root on server", text: $settings.serverRoot)
                TextField("Mounted path on this Mac", text: $settings.macRoot)
                TextField("SMB URL", text: $settings.shareURL)
            }

            Section("Local Mac index") {
                Toggle("Home folder (~)", isOn: $settings.localHome)
                Toggle("/Applications", isOn: $settings.localApplications)
                Toggle("Local external volumes (/Volumes/*)", isOn: $settings.localExternal)
                Toggle("Whole system disk (/)", isOn: $settings.localWholeDisk)
                Text("Local indexing is opt-in and runs while Fav is open. Heavy/system folders are skipped: ~/Library/Caches, ~/Library/Developer, ~/Library/Logs, .git, node_modules, .venv, Time Machine, /System, /private/var, temp folders; a whole-disk scan skips /Volumes. macOS may ask for permission to read Documents, Desktop and Downloads; protected locations need Full Disk Access in System Settings. Results merge with the share — use the Source column or local: / share: in the query to narrow.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Results") {
                TextField("Max results (0 = no limit)", value: $settings.limit, format: .number.grouping(.never))
                Text("Searches run against the local copy of the index, so results are shown as they are found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button(testing ? "Checking…" : "Test Connection") { detect() }
                    .disabled(testing)
                Text(testResult)
                    .font(.callout)
                    .foregroundStyle(testResult.hasPrefix("OK") ? .green : .secondary)
                    .lineLimit(2)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 720)
        .onChange(of: settings.host) { testResult = "" }
        .onChange(of: settings.port) { testResult = "" }
    }

    private func chooseShare() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.prompt = "Index This Share"
        if panel.runModal() == .OK, let url = panel.url {
            settings.sharePath = url.path
            detect()
        }
    }

    /// Reads host/share/path from the mounted volume, adopts the settings the
    /// server published on the share, then checks /health so the app never has
    /// to be told the token, the pin or /mnt/data.
    private func detect() {
        let info = settings.fillFromMount(settings.sharePath)
        let published = settings.adoptPublishedSettings()

        var parts: [String] = []
        if let name = info.name { parts.append("volume “\(name)”") }
        if let host = info.host { parts.append("server \(host)") }
        if let share = info.shareURL { parts.append(share) }
        mountInfo = parts.isEmpty
            ? "No mounted network volume at that path"
            : (parts + [published]).joined(separator: " · ")

        var candidates: [String] = []
        for candidate in [settings.host, info.host ?? ""] where !candidate.isEmpty {
            if !candidates.contains(candidate) { candidates.append(candidate) }
        }
        guard !candidates.isEmpty else {
            testResult = "No host configured"
            return
        }
        testing = true
        testResult = ""
        tryNext(candidates, index: 0, lastError: nil)
    }

    private func tryNext(_ hosts: [String], index: Int, lastError: String?) {
        guard index < hosts.count else {
            testing = false
            testResult = "Unreachable: \(lastError ?? "no response")"
            return
        }
        let host = hosts[index]
        guard let url = settings.healthURL(for: host) else {
            tryNext(hosts, index: index + 1, lastError: "invalid host \(host)")
            return
        }
        var request = URLRequest(url: url)
        // a server that stopped answering must not leave the buttons greyed
        // out for the session's 180 s request timeout
        request.timeoutInterval = 10
        settings.applyToken(to: &request)
        settings.session.dataTask(with: request) { data, _, error in
            if let data,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let entries = object["entries"] as? Int {
                let root = object["root"] as? String
                let polled = object["polled_dirs"] as? Int ?? 0
                DispatchQueue.main.async {
                    settings.host = host
                    if let root { settings.serverRoot = root }
                    testing = false
                    testResult = "OK · \(entries.formatted()) entries · \(polled) polled · root \(settings.serverRoot)"
                }
            } else {
                let message: String
                if let error = error as NSError?,
                   error.domain == NSURLErrorDomain,
                   error.code == NSURLErrorCancelled,
                   !settings.fingerprint.isEmpty {
                    message = "certificate does not match the pinned fingerprint"
                } else {
                    message = error?.localizedDescription ?? "no response"
                }
                DispatchQueue.main.async {
                    tryNext(hosts, index: index + 1, lastError: message)
                }
            }
        }.resume()
    }
}
