import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isSigningIn = false
    @State private var signInError: String?
    @State private var cacheSize: Int64 = 0
    @State private var cfClientId = CloudflareAccess.credentials?.clientId ?? ""
    @State private var cfClientSecret = CloudflareAccess.credentials?.clientSecret ?? ""
    @State private var cfSaved = CloudflareAccess.credentials

    var body: some View {
        NavigationStack {
            Form {
                Section("Jellyfin server") {
                    if let session = model.session {
                        LabeledContent("Server", value: session.serverURL.absoluteString)
                        LabeledContent("User", value: session.userName)
                        Button("Sign out", role: .destructive) { model.signOut() }
                    } else {
                        TextField("Server URL", text: $server, prompt: Text("http://192.168.1.10:8096"))
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Username", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                        if let signInError {
                            Text(signInError).font(.footnote).foregroundStyle(.red)
                        }
                        Button {
                            Task { await signIn() }
                        } label: {
                            if isSigningIn { ProgressView() } else { Text("Sign in") }
                        }
                        .disabled(server.isEmpty || username.isEmpty || isSigningIn)
                    }
                }

                Section {
                    TextField("Client ID", text: $cfClientId, prompt: Text("….access"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                    SecureField("Client Secret", text: $cfClientSecret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                    if cfChanged {
                        Button(cfClientId.isEmpty && cfClientSecret.isEmpty ? "Remove token" : "Save token") {
                            model.setCloudflareToken(clientId: cfClientId, clientSecret: cfClientSecret)
                            cfSaved = CloudflareAccess.credentials
                            cfClientId = cfSaved?.clientId ?? ""
                            cfClientSecret = cfSaved?.clientSecret ?? ""
                        }
                        .disabled(cfClientId.isEmpty != cfClientSecret.isEmpty)
                    } else if cfSaved != nil {
                        Button("Remove token", role: .destructive) {
                            model.setCloudflareToken(clientId: "", clientSecret: "")
                            cfSaved = nil
                            cfClientId = ""
                            cfClientSecret = ""
                        }
                    }
                } header: {
                    Text("Cloudflare Access (optional)")
                } footer: {
                    Text(cfSaved == nil
                         ? "Only for a server reached through a Cloudflare Tunnel protected by Cloudflare Access. Paste the service token's Client ID and Client Secret; they're kept in the Keychain and sent with every request to the server."
                         : "Service token on. It's sent with every request to the server, so Cloudflare lets the app through without a VPN.")
                }

                if model.session != nil {
                    Section {
                        NavigationLink {
                            FolderPickerView(parent: nil)
                        } label: {
                            LabeledContent("Folder", value: model.folder?.name ?? "Choose…")
                        }
                    } header: {
                        Text("Music folder")
                    } footer: {
                        Text("Every song inside this folder, including subfolders, is shown and played.")
                    }
                }

                Section {
                    Toggle("Auto-play on launch", isOn: $model.autoPlay)
                    Toggle("Shuffle", isOn: $model.shuffle)
                    Toggle("Play saved songs only", isOn: $model.offlineOnly)
                    Picker("Download ahead", selection: $model.bufferAheadSeconds) {
                        Text("30 seconds").tag(30.0)
                        Text("1 minute").tag(60.0)
                        Text("2 minutes").tag(120.0)
                        Text("5 minutes").tag(300.0)
                        Text("Whole song").tag(0.0)
                    }
                    Toggle("Download next song", isOn: $model.prefetchNext)
                } header: {
                    Text("Playback")
                } footer: {
                    Text("With auto-play on, music starts as soon as the app opens. Play saved songs only is for when there's no network for a long time: the list shows just the songs saved on this iPhone, and the server isn't contacted. Download ahead sets how much of the playing song is fetched past the current spot; the rest comes in as it plays. Download next song saves the following song in advance so it starts instantly.")
                }

                Section {
                    Toggle("Save played songs on device", isOn: $model.cacheAudio)
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Keep up to", value: Self.limitLabel(model.cacheLimitGB))
                        // No `step:` here: since iOS 26 a stepped Slider draws a tick mark per step,
                        // and 101 ticks show up as a dashed second line under the track.
                        // Whole gigabytes are kept by rounding in the binding instead.
                        Slider(value: Binding(
                            get: { model.cacheLimitGB },
                            set: { model.cacheLimitGB = $0.rounded() }
                        ), in: 0...100) {
                            Text("Keep up to")
                        } minimumValueLabel: {
                            Text("0")
                        } maximumValueLabel: {
                            Text("100 GB")
                        } onEditingChanged: { editing in
                            // Trim only once the slider is let go, not while dragging past small values.
                            guard !editing else { return }
                            model.trimCache()
                            cacheSize = model.cacheSize()
                        }
                    }
                    DownloadAllRows(sync: model.sync)
                    LabeledContent("Used", value: ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file))
                    Button("Clear cache", role: .destructive) {
                        model.clearCache()
                        cacheSize = model.cacheSize()
                    }
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Covers and songs played to the end are kept on this iPhone so they load instantly and play offline. Once the limit is reached, the songs played longest ago are removed first. Download all saves every song in the folder one by one, ignores the limit, and checks the server for new songs every few minutes. It runs while the app is open or playing; iOS pauses it soon after the app goes to the background with nothing playing.")
                }

                Section {
                    LabeledContent("Version", value: Self.appVersion)
                    NavigationLink("Cover log") { CoverLogView() }
                } footer: {
                    Text("The cover log records how each song's cover was loaded and sent to the lock screen and car. It stays on this iPhone unless you copy or share it.")
                }
            }
            .onAppear { cacheSize = model.cacheSize() }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            if server.isEmpty { server = model.lastServer }
        }
    }

    /// The fields differ from what's saved.
    private var cfChanged: Bool {
        cfClientId.trimmingCharacters(in: .whitespacesAndNewlines) != (cfSaved?.clientId ?? "")
            || cfClientSecret.trimmingCharacters(in: .whitespacesAndNewlines) != (cfSaved?.clientSecret ?? "")
    }

    private static func limitLabel(_ gb: Double) -> String {
        gb <= 0 ? "Nothing" : gb < 1 ? "\(Int(gb * 1000)) MB" : "\(Int(gb.rounded())) GB"
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private func signIn() async {
        isSigningIn = true
        signInError = nil
        defer { isSigningIn = false }
        do {
            try await model.signIn(server: server, username: username, password: password)
            password = ""
        } catch {
            signInError = error.localizedDescription
        }
    }
}


/// Shows the on-device cover log, newest at the bottom, with copy, share and clear.
struct CoverLogView: View {
    @State private var text = DiagLog.shared.text

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? "Nothing logged yet. Play a song first." : text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                Color.clear.frame(height: 1).id("end")
            }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
        .navigationTitle("Cover log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Copy") { UIPasteboard.general.string = text }
                ShareLink(item: text) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
                Button("Clear", role: .destructive) {
                    DiagLog.shared.clear()
                    text = ""
                }
            }
        }
    }
}


/// The "Download all" switch with its progress: overall bar, "8 of 67 · 12% · 312 MB", and the current song.
struct DownloadAllRows: View {
    @ObservedObject var sync: LibrarySync

    var body: some View {
        Toggle("Download all", isOn: $sync.enabled)
        if sync.enabled {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: sync.fraction)
                Text(summary)
                    .font(.subheadline.monospacedDigit())
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var summary: String {
        let percent = Int((sync.fraction * 100).rounded(.down))
        let bytes = sync.savedBytes + (sync.currentName == nil ? 0 : sync.currentBytes)
        return "\(sync.done) of \(sync.total) · \(percent)% · \(Self.size(bytes))"
    }

    private var detail: String? {
        let skipped = sync.skipped > 0 ? " \(sync.skipped) can't be saved (format not playable offline)." : ""
        switch sync.status {
        case .off: return nil
        case .checking: return "Checking the server folder…"
        case .downloading:
            guard let name = sync.currentName else { return nil }
            return "\(name): \(Int(sync.currentFraction * 100))% (\(Self.size(sync.currentBytes)))"
        case .waiting(let message), .paused(let message): return message + "." + skipped
        case .complete: return "All songs are saved. Watching for new ones." + skipped
        }
    }
}
