import Foundation

/// Cookies of one workspace + environment (JetBrains: the cookie jar, on by default;
/// `# @no-cookie-jar` stops a request's response from saving cookies).
///
/// Persisted as JSON at `fileURL` (Application Support — never inside the user's folder).
/// Session cookies are persisted too, like the JetBrains `http-client.cookies` file, and
/// can be removed with `clearSessionCookies()` / Clear All.
public final class CookieJar: @unchecked Sendable { // guarded by `lock`
    /// The JetBrains jar keeps up to 300 cookies.
    public static let defaultCapacity = 300

    public let fileURL: URL?
    public let capacity: Int
    private let lock = NSLock()
    private var store: [String: Cookie] = [:]
    private var dirty = false
    /// Called (on any thread) after the jar changed.
    public var onChange: (@Sendable () -> Void)?

    public init(fileURL: URL? = nil, capacity: Int = CookieJar.defaultCapacity) {
        self.fileURL = fileURL
        self.capacity = capacity
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let list = try? decoder.decode([Cookie].self, from: data) {
                for c in list { store[c.id] = c }
            }
        }
    }

    /// Every cookie, sorted by domain, path, name (expired ones are dropped first).
    public func all(now: Date = Date()) -> [Cookie] {
        lock.withLock {
            purgeExpired(now: now)
            return store.values.sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
        }
    }

    public var isEmpty: Bool { lock.withLock { store.isEmpty } }

    /// Cookies sent to `url`, in RFC 6265 §5.4 order (longer paths first, then older first).
    public func cookies(for url: URL, now: Date = Date()) -> [Cookie] {
        lock.withLock {
            purgeExpired(now: now)
            var matched = store.values.filter { $0.matches(url) }
            matched.sort { a, b in
                a.path.count != b.path.count ? a.path.count > b.path.count : a.creation < b.creation
            }
            for c in matched { store[c.id]?.lastAccess = now }
            return matched
        }
    }

    /// `Cookie` header value for `url` (nil when nothing matches).
    public func cookieHeader(for url: URL, now: Date = Date()) -> String? {
        let list = cookies(for: url, now: now)
        return list.isEmpty ? nil : list.map(\.pair).joined(separator: "; ")
    }

    /// Stores (or deletes, for past expiry dates) the cookies of `Set-Cookie` headers sent by `url`.
    @discardableResult
    public func store(setCookieHeaders headers: [String], from url: URL, now: Date = Date()) -> [SetCookieEntry] {
        var entries: [SetCookieEntry] = []
        for (i, raw) in headers.enumerated() {
            let r = SetCookieParser.parse(raw, url: url, now: now)
            entries.append(SetCookieEntry(id: i, raw: raw, cookie: r.cookie, maxAge: r.maxAge, rejection: r.rejection, url: url))
            if let c = r.cookie { insert(c, now: now) }
        }
        return entries
    }

    /// Adds or replaces a cookie (an expired one removes the stored cookie with the same id).
    public func insert(_ cookie: Cookie, now: Date = Date()) {
        lock.withLock {
            var c = cookie
            if let old = store[c.id] { c.creation = old.creation }
            if c.isExpired(at: now) {
                store.removeValue(forKey: c.id)
            } else {
                store[c.id] = c
                evictIfNeeded(now: now)
            }
            dirty = true
        }
        onChange?()
    }

    /// Replaces the cookie stored under `id` (editing in the Cookie Jar window).
    public func update(id: String, with cookie: Cookie) {
        lock.withLock {
            store.removeValue(forKey: id)
            store[cookie.id] = cookie
            dirty = true
        }
        onChange?()
    }

    public func remove(id: String) {
        lock.withLock { if store.removeValue(forKey: id) != nil { dirty = true } }
        onChange?()
    }

    public func removeAll() {
        lock.withLock { store.removeAll(); dirty = true }
        onChange?()
    }

    public func clearSessionCookies() {
        lock.withLock {
            let before = store.count
            store = store.filter { !$0.value.isSession }
            if store.count != before { dirty = true }
        }
        onChange?()
    }

    private func purgeExpired(now: Date) {
        let before = store.count
        store = store.filter { !$0.value.isExpired(at: now) }
        if store.count != before { dirty = true }
    }

    /// Over capacity: drop expired cookies, then the least recently used.
    private func evictIfNeeded(now: Date) {
        guard store.count > capacity else { return }
        purgeExpired(now: now)
        guard store.count > capacity else { return }
        let victims = store.values.sorted { $0.lastAccess < $1.lastAccess }.prefix(store.count - capacity)
        for v in victims { store.removeValue(forKey: v.id) }
    }

    /// Writes pending changes (no-op for in-memory jars).
    public func save() {
        let (list, needsSave): ([Cookie], Bool) = lock.withLock {
            defer { dirty = false }
            return (Array(store.values), dirty)
        }
        guard needsSave, let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(list.sorted { $0.id < $1.id }).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Teapot: could not save cookies: \(error)")
        }
    }

    // MARK: JetBrains `http-client.cookies`

    /// Contents in the JetBrains `http-client.cookies` format
    /// (`# domain path name value date`, tab separated, `-1` = never expires).
    public func jetBrainsText(now: Date = Date()) -> String {
        JetBrainsCookieFile.format(all(now: now))
    }

    /// Imports a JetBrains `http-client.cookies` file; returns the number of cookies added.
    @discardableResult
    public func importJetBrains(_ text: String, now: Date = Date()) -> Int {
        let list = JetBrainsCookieFile.parse(text, now: now)
        for c in list { insert(c, now: now) }
        return list.count
    }
}

/// The JetBrains HTTP Client cookie file (`.idea/httpRequests/http-client.cookies`):
///
/// ```
/// # domain	path	name	value	date
/// .example.com	/	userId	0x4d2	-1
/// ```
/// A leading dot marks a domain cookie (sent to subdomains); `-1` never expires.
public enum JetBrainsCookieFile {
    public static let header = "# domain\tpath\tname\tvalue\tdate"
    /// Expiry used for `-1` ("never expires").
    public static let never = Date(timeIntervalSince1970: 253_402_300_799) // 9999-12-31

    public static func parse(_ text: String, now: Date = Date()) -> [Cookie] {
        var out: [Cookie] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            var fields = t.components(separatedBy: "\t")
            if fields.count < 5 { fields = t.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
            guard fields.count >= 4 else { continue }
            var domain = fields[0].lowercased()
            let hostOnly = !domain.hasPrefix(".")
            if domain.hasPrefix(".") { domain.removeFirst() }
            let dateText = fields.count >= 5 ? fields[4...].joined(separator: " ").trimmingCharacters(in: .whitespaces) : "-1"
            let expires: Date?
            if dateText == "-1" || dateText.isEmpty {
                expires = never
            } else if let ms = Double(dateText) {
                expires = Date(timeIntervalSince1970: ms > 1e11 ? ms / 1000 : ms)
            } else {
                expires = CookieDate.parse(dateText) ?? ISO8601DateFormatter().date(from: dateText)
            }
            out.append(Cookie(name: fields[2], value: fields[3], domain: domain, hostOnly: hostOnly,
                              path: fields[1].isEmpty ? "/" : fields[1], expires: expires, creation: now))
        }
        return out
    }

    public static func format(_ cookies: [Cookie]) -> String {
        var lines = [header]
        for c in cookies {
            let date = c.expires.map { $0 >= never ? "-1" : CookieDate.format($0) } ?? "-1"
            lines.append([(c.hostOnly ? "" : ".") + c.domain, c.path, c.name, c.value, date].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// The jars of one workspace folder, one per environment (`No Environment` has its own).
public final class CookieJarStore: @unchecked Sendable { // guarded by `lock`
    public static let noEnvironmentKey = "_no-environment"
    /// `Application Support/Cookies/<folder>-<hash>/`; `nil` = in memory.
    public let directory: URL?
    private let lock = NSLock()
    private var jars: [String: CookieJar] = [:]

    public init(directory: URL?) {
        self.directory = directory
    }

    public func jar(for environment: String?) -> CookieJar {
        let key = environment ?? Self.noEnvironmentKey
        return lock.withLock {
            if let j = jars[key] { return j }
            let j = CookieJar(fileURL: directory?.appendingPathComponent(Self.fileName(for: key)))
            jars[key] = j
            return j
        }
    }

    public func saveAll() {
        for j in lock.withLock({ Array(jars.values) }) { j.save() }
    }

    static func fileName(for key: String) -> String {
        let safe = key.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "_" }
        return String(safe) + ".cookies.json"
    }
}
