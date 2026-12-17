import Foundation

/// The environment files that apply to one `.http` file: its own directory's
/// `http-client(.private).env.json`, then each parent directory up to the opened folder.
///
/// The rule follows the JetBrains HTTP Client ("For File" environments): an environment is taken
/// from the **nearest** directory whose public or private file defines it, and from that directory
/// only. Its public and private files are merged as in a single folder (private wins). Variables
/// are not merged across directories: a `dev` environment in `api/` hides `root`'s `dev` entirely.
/// `$shared` belongs to the directory the environment comes from. With no environment selected,
/// it comes from the nearest directory that has an env file.
public struct EnvironmentChain: Sendable {
    /// Nearest first; the last one is the opened folder. Directories without env files are kept
    /// (they have empty stores), so `stores[0]` is always the file's own directory.
    public var stores: [EnvironmentStore]

    public init(stores: [EnvironmentStore]) { self.stores = stores }

    /// Every environment of the chain, nearest directory first, each name once.
    public var environmentNames: [String] {
        var seen = Set<String>()
        return stores.flatMap(\.environmentNames).filter { seen.insert($0).inserted }
    }

    /// Index of the store `env` is read from: the nearest store that defines it. If no store
    /// defines it (or `env` is nil), the nearest store that has any env file.
    public func storeIndex(for env: String?) -> Int? {
        if let env, let i = stores.firstIndex(where: { $0.environmentNames.contains(env) }) { return i }
        return stores.firstIndex { !$0.documents.isEmpty }
    }

    /// The store `env` is read from (an empty store when the chain has no env files).
    public func store(for env: String?) -> EnvironmentStore {
        storeIndex(for: env).map { stores[$0] } ?? EnvironmentStore(directory: stores.first?.directory)
    }

    /// Where a new variable of `env` is written. The answer is the store `env` comes from, else
    /// the nearest store with an env file. Only when the whole chain has no env file is it the
    /// file's own directory, where the files are created.
    public func editTargetIndex(for env: String?) -> Int {
        storeIndex(for: env) ?? 0
    }

    public func variables(for env: String?, secrets: SecretStore) -> [String: String] {
        store(for: env).variables(for: env, secrets: secrets)
    }

    public func definitions(for env: String?, secrets: SecretStore) -> [EnvironmentStore.Definition] {
        store(for: env).definitions(for: env, secrets: secrets)
    }

    public func secretValues(for env: String?, secrets: SecretStore) -> [String] {
        store(for: env).secretValues(for: env, secrets: secrets)
    }

    /// Every environment of the chain resolved by the rule above.
    public func environmentSet(secrets: SecretStore) -> EnvironmentSet {
        var envs: [String: [String: String]] = [:]
        for name in environmentNames { envs[name] = variables(for: name, secrets: secrets) }
        return EnvironmentSet(environments: envs, shared: variables(for: nil, secrets: secrets))
    }

    public func authConfigurations(for env: String?) -> [(id: String, json: OrderedJSON)] {
        store(for: env).authConfigurations(for: env)
    }
}

/// The env files of every directory of an opened folder, loaded on first use and kept until
/// they change on disk (`changedDirectories()`), so switching files does not rescan anything.
public struct EnvironmentScopes: Sendable {
    public let root: URL
    /// Relative directory ("" = root, "api/v2") → its store.
    private var stores: [String: EnvironmentStore] = [:]
    /// Relative directory → modification dates of its two env files when it was loaded.
    private var stamps: [String: [Date?]] = [:]
    public private(set) var errors: [String: String] = [:]

    public init(root: URL) { self.root = root }

    /// The opened folder's Keychain id (`.teapot/workspace.json`). Subfolders use `<id>/<path>`.
    public var rootID: String { stores[""]?.workspaceID ?? "" }

    /// Relative directories from `fileURL`'s directory up to the root ("" last). Files outside
    /// the opened folder get the root only.
    public func chainDirectories(for fileURL: URL?) -> [String] {
        guard let fileURL, let rel = FolderPath.relative(fileURL, to: root) else { return [""] }
        var parts = rel.split(separator: "/").map(String.init)
        parts.removeLast()
        var out: [String] = []
        while !parts.isEmpty {
            out.append(parts.joined(separator: "/"))
            parts.removeLast()
        }
        out.append("")
        return out
    }

    public func url(of relativeDirectory: String) -> URL {
        relativeDirectory.isEmpty ? root : root.appendingPathComponent(relativeDirectory, isDirectory: true)
    }

    /// Loads (once) and returns the chain for `fileURL` (nil = the root, e.g. OpenAPI operations).
    public mutating func chain(for fileURL: URL?) -> EnvironmentChain {
        EnvironmentChain(stores: chainDirectories(for: fileURL).map { store(at: $0) })
    }

    public mutating func store(at relativeDirectory: String) -> EnvironmentStore {
        if let s = stores[relativeDirectory] { return s }
        if relativeDirectory != "", stores[""] == nil { _ = store(at: "") }
        let dir = url(of: relativeDirectory)
        var store: EnvironmentStore
        do {
            store = try EnvironmentStore.load(from: dir)
            errors[relativeDirectory] = nil
        } catch {
            store = EnvironmentStore(directory: dir)
            errors[relativeDirectory] = String(describing: error)
        }
        if !relativeDirectory.isEmpty { store.useSubfolderID(of: rootID, path: relativeDirectory) }
        stores[relativeDirectory] = store
        stamps[relativeDirectory] = Self.stamps(in: dir)
        return store
    }

    /// Replaces a store after an edit (the caller saved it).
    public mutating func update(_ store: EnvironmentStore, at relativeDirectory: String) {
        stores[relativeDirectory] = store
        stamps[relativeDirectory] = Self.stamps(in: url(of: relativeDirectory))
    }

    /// Saves an edited store and keeps it. The opened folder's Keychain id is written too when a
    /// subfolder gets its first Keychain reference, since its items are named after that id.
    public mutating func save(_ store: EnvironmentStore) throws {
        var store = store
        try store.save()
        let dir = relativeDirectory(of: store)
        if store.isSubfolder, store.hasSecretReferences {
            var root = self.store(at: "")
            try root.persistWorkspaceID()
            stores[""] = root
        }
        update(store, at: dir)
    }

    /// The relative directory of a store's `directory`.
    public func relativeDirectory(of store: EnvironmentStore) -> String {
        guard let dir = store.directory else { return "" }
        return FolderPath.relative(dir.appendingPathComponent("x"), to: root).map {
            String($0.dropLast(2))
        } ?? ""
    }

    /// Loaded directories whose env files changed on disk since they were read; they are dropped
    /// from the cache and reloaded on next use.
    public mutating func changedDirectories() -> [String] {
        let changed = stamps.compactMap { dir, old in Self.stamps(in: url(of: dir)) != old ? dir : nil }
        for dir in changed {
            stores[dir] = nil
            stamps[dir] = nil
            errors[dir] = nil
        }
        // A subfolder's Keychain id derives from the root's.
        if changed.contains("") {
            for dir in stores.keys where !dir.isEmpty { stores[dir] = nil; stamps[dir] = nil }
        }
        return changed
    }

    public mutating func invalidateAll() {
        stores = [:]
        stamps = [:]
        errors = [:]
    }

    /// Every loaded store (Variables migration helpers, demo secrets).
    public var loadedStores: [EnvironmentStore] { stores.keys.sorted().compactMap { stores[$0] } }

    private static func stamps(in directory: URL) -> [Date?] {
        [EnvironmentSet.publicFileName, EnvironmentSet.privateFileName].map { name in
            (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path))?[.modificationDate] as? Date
        }
    }
}

extension EnvironmentStore {
    /// Subfolder stores share the opened folder's Keychain namespace: `<root id>/<path>`, so
    /// `api/dev/token` and `dev/token` of the root are different items. Their id is never written
    /// to the subfolder (the root's `.teapot/workspace.json` holds it).
    mutating func useSubfolderID(of rootID: String, path: String) {
        workspaceID = "\(rootID)/\(path)"
        isSubfolder = true
    }
}
