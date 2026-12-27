import Foundation

struct RoutingRule: Codable, Equatable, Identifiable {
    var host: String
    var profileID: String
    var enabled: Bool = true
    var pathPrefix: String? = nil
    var matchKind: RoutingMatchKind? = nil
    var kind: RoutingMatchKind { matchKind ?? .host }
    var id: String { "\(kind.rawValue)|\(host)|\(pathPrefix ?? "")" }
}

enum RoutingMatchKind: String, Codable {
    case host, urlDomain, urlText, urlAccount
}

enum RuleError: LocalizedError, Equatable {
    case invalidHost, invalidAccount, invalidPathPrefix, duplicateHost, invalidProfile

    var errorDescription: String? {
        switch self {
        case .invalidHost: "Enter a valid web host or paste an http or https URL."
        case .invalidAccount: "Enter a valid email address such as name@example.com."
        case .invalidPathPrefix: "Enter a path beginning with /, such as /acme. Leave it empty for the whole host."
        case .duplicateHost: "A rule for this host and path prefix already exists."
        case .invalidProfile: "Choose an available browser profile."
        }
    }
}

enum URLAccountExtractor {
    private static let allowlistedParams: Set<String> = ["authuser", "login_hint", "email"]

    /// Identity and Workspace hosts where an unambiguous account parameter is trusted for auto-routing,
    /// independent of whether the phishing guard is toggled on. Excludes public hosting such as `sites.google.com`.
    static let trustedAutoRouteHosts: Set<String> = [
        "accounts.google.com",
        "mail.google.com",
        "drive.google.com",
        "docs.google.com",
        "sheets.google.com",
        "slides.google.com",
        "calendar.google.com",
        "meet.google.com",
        "console.cloud.google.com",
        "admin.google.com",
        "contacts.google.com",
        "chat.google.com",
        "forms.google.com",
        "keep.google.com",
        "photos.google.com",
        "analytics.google.com",
        "tagmanager.google.com",
        "search.google.com",
        "lookerstudio.google.com",
        "login.microsoftonline.com",
        "login.live.com",
        "outlook.office.com",
        "outlook.office365.com",
        "outlook.live.com",
        "teams.microsoft.com",
        "portal.azure.com"
    ]

    static func isTrustedAutoRouteHost(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let rawHost = url.host,
              let host = RuleRouting.normalizedHost(rawHost) else {
            return false
        }
        return trustedAutoRouteHosts.contains(host)
    }

    /// Extracts a single unambiguous normalized email from allowlisted query params (and one nested `continue` URL) on HTTPS links.
    /// Rejects conflicting emails or mixed numeric/malformed account selectors.
    static func extractAccount(from url: URL) -> String? {
        extractAccount(from: url, restrictToTrustedHosts: false)
    }

    /// Strict variant for smart-list learning/lookup and link history: requires both the outer URL host and any nested `continue` host
    /// to belong to `trustedAutoRouteHosts`, preventing open redirects or arbitrary sites from supplying account hints.
    static func extractTrustedAccount(from url: URL) -> String? {
        extractAccount(from: url, restrictToTrustedHosts: true)
    }

    private static func extractAccount(from url: URL, restrictToTrustedHosts: Bool) -> String? {
        guard url.scheme?.lowercased() == "https",
              let rawHost = url.host,
              let normalizedHost = RuleRouting.normalizedHost(rawHost),
              (!restrictToTrustedHosts || trustedAutoRouteHosts.contains(normalizedHost)),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              !items.isEmpty else {
            return nil
        }

        var accounts = Set<String>()
        var sawNonEmailSelector = false
        collectAllowlistedAccounts(from: items, into: &accounts, sawNonEmailSelector: &sawNonEmailSelector)
        guard !sawNonEmailSelector else { return nil }

        for item in items where item.name.lowercased() == "continue" {
            guard let rawContinue = item.value, !rawContinue.isEmpty,
                  let nestedURL = URL(string: rawContinue),
                  nestedURL.scheme?.lowercased() == "https",
                  let nestedRawHost = nestedURL.host,
                  let nestedNormalizedHost = RuleRouting.normalizedHost(nestedRawHost),
                  let nestedItems = URLComponents(url: nestedURL, resolvingAgainstBaseURL: false)?.queryItems else {
                continue
            }
            if restrictToTrustedHosts && !trustedAutoRouteHosts.contains(nestedNormalizedHost) {
                // Allow a benign OAuth continue URL with no account params, but reject any untrusted continue that carries an account selector.
                if nestedItems.contains(where: { allowlistedParams.contains($0.name.lowercased()) && !($0.value ?? "").isEmpty }) {
                    return nil
                }
                continue
            }
            collectAllowlistedAccounts(from: nestedItems, into: &accounts, sawNonEmailSelector: &sawNonEmailSelector)
            guard !sawNonEmailSelector else { return nil }
        }

        guard accounts.count == 1 else { return nil }
        return accounts.first
    }

    private static func collectAllowlistedAccounts(
        from items: [URLQueryItem],
        into accounts: inout Set<String>,
        sawNonEmailSelector: inout Bool
    ) {
        for item in items {
            guard allowlistedParams.contains(item.name.lowercased()),
                  let rawValue = item.value, !rawValue.isEmpty else {
                continue
            }
            if let normalized = RuleRouting.normalizedAccount(rawValue) {
                accounts.insert(normalized)
            } else {
                sawNonEmailSelector = true
                return
            }
        }
    }
}

private final class DomainRegexCache: @unchecked Sendable {
    static let shared = DomainRegexCache()
    private let lock = NSLock()
    private var cache: [String: NSRegularExpression] = [:]

    func regex(for domain: String) -> NSRegularExpression? {
        lock.lock()
        if let existing = cache[domain] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let escaped = NSRegularExpression.escapedPattern(for: domain)
        let pattern = "(?<![\\p{L}\\p{N}\\p{M}_-])" + escaped + "(?![\\p{L}\\p{N}\\p{M}_.。．｡-])"
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }

        lock.lock()
        cache[domain] = compiled
        lock.unlock()
        return compiled
    }
}

enum RuleRouting {
    static func normalizedPathPrefix(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("/"), value != "/", !value.contains("//"),
              !value.contains("?"), !value.contains("#"), !value.contains("%") else { return nil }
        let path = value.hasSuffix("/") ? String(value.dropLast()) : value
        guard path.split(separator: "/").allSatisfy({ segment in
            segment != "." && segment != ".." && !segment.isEmpty && segment.utf8.allSatisfy {
                ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) ||
                ($0 >= 48 && $0 <= 57) || [45, 46, 95, 126].contains($0)
            }
        }) else { return nil }
        return path
    }

    static func normalizedHost(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let candidate = value.contains("://") ? value : "https://\(value)"
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.user == nil, components.password == nil,
              let componentHost = components.host?.lowercased(),
              !componentHost.hasPrefix("."), !componentHost.hasSuffix(".."),
              let rawHost = Optional(componentHost.hasSuffix(".") ? String(componentHost.dropLast()) : componentHost),
              !rawHost.isEmpty, !rawHost.contains(".."), !rawHost.contains(":"),
              rawHost.count <= 253,
              rawHost.split(separator: ".").allSatisfy({ label in
                  label.count <= 63 && !label.isEmpty && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }
              }) else { return nil }
        return rawHost
    }

    static func normalizedAccount(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !value.contains("://"),
              !value.contains("/"),
              !value.contains("\\"),
              !value.contains("?"),
              !value.contains("#") else {
            return nil
        }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let local = String(parts[0])
        let domain = String(parts[1])

        guard !local.isEmpty, local.count <= 64,
              !local.hasPrefix("."), !local.hasSuffix("."), !local.contains(".."),
              local.utf8.allSatisfy({ byte in
                  (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) ||
                  byte == 46 || byte == 95 || byte == 43 || byte == 45
              }) else {
            return nil
        }

        guard !domain.isEmpty, domain.count <= 253, domain.contains("."),
              !domain.hasPrefix("."), !domain.hasSuffix("."), !domain.contains(".."),
              domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }
              }) else {
            return nil
        }

        return "\(local)@\(domain)"
    }

    static func normalizedPattern(_ input: String, for kind: RoutingMatchKind) -> String? {
        switch kind {
        case .urlAccount: normalizedAccount(input)
        case .host, .urlDomain, .urlText: normalizedHost(input)
        }
    }

    static func matchingRule(for url: URL, in rules: [RoutingRule]) -> RoutingRule? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, let normalized = normalizedHost(host) else { return nil }

        if scheme == "https",
           rules.contains(where: { $0.enabled && $0.kind == .urlAccount }),
           let account = URLAccountExtractor.extractAccount(from: url),
           let accountRule = rules.first(where: { $0.enabled && $0.kind == .urlAccount && $0.host == account }) {
            return accountRule
        }

        let path = url.path(percentEncoded: true)
        var safePrefixPathChecked = false
        var safePrefixPath = false

        var bestHostRule: RoutingRule?
        var bestPrefixLength = -1
        for rule in rules where rule.enabled && rule.kind == .host && rule.host == normalized {
            if let prefix = rule.pathPrefix {
                if !safePrefixPathChecked {
                    safePrefixPath = path.split(separator: "/").allSatisfy { segment in
                        guard let decoded = String(segment).removingPercentEncoding else { return false }
                        return decoded != "." && decoded != ".." && !decoded.contains("/") && !decoded.contains("\\")
                    }
                    safePrefixPathChecked = true
                }
                guard safePrefixPath, path == prefix || path.hasPrefix(prefix + "/") else { continue }
            }
            let prefixLength = rule.pathPrefix?.count ?? 0
            if bestHostRule == nil || prefixLength > bestPrefixLength {
                bestHostRule = rule
                bestPrefixLength = prefixLength
            }
        }
        if let bestHostRule { return bestHostRule }

        var decodedLowercasedChecked = false
        var decodedLowercased: String?
        func getDecodedLowercased() -> String? {
            if !decodedLowercasedChecked {
                decodedLowercased = url.absoluteString.removingPercentEncoding?.lowercased()
                decodedLowercasedChecked = true
            }
            return decodedLowercased
        }

        if rules.contains(where: { $0.enabled && $0.kind == .urlDomain }),
           let text = getDecodedLowercased() {
            let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for rule in rules where rule.enabled && rule.kind == .urlDomain {
                guard !rule.host.isEmpty, text.contains(rule.host),
                      let regex = DomainRegexCache.shared.regex(for: rule.host),
                      regex.firstMatch(in: text, range: fullRange) != nil else { continue }
                return rule
            }
        }

        if rules.contains(where: { $0.enabled && $0.kind == .urlText }) {
            let text = getDecodedLowercased() ?? url.absoluteString.lowercased()
            return rules.first { $0.enabled && $0.kind == .urlText && text.contains($0.host) }
        }
        return nil
    }

    static func availableProfile(for rule: RoutingRule, profiles: [BrowserProfile], directoryExists: (BrowserProfile) -> Bool = { profile in
        guard profile.browser != .safari, let directory = profile.directory, let state = profile.browser.localStateURL else { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: state.deletingLastPathComponent().appendingPathComponent(directory).path, isDirectory: &isDirectory) && isDirectory.boolValue
    }) -> BrowserProfile? {
        profiles.first { $0.id == rule.profileID && directoryExists($0) }
    }
}

struct RoutingDestination {
    let url: URL
    let isSafeLink: Bool
}

enum SafeLinkInspectionResult: Equatable {
    case notSafeLink
    case unwrapped(URL)
    case nonWebScheme(String)
    case unreadable
}

enum SafeLinkRouting {
    private static let outlookHost = "safelinks.protection.outlook.com"
    private static let teamsStaticSuffix = ".static.microsoft"
    private static let teamsLegacyHost = "statics.teams.cdn.office.net"
    private static let preferredJSONURLKeys = ["url", "targeturl", "u", "href", "link", "destination", "originalurl"]

    private enum ParsedInspectionTarget {
        case webURL(URL)
        case nonWebScheme(String)
    }

    static func destination(for original: URL) -> RoutingDestination? {
        guard let originalHost = original.host?.lowercased() else {
            return RoutingDestination(url: original, isSafeLink: false)
        }
        if isOutlookSafeLinkHost(originalHost) {
            return outlookDestination(for: original)
        }
        if isTeamsSafeLink(original, lowercasedHost: originalHost) {
            return teamsDestination(for: original)
        }
        return RoutingDestination(url: original, isSafeLink: false)
    }

    static func isGenuineSafeLinkWrapper(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else {
            return false
        }
        return isOutlookSafeLinkHost(host) || isTeamsSafeLink(url, lowercasedHost: host)
    }

    /// Permissively unwraps a genuine Outlook/Teams Safe Links wrapper for phishing inspection only.
    /// Allows non-root Outlook paths, case-insensitive `url`/`URL`, userinfo/IDN targets, and up to `maxHops` nested hops.
    static func inspect(for original: URL, maxHops: Int = 2) -> SafeLinkInspectionResult {
        guard isGenuineSafeLinkWrapper(original) else {
            return .notSafeLink
        }
        var current = original
        for _ in 0..<max(1, maxHops) {
            guard let host = current.host?.lowercased() else { return .unreadable }
            let parsed: ParsedInspectionTarget?
            if isOutlookSafeLinkHost(host) {
                parsed = outlookInspectionTarget(for: current)
            } else if isTeamsSafeLink(current, lowercasedHost: host) {
                parsed = teamsInspectionTarget(for: current)
            } else {
                return .unwrapped(current)
            }

            switch parsed {
            case .none:
                return .unreadable
            case .nonWebScheme(let scheme):
                return .nonWebScheme(scheme)
            case .webURL(let nextURL):
                if isGenuineSafeLinkWrapper(nextURL) {
                    current = nextURL
                } else {
                    return .unwrapped(nextURL)
                }
            }
        }
        return .unreadable
    }

    private static func outlookInspectionTarget(for original: URL) -> ParsedInspectionTarget? {
        guard let components = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else { return nil }
        let destinations = queryItems.filter { $0.name.lowercased() == "url" }
        guard destinations.count == 1,
              let value = destinations[0].value, !value.isEmpty else { return nil }
        return parseInspectionTarget(from: value)
    }

    private static func teamsInspectionTarget(for original: URL) -> ParsedInspectionTarget? {
        guard let components = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems, !queryItems.isEmpty else { return nil }

        let urlItems = queryItems.filter { $0.name.lowercased() == "url" }
        if !urlItems.isEmpty {
            guard urlItems.count == 1, let value = urlItems[0].value, !value.isEmpty else { return nil }
            return extractTeamsInspectionTarget(from: value)
        }

        let uItems = queryItems.filter { $0.name.lowercased() == "u" }
        if !uItems.isEmpty {
            guard uItems.count == 1, let value = uItems[0].value, !value.isEmpty else { return nil }
            return extractTeamsInspectionTarget(from: value)
        }

        for item in queryItems {
            guard let value = item.value, !value.isEmpty,
                  let target = extractTeamsInspectionTarget(from: value) else { continue }
            if case .webURL(let url) = target,
               item.name.lowercased() == "dest",
               url.path.lowercased().contains("geturlreputation") {
                continue
            }
            return target
        }
        return nil
    }

    private static func extractTeamsInspectionTarget(from rawValue: String) -> ParsedInspectionTarget? {
        if let direct = parseInspectionTarget(from: rawValue) {
            return direct
        }
        if let decodedData = decodeBase64(rawValue) {
            if let text = String(data: decodedData, encoding: .utf8),
               let target = parseInspectionTarget(from: text) {
                return target
            }
            if let object = try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any],
               let jsonTarget = extractInspectionTarget(fromDictionary: object, depth: 0) {
                return jsonTarget
            }
        }
        return nil
    }

    private static func extractInspectionTarget(fromDictionary dict: [String: Any], depth: Int) -> ParsedInspectionTarget? {
        guard depth <= 2 else { return nil }
        let lowercasedMap = Dictionary(
            dict.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        for key in preferredJSONURLKeys {
            if let value = lowercasedMap[key] as? String, let target = parseInspectionTarget(from: value) {
                return target
            }
        }
        for key in dict.keys.sorted() {
            if let value = dict[key] as? String, let target = parseInspectionTarget(from: value) {
                return target
            }
        }
        for key in dict.keys.sorted() {
            if let nested = dict[key] as? [String: Any],
               let target = extractInspectionTarget(fromDictionary: nested, depth: depth + 1) {
                return target
            }
        }
        return nil
    }

    private static func parseInspectionTarget(from rawValue: String) -> ParsedInspectionTarget? {
        if let direct = parseSingleInspectionTarget(rawValue) {
            return direct
        }
        if rawValue.contains("%"),
           let decoded = rawValue.removingPercentEncoding,
           decoded != rawValue {
            return parseSingleInspectionTarget(decoded)
        }
        return nil
    }

    private static func parseSingleInspectionTarget(_ value: String) -> ParsedInspectionTarget? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let prefix = trimmed[..<colonIndex]
            let isValidScheme = !prefix.isEmpty
                && (prefix.first?.isASCII == true && prefix.first?.isLetter == true)
                && prefix.utf8.allSatisfy { byte in
                    (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) ||
                    (byte >= 48 && byte <= 57) || byte == 43 || byte == 45 || byte == 46
                }
            if isValidScheme {
                let scheme = prefix.lowercased()
                if scheme != "http" && scheme != "https" {
                    return .nonWebScheme(scheme)
                }
            }
        }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return .webURL(url)
    }

    private static func outlookDestination(for original: URL) -> RoutingDestination? {
        guard original.scheme?.lowercased() == "https",
              original.user == nil, original.password == nil,
              original.port == nil || original.port == 443,
              original.path.isEmpty || original.path == "/",
              let components = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else { return nil }
        let destinations = queryItems.filter { $0.name.lowercased() == "url" }
        guard destinations.count == 1, destinations[0].name == "url",
              let value = destinations[0].value,
              let target = validatedTargetURL(from: value) else { return nil }
        return RoutingDestination(url: target, isSafeLink: true)
    }

    private static func teamsDestination(for original: URL) -> RoutingDestination? {
        guard original.scheme?.lowercased() == "https",
              original.user == nil, original.password == nil,
              original.port == nil || original.port == 443,
              let components = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems, !queryItems.isEmpty else { return nil }

        let urlItems = queryItems.filter { $0.name.lowercased() == "url" }
        if !urlItems.isEmpty {
            guard urlItems.count == 1,
                  let value = urlItems[0].value, !value.isEmpty,
                  let target = extractTeamsTargetURL(from: value) else { return nil }
            return RoutingDestination(url: target, isSafeLink: true)
        }

        let uItems = queryItems.filter { $0.name.lowercased() == "u" }
        if !uItems.isEmpty {
            guard uItems.count == 1,
                  let value = uItems[0].value, !value.isEmpty,
                  let target = extractTeamsTargetURL(from: value) else { return nil }
            return RoutingDestination(url: target, isSafeLink: true)
        }

        for item in queryItems {
            guard let value = item.value, !value.isEmpty,
                  let target = extractTeamsTargetURL(from: value) else { continue }
            if item.name.lowercased() == "dest" && target.path.lowercased().contains("geturlreputation") {
                continue
            }
            return RoutingDestination(url: target, isSafeLink: true)
        }

        return nil
    }

    private static func extractTeamsTargetURL(from rawValue: String) -> URL? {
        if let direct = validatedTargetURL(from: rawValue) {
            return direct
        }
        if rawValue.contains("%"),
           let decoded = rawValue.removingPercentEncoding,
           decoded != rawValue,
           let target = validatedTargetURL(from: decoded) {
            return target
        }
        if let decodedData = decodeBase64(rawValue) {
            if let text = String(data: decodedData, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let target = validatedTargetURL(from: trimmed) {
                    return target
                }
                if trimmed.contains("%"),
                   let percentDecoded = trimmed.removingPercentEncoding,
                   percentDecoded != trimmed,
                   let target = validatedTargetURL(from: percentDecoded) {
                    return target
                }
            }
            if let jsonTarget = extractTargetURLFromJSON(decodedData) {
                return jsonTarget
            }
        }
        return nil
    }

    private static func decodeBase64(_ input: String) -> Data? {
        guard input.count >= 8, input.utf8.allSatisfy({ byte in
            (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) ||
            (byte >= 48 && byte <= 57) || byte == 43 || byte == 47 ||
            byte == 45 || byte == 95 || byte == 61
        }) else { return nil }
        var normalized = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            normalized += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: normalized)
    }

    private static func extractTargetURLFromJSON(_ data: Data) -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return extractTargetURL(fromDictionary: object, depth: 0)
    }

    private static func extractTargetURL(fromDictionary dict: [String: Any], depth: Int) -> URL? {
        guard depth <= 2 else { return nil }
        let lowercasedMap = Dictionary(
            dict.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        for key in preferredJSONURLKeys {
            if let value = lowercasedMap[key] as? String, let target = extractJSONStringTarget(value) {
                return target
            }
        }
        for key in dict.keys.sorted() {
            if let value = dict[key] as? String, let target = extractJSONStringTarget(value) {
                return target
            }
        }
        for key in dict.keys.sorted() {
            if let nested = dict[key] as? [String: Any],
               let target = extractTargetURL(fromDictionary: nested, depth: depth + 1) {
                return target
            }
        }
        return nil
    }

    private static func extractJSONStringTarget(_ value: String) -> URL? {
        if let direct = validatedTargetURL(from: value) { return direct }
        if value.contains("%"),
           let decoded = value.removingPercentEncoding,
           decoded != value {
            return validatedTargetURL(from: decoded)
        }
        return nil
    }

    private static func validatedTargetURL(from value: String) -> URL? {
        guard !value.isEmpty, validTargetText(value),
              let target = URL(string: value),
              let scheme = target.scheme?.lowercased(), ["http", "https"].contains(scheme),
              target.user == nil, target.password == nil,
              let targetHost = target.host, RuleRouting.normalizedHost(targetHost) != nil,
              !isOutlookSafeLinkHost(targetHost.lowercased()),
              !isTeamsSafeLink(target, lowercasedHost: targetHost.lowercased()) else { return nil }
        return target
    }

    private static func validTargetText(_ value: String) -> Bool {
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        let bytes = Array(value.utf8)
        for index in bytes.indices where bytes[index] == 37 {
            guard index + 2 < bytes.count,
                  bytes[(index + 1)...(index + 2)].allSatisfy({
                      ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
                  }) else { return false }
        }
        return true
    }

    private static func isOutlookSafeLinkHost(_ candidate: String) -> Bool {
        guard let normalized = RuleRouting.normalizedHost(candidate), normalized == candidate else { return false }
        return normalized == outlookHost || normalized.hasSuffix("." + outlookHost)
    }

    private static func isTeamsSafeLinkHost(_ candidate: String) -> Bool {
        guard let normalized = RuleRouting.normalizedHost(candidate), normalized == candidate else { return false }
        return normalized == teamsLegacyHost || normalized.hasSuffix(teamsStaticSuffix)
    }

    private static func isTeamsSafeLink(_ url: URL, lowercasedHost: String) -> Bool {
        guard isTeamsSafeLinkHost(lowercasedHost) else { return false }
        let path = url.path.lowercased()
        return path.contains("/safelinks/") && path.contains("atp-safelinks.html")
    }
}

struct AddRuleArguments: Equatable {
    let host: String
    let pathPrefix: String?
    let profileID: String
    let matchKind: RoutingMatchKind?

    static func parse(_ arguments: [String]) -> AddRuleArguments? {
        guard let first = arguments.first else { return nil }
        var profileID: String?
        var pathPrefix: String?
        var matchKind: RoutingMatchKind?
        var index = 1
        while index < arguments.count {
            switch arguments[index] {
            case "--url-domain":
                guard matchKind == nil else { return nil }
                matchKind = .urlDomain
                index += 1
                continue
            case "--url-text":
                guard matchKind == nil else { return nil }
                matchKind = .urlText
                index += 1
                continue
            case "--url-account":
                guard matchKind == nil else { return nil }
                matchKind = .urlAccount
                index += 1
                continue
            default:
                break
            }
            guard index + 1 < arguments.count else { return nil }
            switch arguments[index] {
            case "--profile":
                guard profileID == nil, BrowserProfile.validID(arguments[index + 1]) else { return nil }
                profileID = arguments[index + 1]
            case "--path-prefix":
                guard pathPrefix == nil, let normalized = RuleRouting.normalizedPathPrefix(arguments[index + 1]) else { return nil }
                pathPrefix = normalized
            default: return nil
            }
            index += 2
        }
        guard let profileID else { return nil }
        let effectiveKind = matchKind ?? .host
        guard effectiveKind == .host || pathPrefix == nil else { return nil }
        guard let host = RuleRouting.normalizedPattern(first, for: effectiveKind) else { return nil }
        return AddRuleArguments(host: host, pathPrefix: pathPrefix, profileID: profileID, matchKind: matchKind)
    }
}

private struct LossyRoutingRule: Decodable {
    let rule: RoutingRule?

    init(from decoder: Decoder) throws {
        rule = try? RoutingRule(from: decoder)
    }
}

final class RoutingRuleStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "routingRules.v1"
    private let lock = NSLock()
    private var hasCache = false
    private var cachedData: Data?
    private var cachedRules: [RoutingRule] = []

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> [RoutingRule] {
        let data = defaults.data(forKey: key)
        lock.lock()
        if hasCache && data == cachedData {
            let cached = cachedRules
            lock.unlock()
            return cached
        }
        lock.unlock()

        let loaded: [RoutingRule]
        if let data, let decoded = try? JSONDecoder().decode([LossyRoutingRule].self, from: data) {
            var seen = Set<String>()
            loaded = decoded.compactMap(\.rule).filter { rule in
                guard RuleRouting.normalizedPattern(rule.host, for: rule.kind) == rule.host,
                      (rule.kind == .host || rule.pathPrefix == nil),
                      rule.pathPrefix.map({ RuleRouting.normalizedPathPrefix($0) == $0 }) ?? true,
                      BrowserProfile.validID(rule.profileID), !seen.contains(rule.id) else { return false }
                seen.insert(rule.id)
                return true
            }
        } else {
            loaded = []
        }

        lock.lock()
        cachedData = data
        cachedRules = loaded
        hasCache = true
        lock.unlock()
        return loaded
    }

    func save(_ rules: [RoutingRule]) throws {
        var seen = Set<String>()
        for rule in rules {
            guard RuleRouting.normalizedPattern(rule.host, for: rule.kind) == rule.host else {
                throw rule.kind == .urlAccount ? RuleError.invalidAccount : RuleError.invalidHost
            }
            guard rule.kind == .host || rule.pathPrefix == nil else { throw RuleError.invalidPathPrefix }
            guard rule.pathPrefix.map({ RuleRouting.normalizedPathPrefix($0) == $0 }) ?? true else { throw RuleError.invalidPathPrefix }
            guard BrowserProfile.validID(rule.profileID) else { throw RuleError.invalidProfile }
            guard seen.insert(rule.id).inserted else { throw RuleError.duplicateHost }
        }
        let encoded = try JSONEncoder().encode(rules)
        defaults.set(encoded, forKey: key)
        lock.lock()
        cachedData = encoded
        cachedRules = rules
        hasCache = true
        lock.unlock()
    }

    func invalidateCache() {
        lock.lock()
        hasCache = false
        cachedData = nil
        cachedRules = []
        lock.unlock()
    }
}
