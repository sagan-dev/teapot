import Foundation
import Security

/// Where secret values (Keychain-backed variables, OAuth tokens) live.
/// The app uses `KeychainSecretStore`; unit tests use `InMemorySecretStore`.
public protocol SecretStore: Sendable {
    func read(account: String) throws -> String?
    /// Creates or replaces the item. `synchronizable` = iCloud Keychain.
    func write(_ value: String, account: String, synchronizable: Bool) throws
    func delete(account: String) throws
}

public enum SecretStoreError: Error, Equatable, CustomStringConvertible {
    case keychain(OSStatus, String)

    public var description: String {
        switch self {
        case .keychain(let status, let action):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain \(action) failed: \(message)"
        }
    }
}

/// Process-local store (tests, previews).
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: (value: String, sync: Bool)] = [:]

    public init(_ initial: [String: String] = [:]) {
        items = initial.mapValues { ($0, false) }
    }

    public func read(account: String) throws -> String? { lock.withLock { items[account]?.value } }
    public func write(_ value: String, account: String, synchronizable: Bool) throws {
        lock.withLock { items[account] = (value, synchronizable) }
    }
    public func delete(account: String) throws { _ = lock.withLock { items.removeValue(forKey: account) } }

    public var accounts: [String] { lock.withLock { items.keys.sorted() } }
    public func isSynchronizable(_ account: String) -> Bool { lock.withLock { items[account]?.sync ?? false } }
}

/// `kSecClassGenericPassword` items under one service (`dev.sagan.teapot` in the app).
///
/// iCloud Keychain (`synchronizable`) items need the data protection keychain, which in
/// turn needs a signed app with a keychain access group. Local items go to the default
/// keychain, so ad-hoc signed development builds work too.
public struct KeychainSecretStore: SecretStore {
    public static let appService = "dev.sagan.teapot"
    public let service: String

    public init(service: String = KeychainSecretStore.appService) {
        self.service = service
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func read(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            return (out as? Data).map { String(decoding: $0, as: UTF8.self) }
        case errSecItemNotFound:
            return nil
        default:
            throw SecretStoreError.keychain(status, "read")
        }
    }

    public func write(_ value: String, account: String, synchronizable: Bool) throws {
        try delete(account: account)
        var query = baseQuery(account: account)
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrLabel as String] = "418 Teapot — \(account)"
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue
            query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue
        }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status, "write") }
    }

    public func delete(account: String) throws {
        var query = baseQuery(account: account)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychain(status, "delete")
        }
    }
}
