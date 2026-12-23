import CryptoKit
import Foundation
import Security

enum PhishingSeverity: Int, Comparable, Sendable, Equatable {
    case none = 0
    case info = 1
    case warn = 2
    case danger = 3

    static func < (lhs: PhishingSeverity, rhs: PhishingSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum PhishingSignalKind: String, Sendable, Equatable, Hashable {
    case spoofedSafeLinkWrapper
    case lookalikeDomain
    case brandInOtherDomain
    case rawIPHost
    case urlUserinfo
    case nonStandardPort
    case linkShortener
    case openRedirect
    case plainHTTP
    case credentialLureOnNewDomain
    case firstVisit
    case riskyTLD
    case newlyRegisteredDomain
}

struct PhishingSignal: Equatable, Sendable {
    let kind: PhishingSignalKind
    let severity: PhishingSeverity
    let reason: String
}

struct PhishingAssessment: Equatable, Sendable {
    let signals: [PhishingSignal]
    let registrableDomain: String?

    init(signals: [PhishingSignal], registrableDomain: String? = nil) {
        self.signals = signals.sorted { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            return lhs.reason < rhs.reason
        }
        self.registrableDomain = registrableDomain
    }

    var level: PhishingSeverity {
        signals.first?.severity ?? .none
    }

    var hasFirstVisit: Bool {
        signals.contains { $0.kind == .firstVisit }
    }

    var bannerReasons: [String] {
        signals.filter { $0.severity >= .warn }.map(\.reason)
    }

    var infoChipText: String? {
        let infoSignals = signals.filter { $0.severity == .info }
        guard !infoSignals.isEmpty else { return nil }
        var parts: [String] = []
        if infoSignals.contains(where: { $0.kind == .firstVisit }) {
            parts.append("first visit")
        }
        for signal in infoSignals where signal.kind != .firstVisit {
            parts.append(signal.reason)
        }
        return parts.joined(separator: " · ")
    }

    var allReasonsTooltip: String? {
        guard !signals.isEmpty else { return nil }
        return signals.map(\.reason).joined(separator: "\n")
    }

    func merging(_ extra: [PhishingSignal]) -> PhishingAssessment {
        guard !extra.isEmpty else { return self }
        var combined = signals
        for signal in extra {
            if !combined.contains(where: { $0.kind == signal.kind && $0.reason == signal.reason }) {
                combined.append(signal)
            }
        }
        return PhishingAssessment(signals: combined, registrableDomain: registrableDomain)
    }

    static let clean = PhishingAssessment(signals: [], registrableDomain: nil)
}

// MARK: - Settings

final class PhishingGuardSettings: @unchecked Sendable {
    static let enabledKey = "phishingGuard.enabled"
    static let checkDomainAgeOnlineKey = "phishingGuard.checkDomainAgeOnline"
    static let domainHashSaltKey = "phishingGuard.domainHashSalt"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cachedSalt: Data?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get {
            guard defaults.object(forKey: Self.enabledKey) != nil else { return true }
            return defaults.bool(forKey: Self.enabledKey)
        }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
        }
    }

    var checkDomainAgeOnline: Bool {
        get {
            defaults.bool(forKey: Self.checkDomainAgeOnlineKey)
        }
        set {
            defaults.set(newValue, forKey: Self.checkDomainAgeOnlineKey)
        }
    }

    func domainHashSalt() -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let cachedSalt { return cachedSalt }
        if let stored = defaults.data(forKey: Self.domainHashSaltKey), stored.count >= 16 {
            cachedSalt = stored
            return stored
        }
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 32, ptr.baseAddress!)
        }
        if status != errSecSuccess {
            var fallback = Data()
            for _ in 0..<4 {
                var value = UInt64.random(in: .min ... .max)
                withUnsafeBytes(of: &value) { fallback.append(contentsOf: $0) }
            }
            bytes = fallback
        }
        defaults.set(bytes, forKey: Self.domainHashSaltKey)
        cachedSalt = bytes
        return bytes
    }

    func saltedHash(forRegistrableDomain domain: String) -> String {
        let normalized = domain.lowercased()
        let salt = domainHashSalt()
        var hasher = SHA256()
        hasher.update(data: salt)
        hasher.update(data: Data([0x3A])) // ":"
        hasher.update(data: Data(normalized.utf8))
        let digest = hasher.finalize()
        return Self.hexString(digest)
    }

    private static let hexAlphabet = Array("0123456789abcdef".utf8)

    private static func hexString(_ digest: SHA256Digest) -> String {
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hexAlphabet[Int(byte >> 4)])
            out.append(hexAlphabet[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Application Support Paths

enum PhishingGuardStorage {
    static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("BrowserChooser", isDirectory: true)
    }
}

// MARK: - Seen Domain Store (Salted SHA-256 Only)

final class SeenDomainStore: @unchecked Sendable {
    private struct DiskPayload: Codable {
        let version: Int
        let hashes: [String]
    }

    private let fileURL: URL
    private let settings: PhishingGuardSettings
    private let fileManager: FileManager
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "dk.lvc.browserchooser.seen-domain-store", qos: .utility)
    private var loaded = false
    private var hashes: Set<String> = []

    init(
        fileURL: URL = PhishingGuardStorage.defaultDirectoryURL().appendingPathComponent("seen-domains.json"),
        settings: PhishingGuardSettings = PhishingGuardSettings(),
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.settings = settings
        self.fileManager = fileManager
    }

    func warmUp() {
        lock.lock()
        ensureLoadedLocked()
        lock.unlock()
        _ = settings.domainHashSalt()
    }

    func contains(registrableDomain: String) -> Bool {
        let normalized = registrableDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let hash = settings.saltedHash(forRegistrableDomain: normalized)
        lock.lock()
        ensureLoadedLocked()
        let found = hashes.contains(hash)
        lock.unlock()
        return found
    }

    @discardableResult
    func record(registrableDomain: String) -> Bool {
        let normalized = registrableDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let hash = settings.saltedHash(forRegistrableDomain: normalized)
        let snapshot: [String]
        lock.lock()
        ensureLoadedLocked()
        guard hashes.insert(hash).inserted else {
            lock.unlock()
            return false
        }
        snapshot = hashes.sorted()
        lock.unlock()
        persistAsync(hashes: snapshot)
        return true
    }

    func flushPendingWrites() {
        ioQueue.sync {}
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data) else {
            return
        }
        hashes = Set(payload.hashes)
    }

    private func persistAsync(hashes: [String]) {
        ioQueue.async { [self] in
            let dir = fileURL.deletingLastPathComponent()
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload = DiskPayload(version: 1, hashes: hashes)
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}

// MARK: - Optional RDAP Domain Age Checker (OFF by default)

struct RDAPFetchResponse: Sendable {
    let statusCode: Int
    let data: Data
}

final class DomainAgeChecker: @unchecked Sendable {
    typealias Fetcher = @Sendable (URL, TimeInterval) async throws -> RDAPFetchResponse

    struct CacheEntry: Codable, Equatable, Sendable {
        let registrationTimestamp: Double?
        let checkedAt: Double
        let isNegative: Bool?

        init(registrationTimestamp: Double?, checkedAt: Double, isNegative: Bool? = nil) {
            self.registrationTimestamp = registrationTimestamp
            self.checkedAt = checkedAt
            self.isNegative = isNegative
        }
    }

    private struct CachePayload: Codable {
        let version: Int
        let entries: [String: CacheEntry]
    }

    static let timeoutSeconds: TimeInterval = 1.5
    static let cacheTTLSeconds: TimeInterval = 7 * 24 * 60 * 60
    static let negativeCacheTTLSeconds: TimeInterval = 24 * 60 * 60
    static let youngDomainThresholdDays: Int = 30

    private static let excludedRDAPSuffixes: [String] = [
        ".local", ".internal", ".lan", ".home", ".corp", ".intranet",
        ".arpa", ".ts.net", ".localdomain", ".example", ".invalid", ".test"
    ]

    private let settings: PhishingGuardSettings
    private let cacheURL: URL
    private let fileManager: FileManager
    private let fetcher: Fetcher
    private let nowProvider: @Sendable () -> Date
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "dk.lvc.browserchooser.rdap-cache", qos: .utility)
    private var loaded = false
    private var cache: [String: CacheEntry] = [:]

    init(
        settings: PhishingGuardSettings = PhishingGuardSettings(),
        cacheURL: URL = PhishingGuardStorage.defaultDirectoryURL().appendingPathComponent("rdap-cache.json"),
        fileManager: FileManager = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        fetcher: @escaping Fetcher = DomainAgeChecker.liveFetch
    ) {
        self.settings = settings
        self.cacheURL = cacheURL
        self.fileManager = fileManager
        self.nowProvider = nowProvider
        self.fetcher = fetcher
    }

    static func liveFetch(url: URL, timeout: TimeInterval) async throws -> RDAPFetchResponse {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/rdap+json, application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return RDAPFetchResponse(statusCode: status, data: data)
    }

    static func rdapURL(forRegistrableDomain domain: String) -> URL? {
        let normalized = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleaned = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        guard !cleaned.isEmpty,
              cleaned.contains("."),
              !cleaned.contains("/"),
              !cleaned.contains("?"),
              !cleaned.contains("#"),
              !cleaned.contains(":"),
              !cleaned.contains("@"),
              !PhishingGuard.isIPAddress(cleaned),
              !PhishingGuard.isLocalOrPrivateHost(cleaned),
              !excludedRDAPSuffixes.contains(where: { cleaned.hasSuffix($0) }),
              !PhishingGuard.shared.isProtectedOrOfficialDomain(cleaned),
              let validHost = RuleRouting.normalizedHost(cleaned) else {
            return nil
        }
        return URL(string: "https://rdap.org/domain/\(validHost)")
    }

    /// Checks only an unseen public registrable domain via RDAP when the online setting is enabled.
    /// Returns nil when disabled, known/seen, protected/private/reserved, older than 30 days, or on timeout/error.
    func check(registrableDomain: String, isUnseen: Bool = true) async -> PhishingSignal? {
        guard settings.isEnabled && settings.checkDomainAgeOnline && isUnseen else {
            return nil
        }
        guard let lookupURL = Self.rdapURL(forRegistrableDomain: registrableDomain) else {
            return nil
        }
        let normalizedDomain = lookupURL.lastPathComponent.lowercased()
        let cacheKey = settings.saltedHash(forRegistrableDomain: normalizedDomain)
        let now = nowProvider()

        if let cached = cachedEntry(for: cacheKey, now: now) {
            return Self.signal(fromRegistrationTimestamp: cached.registrationTimestamp, now: now)
        }

        do {
            let response = try await fetcher(lookupURL, Self.timeoutSeconds)
            guard (200...299).contains(response.statusCode) else {
                let negativeEntry = CacheEntry(
                    registrationTimestamp: nil,
                    checkedAt: now.timeIntervalSince1970,
                    isNegative: true
                )
                storeCacheEntry(negativeEntry, for: cacheKey, now: now)
                return nil
            }
            let registrationDate = Self.parseRegistrationDate(from: response.data)
            let entry = CacheEntry(
                registrationTimestamp: registrationDate?.timeIntervalSince1970,
                checkedAt: now.timeIntervalSince1970,
                isNegative: false
            )
            storeCacheEntry(entry, for: cacheKey, now: now)
            return Self.signal(fromRegistrationTimestamp: entry.registrationTimestamp, now: now)
        } catch {
            return nil
        }
    }

    func flushPendingWrites() {
        ioQueue.sync {}
    }

    static func parseRegistrationDate(from data: Data) -> Date? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = object["events"] as? [[String: Any]] else {
            return nil
        }
        for event in events {
            guard let action = (event["eventAction"] as? String)?.lowercased(),
                  action == "registration",
                  let dateString = event["eventDate"] as? String else {
                continue
            }
            if let date = parseISO8601(dateString) {
                return date
            }
        }
        return nil
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }

    private static func signal(fromRegistrationTimestamp timestamp: Double?, now: Date) -> PhishingSignal? {
        guard let timestamp else { return nil }
        let ageSeconds = now.timeIntervalSince1970 - timestamp
        guard ageSeconds >= -86400 else { return nil }
        let ageDays = max(0, Int(ageSeconds / 86400.0))
        guard ageDays < youngDomainThresholdDays else { return nil }
        let reason: String
        if ageDays == 0 {
            reason = "Domain registered today"
        } else if ageDays == 1 {
            reason = "Domain registered 1 day ago"
        } else {
            reason = "Domain registered \(ageDays) days ago"
        }
        return PhishingSignal(kind: .newlyRegisteredDomain, severity: .warn, reason: reason)
    }

    private static func ttl(for entry: CacheEntry) -> TimeInterval {
        (entry.isNegative == true) ? negativeCacheTTLSeconds : cacheTTLSeconds
    }

    private func cachedEntry(for key: String, now: Date) -> CacheEntry? {
        lock.lock()
        ensureLoadedLocked()
        let entry = cache[key]
        lock.unlock()
        guard let entry, now.timeIntervalSince1970 - entry.checkedAt < Self.ttl(for: entry) else {
            return nil
        }
        return entry
    }

    private func storeCacheEntry(_ entry: CacheEntry, for key: String, now: Date) {
        let snapshot: [String: CacheEntry]
        let nowTimestamp = now.timeIntervalSince1970
        lock.lock()
        ensureLoadedLocked()
        cache = cache.filter { nowTimestamp - $0.value.checkedAt < Self.ttl(for: $0.value) }
        cache[key] = entry
        snapshot = cache
        lock.unlock()
        persistAsync(entries: snapshot)
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: cacheURL),
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data) else {
            return
        }
        cache = payload.entries
    }

    private func persistAsync(entries: [String: CacheEntry]) {
        ioQueue.async { [self] in
            let dir = cacheURL.deletingLastPathComponent()
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload = CachePayload(version: 1, entries: entries)
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: cacheURL, options: .atomic)
            }
        }
    }
}

// MARK: - RFC 3492 Punycode Decoder

enum PunycodeDecoder {
    private static let base = 36
    private static let tMin = 1
    private static let tMax = 26
    private static let skew = 38
    private static let damp = 700
    private static let initialBias = 72
    private static let initialN: UInt32 = 128

    static func decodeLabel(_ label: String) -> String? {
        let lower = label.lowercased()
        guard lower.hasPrefix("xn--") else { return nil }
        let input = Array(lower.dropFirst(4).utf8)
        guard !input.isEmpty else { return nil }

        var output: [UInt32] = []
        var idx = 0
        if let delim = input.lastIndex(of: 45) { // '-'
            for i in 0..<delim {
                let b = input[i]
                guard b < 128 else { return nil }
                output.append(UInt32(b))
            }
            idx = delim + 1
        }

        var n = initialN
        var i = 0
        var bias = initialBias

        while idx < input.count {
            let oldI = i
            var w = 1
            var k = base
            while true {
                guard idx < input.count else { return nil }
                let digit = decodeDigit(input[idx])
                guard digit >= 0 else { return nil }
                idx += 1
                if digit > (Int.max - i) / w { return nil }
                i += digit * w
                let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                if digit < t { break }
                if w > Int.max / (base - t) { return nil }
                w *= (base - t)
                k += base
            }
            let outCount = output.count + 1
            bias = adapt(delta: i - oldI, numPoints: outCount, firstTime: oldI == 0)
            let deltaN = i / outCount
            if deltaN > Int(UInt32.max - n) { return nil }
            n += UInt32(deltaN)
            i %= outCount
            guard UnicodeScalar(n) != nil else { return nil }
            output.insert(n, at: i)
            i += 1
        }

        var result = ""
        result.unicodeScalars.reserveCapacity(output.count)
        for code in output {
            guard let scalar = UnicodeScalar(code) else { return nil }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    private static func decodeDigit(_ byte: UInt8) -> Int {
        if byte >= 97 && byte <= 122 { return Int(byte - 97) }       // a-z -> 0..25
        if byte >= 48 && byte <= 57 { return Int(byte - 48) + 26 }   // 0-9 -> 26..35
        return -1
    }

    private static func adapt(delta: Int, numPoints: Int, firstTime: Bool) -> Int {
        var d = firstTime ? delta / damp : delta / 2
        d += d / numPoints
        var k = 0
        while d > ((base - tMin) * tMax) / 2 {
            d /= (base - tMin)
            k += base
        }
        return k + (((base - tMin + 1) * d) / (d + skew))
    }
}

// MARK: - Phishing Guard Engine

final class PhishingGuard: @unchecked Sendable {
    static let shared = PhishingGuard()

    // Personal and client domains live here in one easy-to-edit list.
    static let personalAndClientDomains: [String] = [
        "lvc.dk",
        "joejuice.com",
        "heatharmony.dk",
        "padelyard.dk",
        "rave-yoga.com",
        "lumifone.com"
    ]

    static let commonTargetDomains: [String] = [
        "microsoft.com",
        "office.com",
        "live.com",
        "outlook.com",
        "google.com",
        "apple.com",
        "icloud.com",
        "paypal.com",
        "mitid.dk",
        "nemlog-in.dk",
        "skat.dk",
        "e-boks.dk",
        "danskebank.dk",
        "nordea.dk",
        "mobilepay.dk",
        "shopify.com",
        "facebook.com",
        "instagram.com",
        "linkedin.com",
        "github.com",
        "cloudflare.com",
        "1password.com",
        "borger.dk",
        "sundhed.dk",
        "minlaege.dk",
        "flysas.com",
        "proton.me",
        "mastercard.com",
        "visa.com",
        "nets.eu",
        "sebkort.com"
    ]

    static let shortenerDomains: Set<String> = [
        "goo.gl", "bit.ly", "t.co", "tinyurl.com", "ow.ly",
        "is.gd", "buff.ly", "rebrand.ly", "cutt.ly", "lnkd.in"
    ]

    static let riskyTLDs: Set<String> = [
        "zip", "mov", "top", "xyz", "click", "link", "country",
        "gq", "tk", "ml", "cf", "ga", "support", "rest", "cam"
    ]

    static let credentialLureWords: Set<String> = [
        "login", "signin", "verify", "account", "security", "password",
        "mfa", "2fa", "wallet", "invoice", "payroll", "payslip",
        "loen", "loenseddel", "faktura", "betaling", "sikkerhed",
        "adgangskode", "konto", "løn", "lønseddel"
    ]

    private static let microsoftOfficialDomains: Set<String> = [
        "microsoft.com", "microsoft365.com", "microsoft.dk", "microsoftonline.com",
        "office.com", "office365.com", "live.com", "live.net", "outlook.com",
        "sharepoint.com", "onedrive.com", "azure.com", "static.microsoft",
        "cloud.microsoft", "msftauth.net", "msauth.net", "office.net",
        "bing.com", "msn.com", "visualstudio.com", "dynamics.com",
        "powerbi.com", "powerapps.com", "skype.com", "xbox.com"
    ]

    // Multi-tenant / public hosting roots that must never be globally allow-listed.
    private static let publicHostingDomains: Set<String> = [
        "windows.net",
        "googleapis.com",
        "googleusercontent.com",
        "myshopify.com",
        "onmicrosoft.com",
        "github.io"
    ]

    private static let publicHostingHosts: Set<String> = [
        "sites.google.com"
    ]

    // Multi-tenant SaaS hosts where the owner's personal/client brands legitimately appear as tenants.
    private static let trustedTenantDomains: Set<String> = [
        "sharepoint.com",
        "onmicrosoft.com",
        "myshopify.com",
        "atlassian.net",
        "slack.com",
        "zendesk.com",
        "notion.so",
        "notion.site",
        "linear.app",
        "okta.com",
        "auth0.com",
        "figma.com",
        "hubspot.com",
        "sentry.io",
        "vercel.app",
        "pages.dev",
        "yogo.dk"
    ]

    // Shared platforms where exact non-lure brand subdomains (e.g. microsoft.github.io, apple.stackexchange.com) are common.
    private static let sharedSubdomainPlatformDomains: Set<String> = [
        "github.io",
        "stackexchange.com",
        "readthedocs.io",
        "gitbook.io",
        "statuspage.io",
        "netlify.app",
        "vercel.app",
        "pages.dev",
        "medium.com",
        "substack.com",
        "wordpress.com",
        "gitlab.io"
    ]

    // Well-known unrelated domains within edit distance 1 on the same TLD of a protected brand.
    private static let legitimateNearCollisions: Set<String> = [
        "cloud.com",
        "pcloud.com",
        "apply.com",
        "ample.com",
        "burger.dk",
        "flysaa.com"
    ]

    private static let genericShortBrands: Set<String> = [
        "lvc", "live", "office", "skat", "visa", "nets"
    ]

    // Dictionary-ish Danish words that must require an exact label or hyphen boundary rather than arbitrary substrings.
    private static let noSubstringBrands: Set<String> = [
        "borger", "sundhed"
    ]

    private static let redirectParamNames: Set<String> = [
        "url", "u", "q", "target", "dest", "destination",
        "redir", "redirect", "next", "goto", "continue", "r", "link"
    ]

    private static let oauthRedirectParamNames: Set<String> = [
        "redirect_uri", "relaystate", "post_logout_redirect_uri"
    ]

    private static let nonHostFileExtensions: Set<String> = [
        "html", "htm", "php", "asp", "aspx", "jsp", "pdf", "png", "jpg",
        "jpeg", "gif", "webp", "svg", "ico", "css", "js", "mjs", "ts",
        "json", "xml", "txt", "csv", "doc", "docx", "xls", "xlsx", "ppt"
    ]

    private enum BrandLabelMatchKind {
        case homoglyph
        case exact
        case hyphenJoined
        case substring
    }

    private struct ProtectedEntry: Sendable {
        let domain: String
        let sld: String
        let sldNoHyphen: String
        let tld: String
        let sldBytes: [UInt8]
        let sldChars: [Character]
        let skeleton: String
        let skeletonBytes: [UInt8]
        let skeletonChars: [Character]
        let skeletonNoHyphen: String
        let skeletonNoHyphenBytes: [UInt8]
        let skeletonNoHyphenChars: [Character]
        let aliases: [String]
        let aliasSkeletons: [String]
        let allowedDomains: Set<String>
        let isPersonalOrClient: Bool
        let isGenericShort: Bool
        let allowSubstringMatch: Bool
    }

    private let entries: [ProtectedEntry]
    private let allAllowedDomains: Set<String>
    private let hintHostDomains: Set<String>

    init(
        personalDomains: [String] = PhishingGuard.personalAndClientDomains,
        commonDomains: [String] = PhishingGuard.commonTargetDomains,
        profileHints: [ProfileHint] = ProfileHints.defaultHints
    ) {
        let personalSet = Set(personalDomains.map { $0.lowercased() })
        let combined = personalDomains + commonDomains
        var seenDomains = Set<String>()
        var builtEntries: [ProtectedEntry] = []
        var allowedUnion = Set<String>()

        for raw in combined {
            let domain = raw.lowercased()
            guard seenDomains.insert(domain).inserted else { continue }
            let parts = domain.split(separator: ".", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let sld = String(parts[0])
            let sldNoHyphen = sld.replacingOccurrences(of: "-", with: "")
            let tld = String(parts[1])
            let skeleton = Self.confusableSkeleton(sld)
            let noHyphen = skeleton.replacingOccurrences(of: "-", with: "")
            let allowed = Self.allowedDomains(for: domain)
            let aliases = Self.brandAliases(for: domain)
            let aliasSkeletons = aliases.map { Self.confusableSkeleton($0) }
            let isGeneric = Self.genericShortBrands.contains(sld)
            let allowSubstring = !isGeneric && !Self.noSubstringBrands.contains(sld) && (sld.count >= 6 || sld == "mitid")

            allowedUnion.formUnion(allowed)
            builtEntries.append(ProtectedEntry(
                domain: domain,
                sld: sld,
                sldNoHyphen: sldNoHyphen,
                tld: tld,
                sldBytes: Array(sld.utf8),
                sldChars: Array(sld),
                skeleton: skeleton,
                skeletonBytes: Array(skeleton.utf8),
                skeletonChars: Array(skeleton),
                skeletonNoHyphen: noHyphen,
                skeletonNoHyphenBytes: Array(noHyphen.utf8),
                skeletonNoHyphenChars: Array(noHyphen),
                aliases: aliases,
                aliasSkeletons: aliasSkeletons,
                allowedDomains: allowed,
                isPersonalOrClient: personalSet.contains(domain),
                isGenericShort: isGeneric,
                allowSubstringMatch: allowSubstring
            ))
        }

        self.entries = builtEntries
        self.allAllowedDomains = allowedUnion

        var hintDomains = Set<String>()
        for hint in profileHints {
            for host in hint.hosts {
                let reg = URLDisplayFormatter.splitHost(host.lowercased()).registrableDomain.lowercased()
                if !reg.isEmpty { hintDomains.insert(reg) }
            }
        }
        self.hintHostDomains = hintDomains
    }

    func isProtectedOrOfficialDomain(_ registrableDomain: String) -> Bool {
        let normalized = registrableDomain.lowercased()
        return allAllowedDomains.contains(normalized) || Self.publicHostingDomains.contains(normalized)
    }

    // MARK: - Public Evaluation

    func evaluate(
        url: URL,
        resolvedDestination: RoutingDestination? = nil,
        rules: [RoutingRule] = [],
        seenStore: SeenDomainStore? = nil,
        isEnabled: Bool = true
    ) -> PhishingAssessment {
        guard isEnabled else { return .clean }
        guard !url.isFileURL else { return .clean }

        let safeLink = resolvedDestination ?? SafeLinkRouting.destination(for: url)
        var targetURL: URL = safeLink?.url ?? url
        var isWrappedSafeLink = safeLink?.isSafeLink ?? false

        if safeLink == nil {
            switch SafeLinkRouting.inspect(for: url, maxHops: 2) {
            case .notSafeLink:
                break
            case .unwrapped(let inspectedURL):
                targetURL = inspectedURL
                isWrappedSafeLink = true
            case .nonWebScheme(let innerScheme):
                return PhishingAssessment(signals: [
                    PhishingSignal(
                        kind: .spoofedSafeLinkWrapper,
                        severity: .danger,
                        reason: "Safe Links target uses non-web scheme (\(innerScheme):)"
                    )
                ])
            case .unreadable:
                return PhishingAssessment(signals: [
                    PhishingSignal(
                        kind: .spoofedSafeLinkWrapper,
                        severity: .warn,
                        reason: "Safe Links destination could not be read"
                    )
                ])
            }
        }

        guard let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .clean
        }

        var signals: [PhishingSignal] = []

        // Check if an outer URL pretends to be a Safe Links wrapper on a non-Microsoft host.
        if !isWrappedSafeLink, let outerHost = url.host?.lowercased(), isSpoofedSafeLinkWrapper(url: url, lowercasedHost: outerHost) {
            signals.append(PhishingSignal(
                kind: .spoofedSafeLinkWrapper,
                severity: .danger,
                reason: "Fake Safe Links wrapper"
            ))
        }

        let rawHost = targetURL.host(percentEncoded: false) ?? targetURL.host ?? ""
        let trimmedHost = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let lowerHost = trimmedHost.lowercased()

        // Local/private dev servers are the user's own, so plain http, ports and IPs there are expected.
        if Self.isLocalOrPrivateHost(lowerHost) {
            return .clean
        }

        let hostParts = URLDisplayFormatter.splitHost(lowerHost)
        let registrableDomain = hostParts.registrableDomain.lowercased()
        let isIP = Self.isIPAddress(lowerHost)
        let isPublicHosting = Self.publicHostingDomains.contains(registrableDomain) || Self.publicHostingHosts.contains(lowerHost)
        let hasExactHostRule = !isIP && rules.contains { $0.enabled && $0.kind == .host && $0.host == lowerHost }
        let isKnownDomain = !isIP && isDomainKnown(
            registrableDomain: registrableDomain,
            isPublicHosting: isPublicHosting,
            rules: rules,
            seenStore: seenStore
        )

        // Signal 3a: Raw IP host
        if isIP {
            signals.append(PhishingSignal(
                kind: .rawIPHost,
                severity: .warn,
                reason: "Uses raw IP address"
            ))
        }

        // Signal 3b: user@host userinfo (containing a dot disguises a domain -> danger; otherwise warn)
        if targetURL.user != nil || targetURL.password != nil || url.user != nil || url.password != nil {
            let userHasDot = (targetURL.user?.contains(".") == true)
                || (targetURL.password?.contains(".") == true)
                || (url.user?.contains(".") == true)
                || (url.password?.contains(".") == true)
            signals.append(PhishingSignal(
                kind: .urlUserinfo,
                severity: userHasDot ? .danger : .warn,
                reason: userHasDot ? "URL disguises host with user@host" : "URL contains user@host credentials"
            ))
        }

        // Signal 3c: Non-standard port
        if let port = targetURL.port {
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefault {
                signals.append(PhishingSignal(
                    kind: .nonStandardPort,
                    severity: .warn,
                    reason: "Non-standard port :\(port)"
                ))
            }
        }

        // Signal 5: Plain HTTP
        if scheme == "http" {
            signals.append(PhishingSignal(
                kind: .plainHTTP,
                severity: .warn,
                reason: "Unencrypted HTTP link"
            ))
        }

        let pathLower = (targetURL.path(percentEncoded: false)).lowercased()

        // Signals 1 & 2: Lookalike and brand-in-other-domain (skip raw IPs)
        if !isIP && !lowerHost.isEmpty {
            let domainSignals = evaluateDomainImpersonation(
                lowerHost: lowerHost,
                hostParts: hostParts,
                registrableDomain: registrableDomain,
                pathLower: pathLower,
                isKnownDomain: isKnownDomain,
                hasExactHostRule: hasExactHostRule
            )
            signals.append(contentsOf: domainSignals)
        }

        // Signal 4a: Link shortener
        if !isIP && Self.shortenerDomains.contains(registrableDomain) {
            signals.append(PhishingSignal(
                kind: .linkShortener,
                severity: .warn,
                reason: "Link shortener hides destination"
            ))
        }

        // Signal 4b: Redirect query targets (impersonation on embedded target + generic open-redirect amber)
        let redirectSignals = evaluateRedirectTargets(
            in: targetURL,
            lowerHost: lowerHost,
            pathLower: pathLower,
            outerRegistrableDomain: registrableDomain,
            isKnownDomain: isKnownDomain
        )
        for sig in redirectSignals where !signals.contains(where: { $0.kind == sig.kind && $0.reason == sig.reason }) {
            signals.append(sig)
        }

        // Signal 6: Credential-lure words in host or path combined with unseen domain (or public hosting)
        if (!isKnownDomain && !allAllowedDomains.contains(registrableDomain)) || isPublicHosting {
            if let matchedLure = firstCredentialLureWord(host: lowerHost, path: pathLower) {
                signals.append(PhishingSignal(
                    kind: .credentialLureOnNewDomain,
                    severity: .warn,
                    reason: "Login/account lure (\(matchedLure)) on unseen domain"
                ))
            }
        }

        // Signal 7: First time this registrable domain is seen
        if !isIP && !registrableDomain.isEmpty && registrableDomain.contains(".") && !isKnownDomain {
            signals.append(PhishingSignal(
                kind: .firstVisit,
                severity: .info,
                reason: "First visit to this domain"
            ))
        }

        // Signal 8: Risky / cheap TLDs
        if !isIP, let tld = registrableDomain.split(separator: ".").last.map(String.init),
           Self.riskyTLDs.contains(tld) {
            signals.append(PhishingSignal(
                kind: .riskyTLD,
                severity: .info,
                reason: ".\(tld) domain"
            ))
        }

        let cleanRegistrable = (!isIP && registrableDomain.contains(".")) ? registrableDomain : nil
        return PhishingAssessment(signals: signals, registrableDomain: cleanRegistrable)
    }

    func evaluate(mailto: MailtoLink, isEnabled: Bool = true) -> PhishingAssessment {
        guard isEnabled else { return .clean }
        let allRecipients = mailto.to + mailto.cc + mailto.bcc
        var seenDomains = Set<String>()
        var signals: [PhishingSignal] = []

        for address in allRecipients {
            guard let atIndex = address.lastIndex(of: "@") else { continue }
            let rawDomain = String(address[address.index(after: atIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let domain = rawDomain.hasSuffix(".") ? String(rawDomain.dropLast()) : rawDomain
            guard !domain.isEmpty, seenDomains.insert(domain).inserted else { continue }

            let parts = URLDisplayFormatter.splitHost(domain)
            let registrable = parts.registrableDomain.lowercased()
            let domainSignals = evaluateDomainImpersonation(
                lowerHost: domain,
                hostParts: parts,
                registrableDomain: registrable,
                pathLower: "",
                isKnownDomain: allAllowedDomains.contains(registrable),
                hasExactHostRule: false
            )
            for sig in domainSignals where !signals.contains(where: { $0.kind == sig.kind && $0.reason == sig.reason }) {
                signals.append(sig)
            }
        }
        return PhishingAssessment(signals: signals, registrableDomain: nil)
    }

    // MARK: - Signals 1 & 2

    private func evaluateDomainImpersonation(
        lowerHost: String,
        hostParts: HostDisplayParts,
        registrableDomain: String,
        pathLower: String,
        isKnownDomain: Bool,
        hasExactHostRule: Bool
    ) -> [PhishingSignal] {
        var signals: [PhishingSignal] = []
        var flaggedLookalikeBrands = Set<String>()

        let labels = lowerHost.split(separator: ".").map(String.init)
        var hasPunycode = false
        var decodedLabels: [String] = []
        decodedLabels.reserveCapacity(labels.count)

        for label in labels {
            if label.hasPrefix("xn--") {
                hasPunycode = true
                decodedLabels.append(PunycodeDecoder.decodeLabel(label) ?? label)
            } else {
                decodedLabels.append(label)
            }
        }

        let decodedHost = decodedLabels.joined(separator: ".")
        let hasNonASCII = decodedHost.utf8.contains { $0 >= 128 }
        let mixedScripts = hasNonASCII && decodedLabels.contains { Self.hasMixedScripts($0) }
        let hasUnicodeConfusable = hasNonASCII && decodedLabels.contains { Self.containsUnicodeConfusable($0) }

        // Extract SLD and TLD from registrable domain (and decoded registrable domain if IDN)
        let regLabels = registrableDomain.split(separator: ".").map(String.init)
        let rawSLD = regLabels.first ?? registrableDomain
        let tld = regLabels.count >= 2 ? regLabels.dropFirst().joined(separator: ".") : ""
        let isRiskyTLD = Self.riskyTLDs.contains(tld) || (tld.split(separator: ".").last.map { Self.riskyTLDs.contains(String($0)) } ?? false)
        let decodedSLD = rawSLD.hasPrefix("xn--") ? (PunycodeDecoder.decodeLabel(rawSLD) ?? rawSLD) : rawSLD
        let decodedSLDNoHyphen = decodedSLD.replacingOccurrences(of: "-", with: "")
        let sldSkeleton = Self.confusableSkeleton(decodedSLD)
        let sldSkeletonNoHyphen = sldSkeleton.replacingOccurrences(of: "-", with: "")
        let sldIsASCII = decodedSLD.utf8.allSatisfy { $0 < 128 } && sldSkeleton.utf8.allSatisfy { $0 < 128 }
        let sldBytes = sldIsASCII ? Array(decodedSLD.utf8) : []
        let sldSkeletonBytes = sldIsASCII ? Array(sldSkeleton.utf8) : []
        let sldSkeletonNoHyphenBytes = sldIsASCII ? Array(sldSkeletonNoHyphen.utf8) : []
        let sldChars = sldIsASCII ? [] : Array(decodedSLD)
        let sldSkeletonChars = sldIsASCII ? [] : Array(sldSkeleton)
        let sldSkeletonNoHyphenChars = sldIsASCII ? [] : Array(sldSkeletonNoHyphen)
        let sldHyphenTokens = decodedSLD.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)

        let isPublicHostingDomain = Self.publicHostingDomains.contains(registrableDomain)
        let isPublicHostingHost = Self.publicHostingHosts.contains(lowerHost)
        let isPublicHosting = isPublicHostingDomain || isPublicHostingHost

        // Check Signal 1: Lookalike of a protected domain
        var matchedIDNBrand: String?
        if !Self.legitimateNearCollisions.contains(registrableDomain) && !isPublicHostingDomain {
            for entry in entries {
                if entry.allowedDomains.contains(registrableDomain) { continue }

                // (a) Exact or homoglyph skeleton match on SLD (or hyphen-stripped / alias skeleton)
                let matchedPrimarySkeleton = (sldSkeleton == entry.skeleton || sldSkeletonNoHyphen == entry.skeletonNoHyphen)
                let matchedAliasIndex = matchedPrimarySkeleton ? nil : entry.aliasSkeletons.firstIndex(of: sldSkeleton)
                if matchedPrimarySkeleton || matchedAliasIndex != nil {
                    let isHomoglyph: Bool
                    if matchedPrimarySkeleton {
                        isHomoglyph = decodedSLD != entry.sld && decodedSLDNoHyphen != entry.sldNoHyphen
                    } else if let idx = matchedAliasIndex {
                        isHomoglyph = decodedSLD != entry.aliases[idx]
                    } else {
                        isHomoglyph = false
                    }
                    if isHomoglyph || !entry.isGenericShort || tld == entry.tld || isRiskyTLD {
                        let isSameBrandDifferentNonRiskyTLD = !isHomoglyph && !isRiskyTLD && !hasPunycode && !hasNonASCII
                        let severity: PhishingSeverity = isSameBrandDifferentNonRiskyTLD ? .warn : .danger
                        let reason: String
                        if hasPunycode || hasNonASCII {
                            reason = "IDN lookalike of \(entry.domain)"
                        } else if isSameBrandDifferentNonRiskyTLD {
                            reason = "Different TLD for \(entry.domain)"
                        } else {
                            reason = "Lookalike of \(entry.domain)"
                        }
                        signals.append(PhishingSignal(kind: .lookalikeDomain, severity: severity, reason: reason))
                        flaggedLookalikeBrands.insert(entry.domain)
                        if hasPunycode || hasNonASCII { matchedIDNBrand = entry.domain }
                        break
                    }
                }

                // (b) Edit distance against protected SLD (both raw and skeleton)
                if let maxDist = maxEditDistance(for: entry, candidateTLD: tld, isRiskyTLD: isRiskyTLD) {
                    let bestDist: Int
                    if sldIsASCII {
                        let rawDist = Self.damerauLevenshtein(sldBytes, entry.sldBytes, maxDistance: maxDist)
                        let skelDist = Self.damerauLevenshtein(sldSkeletonBytes, entry.skeletonBytes, maxDistance: maxDist)
                        let noHyphenDist = entry.sld.contains("-")
                            ? Self.damerauLevenshtein(sldSkeletonNoHyphenBytes, entry.skeletonNoHyphenBytes, maxDistance: maxDist)
                            : maxDist + 1
                        bestDist = min(rawDist, min(skelDist, noHyphenDist))
                    } else {
                        let rawDist = Self.damerauLevenshtein(sldChars, entry.sldChars, maxDistance: maxDist)
                        let skelDist = Self.damerauLevenshtein(sldSkeletonChars, entry.skeletonChars, maxDistance: maxDist)
                        let noHyphenDist = entry.sld.contains("-")
                            ? Self.damerauLevenshtein(sldSkeletonNoHyphenChars, entry.skeletonNoHyphenChars, maxDistance: maxDist)
                            : maxDist + 1
                        bestDist = min(rawDist, min(skelDist, noHyphenDist))
                    }
                    if bestDist > 0 && bestDist <= maxDist {
                        let reason = (hasPunycode || hasNonASCII)
                            ? "IDN lookalike of \(entry.domain)"
                            : "Lookalike of \(entry.domain)"
                        signals.append(PhishingSignal(kind: .lookalikeDomain, severity: .danger, reason: reason))
                        flaggedLookalikeBrands.insert(entry.domain)
                        if hasPunycode || hasNonASCII { matchedIDNBrand = entry.domain }
                        break
                    }
                }

                // (c) Homoglyph-substituted brand inside hyphenated SLD (e.g. micros0ft-security.com)
                if sldHyphenTokens.count >= 2 && !entry.isGenericShort {
                    var matchedTokenLookalike = false
                    for token in sldHyphenTokens {
                        let tokenSkel = Self.confusableSkeleton(token)
                        if token != entry.sld && tokenSkel == entry.skeleton {
                            matchedTokenLookalike = true
                            break
                        }
                        if entry.aliases.indices.contains(where: { idx in
                            token != entry.aliases[idx] && tokenSkel == entry.aliasSkeletons[idx]
                        }) {
                            matchedTokenLookalike = true
                            break
                        }
                        if entry.sld.count >= 6 && token.count >= 5 && token != entry.sld {
                            let dist: Int
                            if tokenSkel.utf8.allSatisfy({ $0 < 128 }) {
                                dist = Self.damerauLevenshtein(Array(tokenSkel.utf8), entry.skeletonBytes, maxDistance: 1)
                            } else {
                                dist = Self.damerauLevenshtein(Array(tokenSkel), entry.skeletonChars, maxDistance: 1)
                            }
                            if dist == 1 {
                                matchedTokenLookalike = true
                                break
                            }
                        }
                    }
                    if matchedTokenLookalike {
                        signals.append(PhishingSignal(
                            kind: .lookalikeDomain,
                            severity: .danger,
                            reason: "Lookalike of \(entry.domain)"
                        ))
                        flaggedLookalikeBrands.insert(entry.domain)
                        break
                    }
                }
            }
        }

        // Mixed scripts / confusable non-ASCII / punycode checked in severity order per label
        if matchedIDNBrand == nil {
            if mixedScripts {
                signals.append(PhishingSignal(
                    kind: .lookalikeDomain,
                    severity: .danger,
                    reason: "Mixed scripts in domain"
                ))
            } else if hasUnicodeConfusable {
                signals.append(PhishingSignal(
                    kind: .lookalikeDomain,
                    severity: .danger,
                    reason: "Confusable characters in domain"
                ))
            } else if hasPunycode {
                signals.append(PhishingSignal(
                    kind: .lookalikeDomain,
                    severity: .info,
                    reason: "International (IDN) domain"
                ))
            }
        }

        // Signal 2: Brand name inside a different domain (suppressed by an enabled exact-host routing rule)
        let isTrustedTenant = Self.trustedTenantDomains.contains(registrableDomain)
        let isSharedSubdomainPlatform = Self.sharedSubdomainPlatformDomains.contains(registrableDomain)
        if !hasExactHostRule && (!allAllowedDomains.contains(registrableDomain) || isPublicHosting || isTrustedTenant) {
            let subdomainText = hostParts.prefix.hasSuffix(".")
                ? String(hostParts.prefix.dropLast()).lowercased()
                : hostParts.prefix.lowercased()
            let subdomainCount = subdomainText.isEmpty ? 0 : subdomainText.split(separator: ".").count
            let decodedSubdomainLabels = subdomainCount > 0 ? Array(decodedLabels.prefix(subdomainCount)) : []
            let pathSegments = pathLower.split(separator: "/").map(String.init)
            let hasLureInURL = firstCredentialLureWord(host: lowerHost, path: pathLower) != nil
            let pathTokens = Self.tokenizeASCII(pathLower)

            for entry in entries {
                if flaggedLookalikeBrands.contains(entry.domain) { continue }
                if !isPublicHostingHost && entry.allowedDomains.contains(registrableDomain) { continue }

                var matchSeverity: PhishingSeverity?

                // 2a. Full protected domain in host (e.g. microsoft.com.secure-login.xyz, lvc.dk-mail.com, office.com-docs.net)
                if !isPublicHostingHost && (containsDomainToken(entry.domain, in: lowerHost) || (hasNonASCII && containsDomainToken(entry.domain, in: decodedHost))) {
                    matchSeverity = .danger
                }

                // 2b. Brand label in subdomain (trusted tenant hosts exempt only the owner's personal/client brands)
                if matchSeverity == nil && !decodedSubdomainLabels.isEmpty {
                    if let subMatch = matchesBrandInLabels(entry: entry, labels: decodedSubdomainLabels, hasLure: hasLureInURL) {
                        let skipAsOwnerTenant = isTrustedTenant && entry.isPersonalOrClient && subMatch != .homoglyph
                        if !skipAsOwnerTenant {
                            switch subMatch {
                            case .homoglyph:
                                matchSeverity = .danger
                            case .exact:
                                if isSharedSubdomainPlatform && !hasLureInURL && !isRiskyTLD {
                                    matchSeverity = .warn
                                } else {
                                    matchSeverity = .danger
                                }
                            case .hyphenJoined:
                                matchSeverity = .danger
                            case .substring:
                                matchSeverity = (!isKnownDomain && (hasLureInURL || isRiskyTLD)) ? .danger : .warn
                            }
                        }
                    }
                }

                // 2c. Brand label inside a different registrable domain's SLD (e.g. login-microsoftonline.support, micros0ftportal.com)
                if matchSeverity == nil && !isTrustedTenant && !isPublicHosting {
                    if let sldMatch = matchesBrandInLabels(entry: entry, labels: [decodedSLD], hasLure: hasLureInURL) {
                        switch sldMatch {
                        case .homoglyph:
                            matchSeverity = .danger
                        case .hyphenJoined, .exact:
                            matchSeverity = !isKnownDomain ? .danger : .warn
                        case .substring:
                            matchSeverity = (!isKnownDomain && (hasLureInURL || isRiskyTLD)) ? .danger : .warn
                        }
                    }
                }

                // 2d. Path-only brand match (warn at most; skipped on known domains except public hosting roots)
                if matchSeverity == nil && !pathLower.isEmpty && (!isKnownDomain || isPublicHosting) {
                    let skipOwnerPathOnTenant = isTrustedTenant && entry.isPersonalOrClient
                    if !skipOwnerPathOnTenant {
                        if containsDomainToken(entry.domain, in: pathLower) {
                            matchSeverity = .warn
                        } else if !pathSegments.isEmpty,
                                  matchesBrandInPath(entry: entry, pathSegments: pathSegments, pathTokens: pathTokens, hasLure: hasLureInURL) {
                            matchSeverity = .warn
                        }
                    }
                }

                if let severity = matchSeverity {
                    signals.append(PhishingSignal(
                        kind: .brandInOtherDomain,
                        severity: severity,
                        reason: "\(entry.domain) name inside \(registrableDomain)"
                    ))
                    break
                }
            }
        }

        return signals
    }

    private func maxEditDistance(for entry: ProtectedEntry, candidateTLD: String, isRiskyTLD: Bool) -> Int? {
        guard !entry.isGenericShort else { return nil }
        let length = entry.sld.count
        // Distance 2 only on long names (>= 9); 5-7 letter brands require the same TLD (or a risky TLD) for distance 1.
        if length >= 9 { return 2 }
        if length == 8 { return 1 }
        if length >= 5 { return (candidateTLD == entry.tld || isRiskyTLD) ? 1 : nil }
        return nil
    }

    private func containsDomainToken(_ domain: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: domain, range: searchStart..<text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let ch = text[text.index(before: range.lowerBound)]
                beforeOK = !ch.isLetter && !ch.isNumber
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                let ch = text[range.upperBound]
                afterOK = !ch.isLetter && !ch.isNumber
            }
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private func matchesBrandInLabels(entry: ProtectedEntry, labels: [String], hasLure: Bool) -> BrandLabelMatchKind? {
        var bestMatch: BrandLabelMatchKind?
        for label in labels {
            guard let match = matchBrandInLabel(entry: entry, label: label, hasLure: hasLure) else { continue }
            if match == .homoglyph { return .homoglyph }
            if bestMatch == nil {
                bestMatch = match
            } else if match == .exact || match == .hyphenJoined, bestMatch == .substring {
                bestMatch = match
            }
        }
        return bestMatch
    }

    private func matchBrandInLabel(entry: ProtectedEntry, label: String, hasLure: Bool) -> BrandLabelMatchKind? {
        let labelSkel = Self.confusableSkeleton(label)
        let rawParts = label.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        let skelParts = labelSkel.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)

        if entry.isGenericShort {
            if hasLure {
                if label == entry.sld { return .exact }
                if rawParts.contains(entry.sld) { return .hyphenJoined }
                if labelSkel == entry.skeleton || skelParts.contains(entry.skeleton) { return .homoglyph }
                if entry.aliases.contains(where: { label.contains($0) }) { return .substring }
            }
            if entry.aliases.contains(where: { label == $0 }) { return .exact }
            if entry.aliases.contains(where: { rawParts.contains($0) }) { return .hyphenJoined }
            return nil
        }

        // Exact raw match
        if label == entry.sld || entry.aliases.contains(label) || (entry.sld.contains("-") && label == entry.sldNoHyphen) {
            return .exact
        }

        // Exact homoglyph match on whole label
        if labelSkel == entry.skeleton
            || entry.aliasSkeletons.contains(labelSkel)
            || (entry.sld.contains("-") && labelSkel == entry.skeletonNoHyphen) {
            return .homoglyph
        }

        // Hyphen/underscore-joined token match
        if rawParts.count >= 2 {
            if rawParts.contains(entry.sld)
                || entry.aliases.contains(where: { rawParts.contains($0) })
                || (entry.sld.contains("-") && rawParts.contains(entry.sldNoHyphen)) {
                return .hyphenJoined
            }
            if skelParts.contains(entry.skeleton)
                || entry.aliasSkeletons.contains(where: { skelParts.contains($0) })
                || (entry.sld.contains("-") && skelParts.contains(entry.skeletonNoHyphen)) {
                return .homoglyph
            }
        }

        // Substring match inside a non-hyphenated label
        if entry.allowSubstringMatch {
            if label.contains(entry.sld)
                || entry.aliases.contains(where: { $0.count >= 6 && label.contains($0) })
                || (entry.sld.contains("-") && entry.sldNoHyphen.count >= 6 && label.contains(entry.sldNoHyphen)) {
                return .substring
            }

            // Avoid matching ASCII 'l' inside unrelated words like "allcloud" against i->l brands like "icloud".
            let safeForSkeletonSubstring: Bool
            if entry.skeleton.hasPrefix("l") && entry.sld.hasPrefix("i") {
                let hasDigitOrNonASCII = label.utf8.contains { ($0 >= 48 && $0 <= 57) || $0 >= 128 }
                safeForSkeletonSubstring = labelSkel.hasPrefix(entry.skeleton) || hasDigitOrNonASCII
            } else {
                safeForSkeletonSubstring = true
            }

            if safeForSkeletonSubstring {
                if labelSkel.contains(entry.skeleton)
                    || entry.aliasSkeletons.contains(where: { $0.count >= 6 && labelSkel.contains($0) })
                    || (entry.sld.contains("-") && entry.skeletonNoHyphen.count >= 6 && labelSkel.contains(entry.skeletonNoHyphen)) {
                    return .homoglyph
                }
            }
        }

        return nil
    }

    private func matchesBrandInPath(
        entry: ProtectedEntry,
        pathSegments: [String],
        pathTokens: [String],
        hasLure: Bool
    ) -> Bool {
        // Skip 4-letter and shorter brands (visa, nets, live, skat, lvc) in path-only checks.
        if entry.sld.count <= 4 {
            return false
        }
        if entry.isGenericShort {
            guard hasLure else { return false }
            return pathSegments.contains(entry.sld) || entry.aliases.contains(where: { pathSegments.contains($0) })
        }
        for segment in pathSegments {
            if segment == entry.sld || entry.aliases.contains(segment) {
                return true
            }
        }
        if hasLure {
            for token in pathTokens {
                if token == entry.sld || entry.aliases.contains(token) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Safe Link Wrapper Check

    private func isSpoofedSafeLinkWrapper(url: URL, lowercasedHost: String) -> Bool {
        if SafeLinkRouting.isGenuineSafeLinkWrapper(url) { return false }
        if lowercasedHost.contains("safelinks") {
            return true
        }
        let path = url.path.lowercased()
        if path.contains("atp-safelinks.html") {
            return true
        }
        return false
    }

    // MARK: - Open Redirect & Embedded Target Detection

    private func evaluateRedirectTargets(
        in url: URL,
        lowerHost: String,
        pathLower: String,
        outerRegistrableDomain: String,
        isKnownDomain: Bool
    ) -> [PhishingSignal] {
        guard let query = url.query, !query.isEmpty else { return [] }

        // Fast scan before URLComponents allocation: only parse if a redirect/OAuth param or URL value is present.
        let loweredQuery = query.lowercased()
        let hasRelevantParam = loweredQuery.split(separator: "&").contains { pair in
            guard let eq = pair.firstIndex(of: "=") else { return false }
            let rawKey = String(pair[..<eq])
            let key = rawKey.contains("%") ? (rawKey.removingPercentEncoding?.lowercased() ?? rawKey) : rawKey
            return Self.redirectParamNames.contains(key) || Self.oauthRedirectParamNames.contains(key)
        }
        guard hasRelevantParam else { return [] }

        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return [] }

        let isShareLink = Self.isShareIntentURL(registrableDomain: outerRegistrableDomain, pathLower: pathLower)
        let isKnownRedirector = (lowerHost == "google.com" || lowerHost == "www.google.com") && pathLower == "/url"
        let allowGenericAmber = !Self.microsoftOfficialDomains.contains(outerRegistrableDomain)
            && !isShareLink
            && (!isKnownDomain || isKnownRedirector)

        var signals: [PhishingSignal] = []
        var emittedGenericAmber = false

        for item in items {
            guard let rawValue = item.value, !rawValue.isEmpty else { continue }
            let paramName = item.name.lowercased()
            let isOAuthParam = Self.oauthRedirectParamNames.contains(paramName)
            let isRedirectParam = Self.redirectParamNames.contains(paramName)
            guard isOAuthParam || isRedirectParam else { continue }

            guard let embedded = extractRedirectTarget(from: rawValue) else { continue }
            let embeddedHost = embedded.host
            let embeddedParts = URLDisplayFormatter.splitHost(embeddedHost)
            let embeddedReg = embeddedParts.registrableDomain.lowercased()
            guard !embeddedReg.isEmpty && embeddedReg != outerRegistrableDomain else { continue }

            // Always run impersonation check on the embedded target (even on Microsoft/Google hosts and OAuth params).
            if !Self.isIPAddress(embeddedHost) && !Self.isLocalOrPrivateHost(embeddedHost) {
                let targetSignals = evaluateDomainImpersonation(
                    lowerHost: embeddedHost,
                    hostParts: embeddedParts,
                    registrableDomain: embeddedReg,
                    pathLower: embedded.pathLower,
                    isKnownDomain: false,
                    hasExactHostRule: false
                )
                for sig in targetSignals where sig.severity == .danger {
                    signals.append(sig)
                }
            }

            // Generic open-redirect amber applies only to non-OAuth redirect params on unseen domains or known redirectors.
            if !emittedGenericAmber && isRedirectParam && !isOAuthParam && allowGenericAmber {
                emittedGenericAmber = true
                signals.append(PhishingSignal(
                    kind: .openRedirect,
                    severity: .warn,
                    reason: "Redirects to another URL"
                ))
            }
        }

        return signals
    }

    private static func isShareIntentURL(registrableDomain: String, pathLower: String) -> Bool {
        if registrableDomain == "linkedin.com" && (pathLower.contains("/sharing/share-offsite") || pathLower.contains("/sharearticle")) {
            return true
        }
        if (registrableDomain == "twitter.com" || registrableDomain == "x.com") && pathLower.contains("/intent/") {
            return true
        }
        return false
    }

    private func extractRedirectTarget(from rawValue: String) -> (host: String, pathLower: String)? {
        var candidates: [String] = []
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        candidates.append(trimmed)
        if trimmed.contains("%"), let decoded = trimmed.removingPercentEncoding, decoded != trimmed {
            candidates.append(decoded.trimmingCharacters(in: .whitespacesAndNewlines))
            if decoded.contains("%"), let decodedTwice = decoded.removingPercentEncoding, decodedTwice != decoded {
                candidates.append(decodedTwice.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        for candidate in candidates where !candidate.isEmpty {
            let lower = candidate.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
                if let url = URL(string: candidate),
                   let host = url.host(percentEncoded: false) ?? url.host,
                   !host.isEmpty {
                    let cleanHost = host.hasSuffix(".") ? String(host.dropLast()) : host
                    return (cleanHost.lowercased(), url.path(percentEncoded: false).lowercased())
                }
            } else if candidate.hasPrefix("//") && !candidate.hasPrefix("///") {
                if let url = URL(string: "https:" + candidate),
                   let host = url.host(percentEncoded: false) ?? url.host,
                   !host.isEmpty {
                    let cleanHost = host.hasSuffix(".") ? String(host.dropLast()) : host
                    return (cleanHost.lowercased(), url.path(percentEncoded: false).lowercased())
                }
            } else if !candidate.contains("://")
                        && !candidate.hasPrefix("/")
                        && !candidate.hasPrefix(".")
                        && candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
                // Bare host.tld (optionally followed by /path, ?query, #fragment)
                let hostEnd = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? candidate.endIndex
                let hostPart = String(candidate[..<hostEnd])
                guard hostPart.contains("."), !hostPart.contains("@") else { continue }
                let labels = hostPart.split(separator: ".", omittingEmptySubsequences: false)
                guard labels.count >= 2,
                      let last = labels.last,
                      last.count >= 2, last.count <= 24,
                      last.utf8.allSatisfy({ ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }),
                      !Self.nonHostFileExtensions.contains(last.lowercased()),
                      labels.allSatisfy({ !$0.isEmpty && $0.first != "-" && $0.last != "-" }) else {
                    continue
                }
                if let url = URL(string: "https://" + candidate),
                   let host = url.host(percentEncoded: false) ?? url.host,
                   !host.isEmpty {
                    let cleanHost = host.hasSuffix(".") ? String(host.dropLast()) : host
                    return (cleanHost.lowercased(), url.path(percentEncoded: false).lowercased())
                }
            }
        }
        return nil
    }

    // MARK: - Known Domain Check

    private func isDomainKnown(
        registrableDomain: String,
        isPublicHosting: Bool,
        rules: [RoutingRule],
        seenStore: SeenDomainStore?
    ) -> Bool {
        if !isPublicHosting && allAllowedDomains.contains(registrableDomain) {
            return true
        }
        if hintHostDomains.contains(registrableDomain) { return true }
        for rule in rules where rule.enabled {
            if rule.kind == .host || rule.kind == .urlDomain {
                let ruleReg = URLDisplayFormatter.splitHost(rule.host.lowercased()).registrableDomain.lowercased()
                if ruleReg == registrableDomain {
                    return true
                }
            }
        }
        if let seenStore, seenStore.contains(registrableDomain: registrableDomain) {
            return true
        }
        return false
    }

    // MARK: - Credential Lure Detection

    private func firstCredentialLureWord(host: String, path: String) -> String? {
        for token in Self.tokenizeASCII(host) {
            if Self.credentialLureWords.contains(token) { return token }
        }
        if !path.isEmpty {
            for token in Self.tokenizeASCII(path) {
                if Self.credentialLureWords.contains(token) { return token }
            }
        }
        return nil
    }

    // MARK: - Static Helpers (Local/Private, IP, Skeleton, Edit Distance)

    static func isLocalOrPrivateHost(_ lowerHost: String) -> Bool {
        guard !lowerHost.isEmpty else { return false }
        if lowerHost == "localhost" || lowerHost == "0.0.0.0" || lowerHost == "::1" || lowerHost == "[::1]" {
            return true
        }
        if lowerHost.hasSuffix(".localhost")
            || lowerHost.hasSuffix(".test")
            || lowerHost.hasSuffix(".local")
            || lowerHost.hasSuffix(".lan")
            || lowerHost.hasSuffix(".internal")
            || lowerHost.hasSuffix(".home.arpa") {
            return true
        }
        if let octets = parseStandardDecimalIPv4(lowerHost) {
            if octets.0 == 127 || octets.0 == 10 { return true }
            if octets.0 == 172 && (16...31).contains(octets.1) { return true }
            if octets.0 == 192 && octets.1 == 168 { return true }
            if octets.0 == 0 && octets.1 == 0 && octets.2 == 0 && octets.3 == 0 { return true }
        }
        return false
    }

    /// Parses standard dotted-quad decimal IPv4 (no leading zeros like 0177 so octal obfuscation is not treated as local).
    private static func parseStandardDecimalIPv4(_ host: String) -> (Int, Int, Int, Int)? {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 4 else { return nil }
        var values: [Int] = []
        values.reserveCapacity(4)
        for label in labels {
            guard !label.isEmpty, label.count <= 3 else { return nil }
            if label.count > 1 && label.first == "0" { return nil }
            var value = 0
            for byte in label.utf8 {
                guard byte >= 48 && byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            guard value <= 255 else { return nil }
            values.append(value)
        }
        return (values[0], values[1], values[2], values[3])
    }

    static func isIPAddress(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if host.contains(":") { return true } // IPv6 literal
        let lower = host.lowercased()
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        return labels.allSatisfy(isNumericOrHexIPLabel)
    }

    private static func isNumericOrHexIPLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty else { return false }
        if label.hasPrefix("0x") {
            guard label.count > 2 else { return false }
            return label.dropFirst(2).utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
            }
        }
        return label.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    static func tokenizeASCII(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in input {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    static func confusableSkeleton(_ input: String) -> String {
        let lower = input.lowercased()
        let isPureASCII = lower.utf8.allSatisfy { $0 < 128 }
        var ascii: [UInt8] = []
        ascii.reserveCapacity(lower.utf8.count)

        if isPureASCII {
            for byte in lower.utf8 {
                switch byte {
                case 48: ascii.append(111) // '0' -> 'o'
                case 49, 105: ascii.append(108) // '1', 'i' -> 'l'
                default: ascii.append(byte)
                }
            }
        } else {
            for ch in lower {
                // Keep Nordic letters æ/ø/å intact so legitimate Danish IDNs (e.g. københavn.dk) are not folded.
                if ch == "æ" || ch == "ø" || ch == "å" {
                    for b in String(ch).utf8 { ascii.append(b) }
                    continue
                }
                let scalars = ch.unicodeScalars
                if scalars.count == 1, let scalar = scalars.first, let mapped = unicodeConfusableMap[scalar.value] {
                    appendMappedScalar(mapped, to: &ascii)
                    continue
                }
                let folded = String(ch).folding(options: .diacriticInsensitive, locale: nil)
                for scalar in folded.unicodeScalars {
                    let mapped = unicodeConfusableMap[scalar.value] ?? scalar.value
                    if mapped < 128 {
                        appendMappedScalar(mapped, to: &ascii)
                    } else {
                        for b in String(scalar).utf8 { ascii.append(b) }
                    }
                }
            }
        }

        // Multi-char substitutions: rn -> m, vv -> w
        var collapsed: [UInt8] = []
        collapsed.reserveCapacity(ascii.count)
        var i = 0
        while i < ascii.count {
            if i + 1 < ascii.count {
                let a = ascii[i]
                let b = ascii[i + 1]
                if a == 114 && b == 110 { // "rn" -> 'm'
                    collapsed.append(109)
                    i += 2
                    continue
                }
                if a == 118 && b == 118 { // "vv" -> 'w'
                    collapsed.append(119)
                    i += 2
                    continue
                }
            }
            collapsed.append(ascii[i])
            i += 1
        }
        return String(decoding: collapsed, as: UTF8.self)
    }

    private static func appendMappedScalar(_ mapped: UInt32, to buffer: inout [UInt8]) {
        let byte = UInt8(mapped)
        switch byte {
        case 48: buffer.append(111)       // '0' -> 'o'
        case 49, 105: buffer.append(108)  // '1', 'i' -> 'l'
        default: buffer.append(byte)
        }
    }

    /// Optimal string alignment (Damerau-Levenshtein) distance with early cutoff.
    static func damerauLevenshtein<T: Equatable>(_ a: [T], _ b: [T], maxDistance: Int) -> Int {
        let m = a.count
        let n = b.count
        if abs(m - n) > maxDistance { return maxDistance + 1 }
        if m == 0 { return n }
        if n == 0 { return m }

        var prevPrev = [Int](repeating: 0, count: n + 1)
        var prev = [Int](0...n)
        var curr = [Int](repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            var rowMin = i
            let ai = a[i - 1]
            for j in 1...n {
                let cost = ai == b[j - 1] ? 0 : 1
                var best = min(
                    prev[j] + 1,
                    min(curr[j - 1] + 1, prev[j - 1] + cost)
                )
                if i > 1 && j > 1 && ai == b[j - 2] && a[i - 2] == b[j - 1] {
                    best = min(best, prevPrev[j - 2] + 1)
                }
                curr[j] = best
                if best < rowMin { rowMin = best }
            }
            if rowMin > maxDistance {
                return maxDistance + 1
            }
            swap(&prevPrev, &prev)
            swap(&prev, &curr)
        }
        return prev[n]
    }

    private static func hasMixedScripts(_ text: String) -> Bool {
        var sawLatin = false
        var sawCyrillic = false
        var sawGreek = false
        var sawOther = false

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v <= 0x7F {
                if (v >= 65 && v <= 90) || (v >= 97 && v <= 122) {
                    sawLatin = true
                }
            } else if (v >= 0x00C0 && v <= 0x024F) || (v >= 0x1E00 && v <= 0x1EFF) {
                sawLatin = true
            } else if (v >= 0x0400 && v <= 0x052F) {
                sawCyrillic = true
            } else if (v >= 0x0370 && v <= 0x03FF) {
                sawGreek = true
            } else if CharacterSet.letters.contains(scalar) {
                sawOther = true
            }
        }
        let scriptCount = (sawLatin ? 1 : 0) + (sawCyrillic ? 1 : 0) + (sawGreek ? 1 : 0) + (sawOther ? 1 : 0)
        return scriptCount > 1
    }

    private static func containsUnicodeConfusable(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where scalar.value >= 128 {
            if unicodeConfusableMap[scalar.value] != nil {
                return true
            }
        }
        return false
    }

    // Common Cyrillic, Greek, and Latin-variant homoglyphs mapped to lowercase ASCII.
    private static let unicodeConfusableMap: [UInt32: UInt32] = [
        // Cyrillic
        0x0430: 0x61, // а -> a
        0x0435: 0x65, // е -> e
        0x043E: 0x6F, // о -> o
        0x0440: 0x70, // р -> p
        0x0441: 0x63, // с -> c
        0x0443: 0x79, // у -> y
        0x0445: 0x78, // х -> x
        0x0456: 0x69, // і -> i
        0x0458: 0x6A, // ј -> j
        0x0455: 0x73, // ѕ -> s
        0x04BB: 0x68, // һ -> h
        0x04CF: 0x6C, // ӏ -> l
        0x0501: 0x64, // ԁ -> d
        0x051B: 0x71, // ԛ -> q
        0x051D: 0x77, // ԝ -> w
        // Greek
        0x03B1: 0x61, // α -> a
        0x03B5: 0x65, // ε -> e
        0x03B9: 0x69, // ι -> i
        0x03BA: 0x6B, // κ -> k
        0x03BD: 0x76, // ν -> v
        0x03BF: 0x6F, // ο -> o
        0x03C1: 0x70, // ρ -> p
        0x03C4: 0x74, // τ -> t
        0x03C5: 0x75, // υ -> u
        0x03C7: 0x78, // χ -> x
        0x03F2: 0x63, // ϲ -> c
        // Latin lookalikes
        0x0131: 0x69, // ı -> i
        0x0261: 0x67, // ɡ -> g
        0x0262: 0x67, // ɢ -> g
        0x2113: 0x6C, // ℓ -> l
        0x0251: 0x61  // ɑ -> a
    ]

    private static func allowedDomains(for domain: String) -> Set<String> {
        switch domain {
        case "microsoft.com", "office.com", "live.com", "outlook.com":
            return microsoftOfficialDomains
        case "google.com":
            return [
                "google.com", "gstatic.com", "youtube.com", "youtu.be", "goo.gl",
                "google.dk", "googletagmanager.com", "googleadservices.com",
                "withgoogle.com", "google.dev"
            ]
        case "apple.com", "icloud.com":
            return ["apple.com", "icloud.com", "me.com", "mac.com", "mzstatic.com", "apple.news", "apple.co"]
        case "paypal.com":
            return ["paypal.com", "paypal.me", "paypalobjects.com"]
        case "mitid.dk":
            return ["mitid.dk", "mitid-erhverv.dk"]
        case "1password.com":
            return ["1password.com", "1password.ca", "1password.eu", "1passwordusercontent.com", "agilebits.com"]
        case "flysas.com":
            return ["flysas.com", "flysas.dk", "sas.dk", "sas.se", "sas.no", "sasgroup.net"]
        case "proton.me":
            return ["proton.me", "protonmail.com", "protonmail.ch", "pm.me", "protonvpn.com"]
        case "mastercard.com":
            return ["mastercard.com", "mastercard.dk", "mastercard.us"]
        case "visa.com":
            return ["visa.com", "visa.dk", "visaeurope.com"]
        case "nets.eu":
            return ["nets.eu", "nets.dk", "nexigroup.com", "dibs.dk"]
        case "sebkort.com":
            return ["sebkort.com", "sebkort.dk", "sebkort.se", "eurocard.dk"]
        case "e-boks.dk":
            return ["e-boks.dk", "eboks.dk", "e-boks.com", "eboks.com"]
        case "nemlog-in.dk":
            return ["nemlog-in.dk", "nemlogin.dk"]
        case "minlaege.dk":
            return ["minlaege.dk", "minlaegeapp.dk"]
        case "danskebank.dk":
            return ["danskebank.dk", "danskebank.com", "danskebank.no", "danskebank.se", "danskebank.fi"]
        case "nordea.dk":
            return ["nordea.dk", "nordea.com", "nordea.se", "nordea.no", "nordea.fi"]
        case "mobilepay.dk":
            return ["mobilepay.dk", "mobilepay.no", "mobilepay.fi", "vippsmobilepay.com"]
        case "shopify.com":
            return ["shopify.com", "shopify.dev", "shopifyapps.com", "shopifycdn.com"]
        case "facebook.com", "instagram.com":
            return ["facebook.com", "fb.com", "fbcdn.net", "instagram.com", "cdninstagram.com", "meta.com", "messenger.com", "whatsapp.com"]
        case "linkedin.com":
            return ["linkedin.com", "lnkd.in", "licdn.com"]
        case "github.com":
            return ["github.com", "githubusercontent.com", "github.dev", "githubassets.com", "githubstatus.com", "github.blog"]
        case "cloudflare.com":
            return ["cloudflare.com", "cloudflareinsights.com", "cloudflarestatus.com", "cloudflareaccess.com"]
        case "joejuice.com":
            return ["joejuice.com", "joeandthejuice.com"]
        case "heatharmony.dk":
            return ["heatharmony.dk", "heatharmony.com"]
        case "padelyard.dk":
            return ["padelyard.dk", "padelyard.com"]
        case "lumifone.com":
            return ["lumifone.com", "lumifone.dk"]
        default:
            return [domain]
        }
    }

    private static func brandAliases(for domain: String) -> [String] {
        switch domain {
        case "microsoft.com": return ["microsoftonline", "office365"]
        case "e-boks.dk": return ["eboks"]
        case "nemlog-in.dk": return ["nemlogin"]
        case "rave-yoga.com": return ["raveyoga"]
        case "sebkort.com": return ["eurocard"]
        default: return []
        }
    }
}
