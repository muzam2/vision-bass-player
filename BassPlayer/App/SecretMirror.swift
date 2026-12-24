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
    private static var cachedURL: URL?
    private static var cache: [String: Data]?

    private static func resolveFileURL() -> URL? {
        if let cachedURL { return cachedURL }
        guard var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BassPlayer", isDirectory: true) else { return nil }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? dir.setResourceValues(rv)
        } catch {
            DiagLog.log("secret mirror dir creation failed: \(error.localizedDescription)", "app")
            return nil
        }
        let url = dir.appendingPathComponent("secrets.plist")
        cachedURL = url
        return url
    }

    /// Loads and caches all mirrored secrets. Returns `nil` if an existing file could not be read
    /// or decoded, so callers refuse to overwrite it and wipe unrelated secrets.
    private static func loadAll() -> [String: Data]? {
        if let cache { return cache }
        guard let url = resolveFileURL() else { return nil }
        if !FileManager.default.fileExists(atPath: url.path) {
            cache = [:]
            return [:]
        }
        do {
            let data = try Data(contentsOf: url)
            let dict = try PropertyListDecoder().decode([String: Data].self, from: data)
            cache = dict
            return dict
        } catch {
            DiagLog.log("secret mirror read failed (preserving existing file): \(error.localizedDescription)", "app")
            return nil
        }
    }

    @discardableResult
    private static func writeAll(_ dict: [String: Data]) -> Bool {
        guard var url = resolveFileURL(), let data = try? PropertyListEncoder().encode(dict) else { return false }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? url.setResourceValues(rv)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            DiagLog.log("secret mirror write failed: \(error.localizedDescription)", "app")
            return false
        }
    }

    static func get(_ key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return loadAll()?[key]
    }

    static func set(_ value: Data, for key: String) {
        lock.lock(); defer { lock.unlock() }
        guard var all = loadAll() else { return }
        guard all[key] != value else { return }
        all[key] = value
        if writeAll(all) {
            cache = all
        }
    }

    static func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        guard var all = loadAll() else { return }
        guard all.removeValue(forKey: key) != nil else { return }
        if writeAll(all) {
            cache = all
        }
    }
}
