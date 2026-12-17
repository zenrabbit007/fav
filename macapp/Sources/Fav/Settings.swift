import Foundation

struct MountDescription {
    let path: String
    let host: String?
    let shareURL: String?
    let name: String?
    let isNetworkVolume: Bool
}

final class Settings: ObservableObject {
    static let shared = Settings()

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let host = "host"
        static let port = "port"
        static let serverRoot = "serverRoot"
        static let macRoot = "macRoot"
        static let shareURL = "shareURL"
        static let sharePath = "sharePath"
        static let token = "token"
        static let limit = "limit"
        static let limitIsUnlimited = "limitIsUnlimited"
        static let useTLS = "useTLS"
        static let fingerprint = "fingerprint"
        static let localHome = "localHome"
        static let localApplications = "localApplications"
        static let localExternal = "localExternal"
        static let localWholeDisk = "localWholeDisk"
    }

    @Published var host: String { didSet { defaults.set(host, forKey: Keys.host) } }
    @Published var port: Int { didSet { defaults.set(port, forKey: Keys.port) } }
    @Published var serverRoot: String { didSet { defaults.set(serverRoot, forKey: Keys.serverRoot) } }
    @Published var macRoot: String { didSet { defaults.set(macRoot, forKey: Keys.macRoot) } }
    @Published var shareURL: String { didSet { defaults.set(shareURL, forKey: Keys.shareURL) } }
    @Published var sharePath: String { didSet { defaults.set(sharePath, forKey: Keys.sharePath) } }
    @Published var token: String {
        didSet {
            // an empty field must not erase the stored secret: clearToken() does
            guard !token.isEmpty else { return }
            TokenStore.write(token)
        }
    }
    @Published var localHome: Bool { didSet { defaults.set(localHome, forKey: Keys.localHome) } }
    @Published var localApplications: Bool {
        didSet { defaults.set(localApplications, forKey: Keys.localApplications) }
    }
    @Published var localExternal: Bool { didSet { defaults.set(localExternal, forKey: Keys.localExternal) } }
    @Published var localWholeDisk: Bool {
        didSet { defaults.set(localWholeDisk, forKey: Keys.localWholeDisk) }
    }
    @Published var limit: Int { didSet { defaults.set(limit, forKey: Keys.limit) } }
    @Published var useTLS: Bool { didSet { defaults.set(useTLS, forKey: Keys.useTLS) } }
    @Published var fingerprint: String {
        didSet {
            defaults.set(fingerprint, forKey: Keys.fingerprint)
            session.fingerprint = fingerprint
        }
    }

    private init() {
        host = defaults.string(forKey: Keys.host) ?? ""
        port = defaults.object(forKey: Keys.port) as? Int ?? 8737
        serverRoot = defaults.string(forKey: Keys.serverRoot) ?? "/mnt/data"
        macRoot = defaults.string(forKey: Keys.macRoot) ?? "/Volumes/data"
        shareURL = defaults.string(forKey: Keys.shareURL) ?? "smb://user@fileserver/data"
        sharePath = defaults.string(forKey: Keys.sharePath) ?? Settings.defaultSharePath()
        useTLS = defaults.object(forKey: Keys.useTLS) as? Bool ?? true
        let pinned = defaults.string(forKey: Keys.fingerprint) ?? ""
        fingerprint = pinned
        token = Settings.loadToken()
        localHome = defaults.bool(forKey: Keys.localHome)
        localApplications = defaults.bool(forKey: Keys.localApplications)
        localExternal = defaults.bool(forKey: Keys.localExternal)
        localWholeDisk = defaults.bool(forKey: Keys.localWholeDisk)
        limit = defaults.object(forKey: Keys.limit) as? Int ?? 0
        if !defaults.bool(forKey: Keys.limitIsUnlimited) {
            // the replica searches locally, so the old 200-row cap is obsolete
            limit = 0
            defaults.set(true, forKey: Keys.limitIsUnlimited)
            defaults.set(0, forKey: Keys.limit)
        }
        session.fingerprint = pinned
    }

    /// The token lives in a 0600 file; a plaintext preference from an older
    /// build is lifted into it once.
    private static func loadToken() -> String {
        let defaults = UserDefaults.standard
        if let stored = TokenStore.read() {
            defaults.removeObject(forKey: Keys.token)
            return stored
        }
        return TokenStore.migrateLegacy(account: Keys.token, defaults: defaults) ?? ""
    }

    static func defaultSharePath() -> String {
        let candidates = ["/Volumes/data"]
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? "/Volumes/data"
    }

    /// What macOS knows about a mounted volume, including the URL it was mounted from.
    static func describe(_ path: String) -> MountDescription {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.volumeURLForRemountingKey, .volumeIsLocalKey, .volumeNameKey]
        let values = try? url.resourceValues(forKeys: keys)
        let remount = values?.volumeURLForRemounting
        return MountDescription(
            path: path,
            host: remount?.host,
            shareURL: remount?.absoluteString,
            name: values?.volumeName,
            isNetworkVolume: remount != nil && values?.volumeIsLocal == false
        )
    }

    /// Fill the share fields from the mounted volume (host only when still empty).
    @discardableResult
    func fillFromMount(_ path: String) -> MountDescription {
        let info = Settings.describe(path)
        if !path.isEmpty {
            sharePath = path
            macRoot = path
        }
        if let share = info.shareURL {
            shareURL = share
        }
        return info
    }

    /// Adopt what the server published on the share, and say what happened so
    /// the Settings caption can show it.
    @discardableResult
    func adoptPublishedSettings() -> String {
        switch PublishedServer.read(share: sharePath) {
        case .found(let published):
            published.adopt(by: self)
            return published.summary
        case .unavailable(let note):
            return note
        }
    }

    // MARK: - URLs

    /// One session for every request, so the certificate pin applies everywhere.
    lazy var session = PinnedSession(fingerprint: fingerprint)

    var scheme: String { useTLS ? "https" : "http" }

    var baseURL: URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        return components.url
    }

    func url(path: String, query: [URLQueryItem] = []) -> URL? {
        guard !host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }

    func searchURL(for query: String) -> URL? {
        url(path: "/search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit > 0 ? limit : 200)),
        ])
    }

    func healthURL() -> URL? { healthURL(for: host) }

    func healthURL(for host: String) -> URL? {
        guard !host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = "/health"
        return components.url
    }

    func clearToken() {
        TokenStore.write("")
        token = ""
    }

    func applyToken(to request: inout URLRequest) {
        if !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Token")
        }
    }

    /// Map an index path (`/mnt/data/x`) to an smb:// URL for when the share is not mounted.
    func smbURL(forServerPath path: String) -> URL? {
        let base = shareURL.hasSuffix("/") ? String(shareURL.dropLast()) : shareURL
        var root = serverRoot
        if root.hasSuffix("/") { root = String(root.dropLast()) }
        guard !root.isEmpty, path.hasPrefix(root) else { return URL(string: base) }
        return URL(string: base + path.dropFirst(root.count))
    }
}

/// The copy of the server settings that `install.sh` publishes on the share,
/// so a Mac that can mount the share needs nothing typed by hand.
///
/// `host` is absent on purpose: the name in the mount table is the one that
/// just worked, while the server's own hostname may be unreachable from here.
struct PublishedServer {
    let host: String?
    let port: Int?
    let useTLS: Bool?
    let fingerprint: String?
    let token: String?
    let serverRoot: String?

    /// Either the parsed file or the reason there is none: a missing file, a
    /// denied network volume and a broken file must not all look like silence.
    enum Lookup {
        case found(PublishedServer)
        case unavailable(String)
    }

    static func read(share: String) -> Lookup {
        guard !share.isEmpty else { return .unavailable("no mount point set") }
        let url = URL(fileURLWithPath: share)
            .appendingPathComponent(".fav")
            .appendingPathComponent("server.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .unavailable("no .fav/server.json on the share")
        }
        do {
            let data = try Data(contentsOf: url)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .unavailable(".fav/server.json is not a JSON object")
            }
            return .found(PublishedServer(
                host: object["host"] as? String,
                port: object["port"] as? Int,
                useTLS: object["tls"] as? Bool,
                fingerprint: object["pin"] as? String,
                token: object["token"] as? String,
                serverRoot: object["root"] as? String
            ))
        } catch {
            return .unavailable("cannot read .fav/server.json: \(error.localizedDescription)")
        }
    }

    /// Anything missing from the file keeps the value already configured.
    func adopt(by settings: Settings) {
        if let host, !host.isEmpty { settings.host = host }
        if let port { settings.port = port }
        if let useTLS { settings.useTLS = useTLS }
        if let fingerprint, !fingerprint.isEmpty { settings.fingerprint = fingerprint }
        if let token, !token.isEmpty { settings.token = token }
        if let serverRoot, !serverRoot.isEmpty { settings.serverRoot = serverRoot }
    }

    var summary: String {
        var parts = ["settings from share"]
        if let port { parts.append("port \(port)") }
        if token?.isEmpty == false { parts.append("token") }
        if let fingerprint, !fingerprint.isEmpty {
            parts.append("pin \(fingerprint.prefix(8))…")
        }
        return parts.joined(separator: " · ")
    }
}
