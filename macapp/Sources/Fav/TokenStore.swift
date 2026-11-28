import Foundation

/// The server token, in a 0600 file under Application Support.
///
/// A keychain item would be tidier, but this app is ad-hoc signed: every
/// rebuild is a new code identity, and the security framework binds the item to
/// it, so each new build gets an access prompt - which launchd answers with
/// "deny", silently losing the token. A file readable only by the user has the
/// same exposure to a local process, and never asks anything.
enum TokenStore {
    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fav", isDirectory: true)
    }

    private static var fileURL: URL { directory.appendingPathComponent("token") }

    static func read() -> String? {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    static func write(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return true
        }
        guard let data = trimmed.data(using: .utf8) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            favLog("token: cannot write \(fileURL.path): \(error.localizedDescription)")
            return false
        }
    }

    /// A token left in the preferences of a build that predates the file store.
    static func migrateLegacy(account: String, defaults: UserDefaults) -> String? {
        guard let legacy = defaults.string(forKey: account), !legacy.isEmpty,
              write(legacy)
        else { return nil }
        defaults.removeObject(forKey: account)
        return legacy
    }
}
