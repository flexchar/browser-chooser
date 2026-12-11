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
    let evaluatedURL: URL?

    init(signals: [PhishingSignal], registrableDomain: String? = nil, evaluatedURL: URL? = nil) {
        self.signals = signals.sorted { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            return lhs.reason < rhs.reason
        }
        self.registrableDomain = registrableDomain
        self.evaluatedURL = evaluatedURL
    }

    var level: PhishingSeverity {
        signals.first?.severity ?? .none
    }

    var isEmpty: Bool { signals.isEmpty }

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
        return PhishingAssessment(signals: combined, registrableDomain: registrableDomain, evaluatedURL: evaluatedURL)
    }

    static let clean = PhishingAssessment(signals: [], registrableDomain: nil, evaluatedURL: nil)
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
        persist(hashes: snapshot)
        return true
    }

    var count: Int {
        lock.lock()
        ensureLoadedLocked()
        let result = hashes.count
        lock.unlock()
        return result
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

    private func persist(hashes: [String]) {
        let dir = fileURL.deletingLastPathComponent()
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = DiskPayload(version: 1, hashes: hashes)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: fileURL, options: .atomic)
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
    }

    private struct CachePayload: Codable {
        let version: Int
        let entries: [String: CacheEntry]
    }

    static let timeoutSeconds: TimeInterval = 1.5
    static let cacheTTLSeconds: TimeInterval = 7 * 24 * 60 * 60
    static let youngDomainThresholdDays: Int = 30

    private let settings: PhishingGuardSettings
    private let cacheURL: URL
    private let fileManager: FileManager
    private let fetcher: Fetcher
    private let nowProvider: @Sendable () -> Date
    private let lock = NSLock()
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
              cleaned != "localhost",
              !PhishingGuard.isIPAddress(cleaned),
              let validHost = RuleRouting.normalizedHost(cleaned) else {
            return nil
        }
        return URL(string: "https://rdap.org/domain/\(validHost)")
    }

    /// Checks only the registrable domain via RDAP when the online setting is enabled.
    /// Returns nil when disabled, invalid, older than 30 days, or on timeout/error.
    func check(registrableDomain: String) async -> PhishingSignal? {
        guard settings.isEnabled && settings.checkDomainAgeOnline else {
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
                return nil
            }
            let registrationDate = Self.parseRegistrationDate(from: response.data)
            let entry = CacheEntry(
                registrationTimestamp: registrationDate?.timeIntervalSince1970,
                checkedAt: now.timeIntervalSince1970
            )
            storeCacheEntry(entry, for: cacheKey, now: now)
            return Self.signal(fromRegistrationTimestamp: entry.registrationTimestamp, now: now)
        } catch {
            return nil
        }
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

    private func cachedEntry(for key: String, now: Date) -> CacheEntry? {
        lock.lock()
        ensureLoadedLocked()
        let entry = cache[key]
        lock.unlock()
        guard let entry, now.timeIntervalSince1970 - entry.checkedAt < Self.cacheTTLSeconds else {
            return nil
        }
        return entry
    }

    private func storeCacheEntry(_ entry: CacheEntry, for key: String, now: Date) {
        let snapshot: [String: CacheEntry]
        lock.lock()
        ensureLoadedLocked()
        let cutoff = now.timeIntervalSince1970 - Self.cacheTTLSeconds
        cache = cache.filter { $0.value.checkedAt >= cutoff }
        cache[key] = entry
        snapshot = cache
        lock.unlock()
        persist(entries: snapshot)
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

    private func persist(entries: [String: CacheEntry]) {
        let dir = cacheURL.deletingLastPathComponent()
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = CachePayload(version: 1, entries: entries)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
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
            guard let scalar = UnicodeScalar(n) else { return nil }
            _ = scalar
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
        "nets.eu"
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
        "lon", "loenseddel", "faktura", "betaling", "sikkerhed",
        "adgangskode", "konto", "løn", "lønseddel"
    ]

    private static let longLureWords: [String] = [
        "login", "signin", "verify", "account", "security", "password",
        "wallet", "invoice", "payroll", "payslip", "loenseddel",
        "faktura", "betaling", "sikkerhed", "adgangskode"
    ]

    private static let microsoftOfficialDomains: Set<String> = [
        "microsoft.com", "microsoftonline.com", "office.com", "office365.com",
        "live.com", "live.net", "outlook.com", "sharepoint.com", "onedrive.com",
        "azure.com", "static.microsoft", "cloud.microsoft", "msftauth.net",
        "msauth.net", "windows.net", "office.net", "bing.com", "msn.com",
        "visualstudio.com", "dynamics.com", "powerbi.com", "powerapps.com",
        "skype.com", "xbox.com", "onmicrosoft.com"
    ]

    // Enterprise multi-tenant hosts where legitimate company/brand names appear as subdomains.
    private static let trustedTenantDomains: Set<String> = [
        "sharepoint.com",
        "onmicrosoft.com",
        "myshopify.com",
        "atlassian.net",
        "slack.com",
        "zendesk.com"
    ]

    // Well-known unrelated domains within edit distance 2 of a short protected brand.
    private static let legitimateNearCollisions: Set<String> = [
        "gitlab.com",
        "doodle.com",
        "cloud.com",
        "coffee.com",
        "nordic.com",
        "apply.com",
        "maple.com",
        "ample.com"
    ]

    private static let genericShortBrands: Set<String> = [
        "lvc", "live", "office", "skat"
    ]

    private struct ProtectedEntry: Sendable {
        let domain: String
        let sld: String
        let tld: String
        let sldBytes: [UInt8]
        let skeleton: String
        let skeletonBytes: [UInt8]
        let skeletonNoHyphen: String
        let skeletonNoHyphenBytes: [UInt8]
        let aliases: [String]
        let aliasSkeletons: [String]
        let allowedDomains: Set<String>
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
            let tld = String(parts[1])
            let skeleton = Self.confusableSkeleton(sld)
            let noHyphen = skeleton.replacingOccurrences(of: "-", with: "")
            let allowed = Self.allowedDomains(for: domain)
            let aliases = Self.brandAliases(for: domain)
            let aliasSkeletons = aliases.map { Self.confusableSkeleton($0) }
            let isGeneric = Self.genericShortBrands.contains(sld)
            let allowSubstring = !isGeneric && (sld.count >= 6 || sld == "mitid")

            allowedUnion.formUnion(allowed)
            builtEntries.append(ProtectedEntry(
                domain: domain,
                sld: sld,
                tld: tld,
                sldBytes: Array(sld.utf8),
                skeleton: skeleton,
                skeletonBytes: Array(skeleton.utf8),
                skeletonNoHyphen: noHyphen,
                skeletonNoHyphenBytes: Array(noHyphen.utf8),
                aliases: aliases,
                aliasSkeletons: aliasSkeletons,
                allowedDomains: allowed,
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

    func warmUp() {
        _ = entries.count
    }

    // MARK: - Public Evaluation

    func evaluate(
        url: URL,
        resolvedDestination: RoutingDestination? = nil,
        rules: [RoutingRule] = [],
        hasProfileHint: Bool = false,
        seenStore: SeenDomainStore? = nil,
        isEnabled: Bool = true
    ) -> PhishingAssessment {
        guard isEnabled else { return .clean }
        guard !url.isFileURL else { return .clean }

        let safeLink = resolvedDestination ?? SafeLinkRouting.destination(for: url)
        let targetURL = safeLink?.url ?? url
        let isWrappedSafeLink = safeLink?.isSafeLink ?? false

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
        } else if isWrappedSafeLink, !isGenuineSafeLinkWrapper(url) {
            signals.append(PhishingSignal(
                kind: .spoofedSafeLinkWrapper,
                severity: .danger,
                reason: "Unverified Safe Links wrapper"
            ))
        }

        let rawHost = targetURL.host(percentEncoded: false) ?? targetURL.host ?? ""
        let trimmedHost = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let lowerHost = trimmedHost.lowercased()
        // Local dev servers are the user's own, so plain http, ports and IPs there are expected.
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(lowerHost) || lowerHost.hasSuffix(".localhost") || lowerHost.hasSuffix(".test") {
            return .clean
        }
        let hostParts = URLDisplayFormatter.splitHost(lowerHost)
        let registrableDomain = hostParts.registrableDomain.lowercased()
        let isIP = Self.isIPAddress(lowerHost)

        // Signal 3a: Raw IP host
        if isIP {
            signals.append(PhishingSignal(
                kind: .rawIPHost,
                severity: .warn,
                reason: "Uses raw IP address"
            ))
        }

        // Signal 3b: user@host userinfo
        if targetURL.user != nil || targetURL.password != nil || url.user != nil || url.password != nil {
            signals.append(PhishingSignal(
                kind: .urlUserinfo,
                severity: .warn,
                reason: "URL contains user@host credentials"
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
                pathLower: pathLower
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

        // Signal 4b: Open redirect (query param containing another http(s) URL on non-Microsoft host)
        if !Self.microsoftOfficialDomains.contains(registrableDomain),
           hasOpenRedirectQueryParam(in: targetURL, outerRegistrableDomain: registrableDomain) {
            signals.append(PhishingSignal(
                kind: .openRedirect,
                severity: .warn,
                reason: "Redirects to another URL"
            ))
        }

        let hasDanger = signals.contains { $0.severity == .danger }
        let isKnownDomain = !isIP && isDomainKnown(
            registrableDomain: registrableDomain,
            rules: rules,
            hasProfileHint: hasProfileHint && !hasDanger,
            seenStore: seenStore
        )

        // Signal 6: Credential-lure words in host or path combined with never-seen domain
        if !isKnownDomain && !allAllowedDomains.contains(registrableDomain) {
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
        return PhishingAssessment(signals: signals, registrableDomain: cleanRegistrable, evaluatedURL: targetURL)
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
                pathLower: ""
            )
            for sig in domainSignals where !signals.contains(where: { $0.kind == sig.kind && $0.reason == sig.reason }) {
                signals.append(sig)
            }
        }
        return PhishingAssessment(signals: signals, registrableDomain: nil, evaluatedURL: mailto.originalURL)
    }

    // MARK: - Signals 1 & 2

    private func evaluateDomainImpersonation(
        lowerHost: String,
        hostParts: HostDisplayParts,
        registrableDomain: String,
        pathLower: String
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
        let mixedScripts = hasNonASCII && Self.hasMixedScripts(decodedHost)
        let hasUnicodeConfusable = hasNonASCII && Self.containsUnicodeConfusable(decodedHost)

        // Extract SLD and TLD from registrable domain (and decoded registrable domain if IDN)
        let regLabels = registrableDomain.split(separator: ".").map(String.init)
        let rawSLD = regLabels.first ?? registrableDomain
        let tld = regLabels.count >= 2 ? regLabels.dropFirst().joined(separator: ".") : ""
        let decodedSLD = rawSLD.hasPrefix("xn--") ? (PunycodeDecoder.decodeLabel(rawSLD) ?? rawSLD) : rawSLD
        let sldSkeleton = Self.confusableSkeleton(decodedSLD)
        let sldSkeletonNoHyphen = sldSkeleton.replacingOccurrences(of: "-", with: "")
        let sldBytes = Array(decodedSLD.utf8)
        let sldSkeletonBytes = Array(sldSkeleton.utf8)
        let sldSkeletonNoHyphenBytes = Array(sldSkeletonNoHyphen.utf8)
        let sldHyphenTokens = decodedSLD.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)

        // Check Signal 1: Lookalike of a protected domain
        var matchedIDNBrand: String?
        if !Self.legitimateNearCollisions.contains(registrableDomain) {
            for entry in entries {
                if entry.allowedDomains.contains(registrableDomain) { continue }

                // (a) Exact homoglyph skeleton match on SLD (or hyphen-stripped skeleton)
                if sldSkeleton == entry.skeleton || sldSkeletonNoHyphen == entry.skeletonNoHyphen {
                    let isHomoglyph = decodedSLD != entry.sld
                    if isHomoglyph || !entry.isGenericShort || tld == entry.tld || Self.riskyTLDs.contains(tld) {
                        let reason = (hasPunycode || hasNonASCII)
                            ? "IDN lookalike of \(entry.domain)"
                            : "Lookalike of \(entry.domain)"
                        signals.append(PhishingSignal(kind: .lookalikeDomain, severity: .danger, reason: reason))
                        flaggedLookalikeBrands.insert(entry.domain)
                        if hasPunycode || hasNonASCII { matchedIDNBrand = entry.domain }
                        break
                    }
                }

                // (b) Edit distance against protected SLD (both raw and skeleton)
                if let maxDist = maxEditDistance(for: entry, candidateTLD: tld) {
                    let rawDist = Self.damerauLevenshtein(sldBytes, entry.sldBytes, maxDistance: maxDist)
                    let skelDist = Self.damerauLevenshtein(sldSkeletonBytes, entry.skeletonBytes, maxDistance: maxDist)
                    let noHyphenDist = entry.sld.contains("-")
                        ? Self.damerauLevenshtein(sldSkeletonNoHyphenBytes, entry.skeletonNoHyphenBytes, maxDistance: maxDist)
                        : maxDist + 1
                    let bestDist = min(rawDist, min(skelDist, noHyphenDist))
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
                        let tokenNoHyphen = tokenSkel
                        if token != entry.sld && tokenSkel == entry.skeleton {
                            matchedTokenLookalike = true
                            break
                        }
                        if entry.aliases.indices.contains(where: { idx in
                            token != entry.aliases[idx] && tokenNoHyphen == entry.aliasSkeletons[idx]
                        }) {
                            matchedTokenLookalike = true
                            break
                        }
                        if entry.sld.count >= 6 && token.count >= 5 && token != entry.sld {
                            let dist = Self.damerauLevenshtein(Array(tokenSkel.utf8), entry.skeletonBytes, maxDistance: 1)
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

        // Punycode / mixed scripts / confusable non-ASCII host even if not close to a specific brand
        if matchedIDNBrand == nil {
            if hasPunycode {
                signals.append(PhishingSignal(
                    kind: .lookalikeDomain,
                    severity: .info,
                    reason: "International (IDN) domain"
                ))
            } else if mixedScripts {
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
            }
        }

        // Signal 2: Brand name inside a different domain
        let isPublicUserHosting = registrableDomain == "github.io"
        if !allAllowedDomains.contains(registrableDomain) || isPublicUserHosting {
            let subdomainText = hostParts.prefix.hasSuffix(".")
                ? String(hostParts.prefix.dropLast()).lowercased()
                : hostParts.prefix.lowercased()
            let subdomainLabels = subdomainText.isEmpty ? [] : subdomainText.split(separator: ".").map(String.init)
            let isTrustedTenant = Self.trustedTenantDomains.contains(registrableDomain)
            let pathSegments = pathLower.split(separator: "/").map(String.init)
            let hasLureInURL = firstCredentialLureWord(host: lowerHost, path: pathLower) != nil
            let pathTokens = Self.tokenizeASCII(pathLower)

            for entry in entries {
                if flaggedLookalikeBrands.contains(entry.domain) { continue }
                if entry.allowedDomains.contains(registrableDomain) { continue }

                var matchedBrand = false

                // 2a. Full protected domain in subdomain or path (e.g. microsoft.com.secure-login.xyz, evil.com/lvc.dk)
                if !subdomainText.isEmpty && containsDomainToken(entry.domain, in: subdomainText) {
                    matchedBrand = true
                } else if !isPublicUserHosting && !pathLower.isEmpty && containsDomainToken(entry.domain, in: pathLower) {
                    matchedBrand = true
                }

                // 2b. Brand label in subdomain (skip legitimate single-tenant enterprise SaaS like joejuice.sharepoint.com)
                if !matchedBrand && !subdomainLabels.isEmpty && !isTrustedTenant {
                    if matchesBrandInLabels(entry: entry, labels: subdomainLabels, hasLure: hasLureInURL) {
                        matchedBrand = true
                    }
                }

                // 2c. Brand label inside a different registrable domain's SLD (e.g. login-microsoftonline.support)
                if !matchedBrand && !isTrustedTenant && !isPublicUserHosting {
                    if matchesBrandInLabels(entry: entry, labels: [decodedSLD], hasLure: hasLureInURL) {
                        matchedBrand = true
                    }
                }

                // 2d. Brand label in path on an unrelated domain
                var matchedOnlyInPath = false
                if !matchedBrand && !pathSegments.isEmpty && !isTrustedTenant && !isPublicUserHosting {
                    if matchesBrandInPath(entry: entry, pathSegments: pathSegments, pathTokens: pathTokens, hasLure: hasLureInURL) {
                        matchedBrand = true
                        matchedOnlyInPath = true
                    }
                }

                if matchedBrand {
                    // A brand in the path alone is common on blogs and docs; only the host form is danger.
                    signals.append(PhishingSignal(
                        kind: .brandInOtherDomain,
                        severity: matchedOnlyInPath && !hasLureInURL ? .warn : .danger,
                        reason: "\(entry.domain) name inside \(registrableDomain)"
                    ))
                    break
                }
            }
        }

        return signals
    }

    private func maxEditDistance(for entry: ProtectedEntry, candidateTLD: String) -> Int? {
        let length = entry.sld.count
        // Short names collide with real words (noodle/google), so allow 2 edits only on long names; homoglyph skeletons still catch micros0ft.
        if length >= 8 { return 2 }
        if length >= 6 { return 1 }
        if length == 5 { return candidateTLD == entry.tld ? 1 : nil }
        return nil
    }

    private func containsDomainToken(_ domain: String, in text: String) -> Bool {
        guard let range = text.range(of: domain) else { return false }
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
        return beforeOK && afterOK
    }

    private func matchesBrandInLabels(entry: ProtectedEntry, labels: [String], hasLure: Bool) -> Bool {
        for label in labels {
            let parts = label.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
            if entry.isGenericShort {
                // Require lure word alongside generic short brands like office/live/skat/lvc
                if hasLure && (label == entry.sld || parts.contains(entry.sld) || entry.aliases.contains(where: { label.contains($0) })) {
                    return true
                }
                if entry.aliases.contains(where: { alias in label == alias || parts.contains(alias) }) {
                    return true
                }
                continue
            }

            if label == entry.sld || parts.contains(entry.sld) {
                return true
            }
            for alias in entry.aliases {
                if label == alias || parts.contains(alias) || (alias.count >= 6 && label.contains(alias)) {
                    return true
                }
            }
            if entry.allowSubstringMatch && label.contains(entry.sld) {
                return true
            }
            if entry.sld.contains("-") {
                let noHyphen = entry.sld.replacingOccurrences(of: "-", with: "")
                if label == noHyphen || parts.contains(noHyphen) || (noHyphen.count >= 6 && label.contains(noHyphen)) {
                    return true
                }
            }
        }
        return false
    }

    private func matchesBrandInPath(
        entry: ProtectedEntry,
        pathSegments: [String],
        pathTokens: [String],
        hasLure: Bool
    ) -> Bool {
        if entry.isGenericShort {
            guard hasLure else { return false }
            return pathSegments.contains(entry.sld) || entry.aliases.contains(where: { pathSegments.contains($0) })
        }
        // Exact path segment match (e.g. /paypal/login, /mitid, /joejuice)
        for segment in pathSegments {
            if segment == entry.sld || entry.aliases.contains(segment) {
                return true
            }
        }
        // Hyphenated brand token in path when paired with a credential-lure word (e.g. /microsoft-login)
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

    private func isGenuineSafeLinkWrapper(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else {
            return false
        }
        if host == "safelinks.protection.outlook.com" || host.hasSuffix(".safelinks.protection.outlook.com") {
            return true
        }
        if host == "statics.teams.cdn.office.net" || host.hasSuffix(".static.microsoft") {
            let path = url.path.lowercased()
            return path.contains("/safelinks/") && path.contains("atp-safelinks.html")
        }
        return false
    }

    private func isSpoofedSafeLinkWrapper(url: URL, lowercasedHost: String) -> Bool {
        if isGenuineSafeLinkWrapper(url) { return false }
        if lowercasedHost.contains("safelinks") {
            return true
        }
        let path = url.path.lowercased()
        if path.contains("atp-safelinks.html") {
            return true
        }
        return false
    }

    // MARK: - Open Redirect Detection

    private func hasOpenRedirectQueryParam(in url: URL, outerRegistrableDomain: String) -> Bool {
        guard let query = url.query, !query.isEmpty else { return false }
        // Fast check before URLComponents allocation
        let loweredQuery = query.lowercased()
        guard loweredQuery.contains("http") else { return false }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        for item in items {
            guard let value = item.value, !value.isEmpty else { continue }
            if let embedded = extractHTTPURL(from: value) {
                let embeddedHost = embedded.host?.lowercased() ?? ""
                let embeddedReg = URLDisplayFormatter.splitHost(embeddedHost).registrableDomain.lowercased()
                if !embeddedReg.isEmpty && embeddedReg != outerRegistrableDomain {
                    return true
                }
            }
        }
        return false
    }

    private func extractHTTPURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
                return url
            }
        }
        if trimmed.contains("%"), let decoded = trimmed.removingPercentEncoding, decoded != trimmed {
            let decLower = decoded.lowercased()
            if decLower.hasPrefix("http://") || decLower.hasPrefix("https://"),
               let url = URL(string: decoded), let host = url.host, !host.isEmpty {
                return url
            }
        }
        return nil
    }

    // MARK: - Known Domain Check

    private func isDomainKnown(
        registrableDomain: String,
        rules: [RoutingRule],
        hasProfileHint: Bool,
        seenStore: SeenDomainStore?
    ) -> Bool {
        if hasProfileHint { return true }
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
        let hostTokens = Self.tokenizeASCII(host)
        for token in hostTokens {
            if let match = matchLureToken(token) { return match }
        }
        if !path.isEmpty {
            let pathTokens = Self.tokenizeASCII(path)
            for token in pathTokens {
                if let match = matchLureToken(token) { return match }
            }
        }
        return nil
    }

    private func matchLureToken(_ token: String) -> String? {
        guard token.count >= 3 else { return nil }
        if Self.credentialLureWords.contains(token) {
            return token
        }
        if token.count >= 6 {
            for lure in Self.longLureWords where token.count > lure.count {
                if token.hasPrefix(lure) || token.hasSuffix(lure) {
                    return lure
                }
            }
        }
        return nil
    }

    // MARK: - Static Helpers (Fast UTF-8 / Skeleton / Edit Distance)

    static func isIPAddress(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if host.contains(":") { return true } // IPv6 literal
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4 && labels.allSatisfy({ label in
            guard !label.isEmpty, label.count <= 3 else { return false }
            var value = 0
            for byte in label.utf8 {
                guard byte >= 48 && byte <= 57 else { return false }
                value = value * 10 + Int(byte - 48)
            }
            return value <= 255
        }) {
            return true
        }
        // Single integer or hex IPv4 literal (e.g. 2130706433, 0x7f000001)
        if labels.count == 1 {
            if host.hasPrefix("0x"), host.count > 2,
               host.dropFirst(2).utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) {
                return true
            }
            if host.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
                return true
            }
        }
        return false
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
            for scalar in lower.unicodeScalars {
                let mapped = unicodeConfusableMap[scalar.value] ?? scalar.value
                if mapped < 128 {
                    let byte = UInt8(mapped)
                    switch byte {
                    case 48: ascii.append(111)
                    case 49, 105: ascii.append(108)
                    default: ascii.append(byte)
                    }
                } else {
                    for b in String(scalar).utf8 { ascii.append(b) }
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

    /// Optimal string alignment (Damerau-Levenshtein) distance on byte arrays with early cutoff.
    static func damerauLevenshtein(_ a: [UInt8], _ b: [UInt8], maxDistance: Int) -> Int {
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

    private enum ScriptKind {
        case latin, cyrillic, greek, other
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
        // Latin lookalikes
        0x0131: 0x69, // ı -> i
        0x0261: 0x67, // ɡ -> g
        0x2113: 0x6C, // ℓ -> l
        0x0251: 0x61  // ɑ -> a
    ]

    private static func allowedDomains(for domain: String) -> Set<String> {
        switch domain {
        case "microsoft.com", "office.com", "live.com", "outlook.com":
            return microsoftOfficialDomains
        case "google.com":
            return ["google.com", "googleapis.com", "googleusercontent.com", "gstatic.com", "youtube.com", "youtu.be", "goo.gl", "google.dk"]
        case "apple.com", "icloud.com":
            return ["apple.com", "icloud.com", "me.com", "mac.com", "mzstatic.com"]
        case "paypal.com":
            return ["paypal.com", "paypal.me", "paypalobjects.com"]
        case "1password.com":
            return ["1password.com", "1password.ca", "1password.eu", "1passwordusercontent.com", "agilebits.com"]
        case "flysas.com":
            return ["flysas.com", "sas.dk", "sas.se", "sas.no", "sasgroup.net"]
        case "proton.me":
            return ["proton.me", "protonmail.com", "protonmail.ch", "pm.me"]
        case "mastercard.com":
            return ["mastercard.com", "mastercard.dk", "mastercard.us"]
        case "visa.com":
            return ["visa.com", "visa.dk", "visaeurope.com"]
        case "nets.eu":
            return ["nets.eu", "nexigroup.com", "dibs.dk"]
        case "e-boks.dk":
            return ["e-boks.dk", "eboks.dk", "e-boks.com"]
        case "nemlog-in.dk":
            return ["nemlog-in.dk", "nemlogin.dk"]
        case "danskebank.dk":
            return ["danskebank.dk", "danskebank.com", "danskebank.no", "danskebank.se", "danskebank.fi"]
        case "nordea.dk":
            return ["nordea.dk", "nordea.com", "nordea.se", "nordea.no", "nordea.fi"]
        case "mobilepay.dk":
            return ["mobilepay.dk", "mobilepay.no", "mobilepay.fi", "vippsmobilepay.com"]
        case "shopify.com":
            return ["shopify.com", "myshopify.com", "shopifyapps.com", "shopifycdn.com"]
        case "facebook.com", "instagram.com":
            return ["facebook.com", "fb.com", "fbcdn.net", "instagram.com", "cdninstagram.com", "meta.com", "messenger.com", "whatsapp.com"]
        case "linkedin.com":
            return ["linkedin.com", "lnkd.in", "licdn.com"]
        case "github.com":
            return ["github.com", "githubusercontent.com", "github.io", "github.dev", "githubassets.com"]
        case "cloudflare.com":
            return ["cloudflare.com", "cloudflareinsights.com", "cloudflarestatus.com"]
        case "1password.com":
            return ["1password.com", "1password.eu", "1password.ca", "agilebits.com"]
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
        default: return []
        }
    }
}
