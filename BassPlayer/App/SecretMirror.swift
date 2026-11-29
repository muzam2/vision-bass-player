import Foundation

/// A copy of what the app keeps in the Keychain (PS5 pairing, NAS passwords, debrid key), in a
/// protected file inside the app's own container.
///
/// Why: which Keychain items an app can read depends on how it was signed. SideStore drops the
/// `keychain-access-groups` entitlement the unsigned build doesn't declare, so a SideStore
/// install of the same app (same container) could not see what an iloader install had saved —
/// the PS5 pairing "vanished" (2026-11-29). The container survives either signer, so every
/// Keychain write is mirrored here and reads fall back to it; a read that finds the Keychain
/// copy also fills the mirror, which migrates existing installs on first launch.
enum SecretMirror {
    private static let lock = NSLock()

    private static var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BassPlayer", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("secrets.plist")
    }

    private static func readAll() -> [String: Data] {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let dict = try? PropertyListDecoder().decode([String: Data].self, from: data) else { return [:] }
        return dict
    }

    private static func writeAll(_ dict: [String: Data]) {
        guard let url = fileURL, let data = try? PropertyListEncoder().encode(dict) else { return }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            DiagLog.log("secret mirror write failed: \(error.localizedDescription)", "app")
        }
    }

    static func get(_ key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return readAll()[key]
    }

    static func set(_ value: Data, for key: String) {
        lock.lock(); defer { lock.unlock() }
        var all = readAll()
        guard all[key] != value else { return }
        all[key] = value
        writeAll(all)
    }

    static func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        var all = readAll()
        guard all.removeValue(forKey: key) != nil else { return }
        writeAll(all)
    }
}
