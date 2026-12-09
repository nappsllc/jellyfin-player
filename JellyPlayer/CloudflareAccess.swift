import Foundation
import Security

/// Optional Cloudflare Access service token, for a Jellyfin server published through a Cloudflare Tunnel
/// and protected by an Access application. When set, every request to the server (API calls, audio
/// streams, downloads and covers) carries `CF-Access-Client-Id` and `CF-Access-Client-Secret`, so
/// Cloudflare lets the app through without a VPN or a browser login.
///
/// Both values live in the Keychain. `headers` is safe to read from any thread.
enum CloudflareAccess {
    struct Credentials: Codable, Equatable {
        var clientId: String
        var clientSecret: String
    }

    private static let service = "pw.napps.JellyPlayer.cloudflareAccess"
    private static let account = "default"
    private static let lock = NSLock()
    /// nil until read from the Keychain; `.some(nil)` once known to be empty.
    nonisolated(unsafe) private static var cached: Credentials?? = nil

    /// The saved token, or nil when none is set.
    static var credentials: Credentials? {
        lock.withLock {
            if let cached { return cached }
            let (loaded, definitive) = load()
            // Before the first unlock after a restart the Keychain can't be read yet: try again next time.
            if definitive { cached = .some(loaded) }
            return loaded
        }
    }

    static var isEnabled: Bool { credentials != nil }

    /// The two headers Cloudflare Access checks, or none when no token is saved.
    static var headers: [String: String] {
        guard let c = credentials else { return [:] }
        return ["CF-Access-Client-Id": c.clientId, "CF-Access-Client-Secret": c.clientSecret]
    }

    /// Adds the token headers to a request.
    static func apply(to request: inout URLRequest) {
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
    }

    /// Saves the token; blank values remove it.
    static func save(clientId: String, clientSecret: String) {
        let id = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !secret.isEmpty else { return clear() }
        let credentials = Credentials(clientId: id, clientSecret: secret)
        lock.withLock {
            SecItemDelete(baseQuery as CFDictionary)
            if let data = try? JSONEncoder().encode(credentials) {
                var query = baseQuery
                query[kSecValueData as String] = data
                // Readable after first unlock, so playback started from the lock screen or a car still works.
                query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                SecItemAdd(query as CFDictionary, nil)
            }
            cached = .some(credentials)
        }
    }

    static func clear() {
        lock.withLock {
            SecItemDelete(baseQuery as CFDictionary)
            cached = .some(nil)
        }
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func load() -> (Credentials?, definitive: Bool) {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (nil, status == errSecItemNotFound)
        }
        return (try? JSONDecoder().decode(Credentials.self, from: data), true)
    }
}
