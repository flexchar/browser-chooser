import Foundation

struct HostDisplayParts: Equatable, Sendable {
    let prefix: String
    let registrableDomain: String
    let suffix: String

    var fullText: String { prefix + registrableDomain + suffix }
}

struct HeaderDisplay: Equatable, Sendable {
    enum Primary: Equatable, Sendable {
        case host(HostDisplayParts)
        case recipients(displayed: String, overflowCount: Int)
        case plain(String)

        var text: String {
            switch self {
            case .host(let parts): parts.registrableDomain + parts.suffix
            case .recipients(let displayed, let overflowCount):
                overflowCount > 0 ? "\(displayed) +\(overflowCount)" : displayed
            case .plain(let value): value
            }
        }

        var isHostStyle: Bool {
            if case .host = self { return true }
            return false
        }
    }

    let primary: Primary
    let detail: String?
    let queryParamCount: Int
    let isWrapped: Bool
    let tooltip: String

    init(
        primary: Primary,
        detail: String?,
        queryParamCount: Int = 0,
        isWrapped: Bool,
        tooltip: String
    ) {
        self.primary = primary
        self.detail = detail
        self.queryParamCount = queryParamCount
        self.isWrapped = isWrapped
        self.tooltip = tooltip
    }

    var queryParamChipText: String? {
        guard queryParamCount > 0 else { return nil }
        return queryParamCount == 1 ? "+1 param" : "+\(queryParamCount) params"
    }

    var hasDetailLine: Bool { detail != nil || queryParamCount > 0 }
}

enum URLDisplayFormatter {
    private static let commonSecondLevelPublicSuffixes: Set<String> = [
        "co", "com", "net", "org", "gov", "edu", "ac", "ltd", "plc", "or", "ne"
    ]
    private static let explicitTwoPartPublicSuffixes: Set<String> = [
        "me.uk"
    ]

    private static func isTwoPartPublicSuffix(secondLast: String, last: String) -> Bool {
        if last.count == 2,
           last.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }),
           commonSecondLevelPublicSuffixes.contains(secondLast) {
            return true
        }
        return explicitTwoPartPublicSuffixes.contains("\(secondLast).\(last)")
    }

    static func splitHost(_ host: String, port: Int? = nil) -> HostDisplayParts {
        let portSuffix = port.map { ":\($0)" } ?? ""
        let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard !trimmed.isEmpty, !trimmed.contains(":") else {
            return HostDisplayParts(prefix: "", registrableDomain: trimmed, suffix: portSuffix)
        }
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2, !isIPv4(labels) else {
            return HostDisplayParts(prefix: "", registrableDomain: trimmed, suffix: portSuffix)
        }
        let secondLast = labels[labels.count - 2].lowercased()
        let last = labels[labels.count - 1].lowercased()
        let registrableCount = (labels.count >= 3 && isTwoPartPublicSuffix(secondLast: secondLast, last: last)) ? 3 : 2
        let splitIndex = labels.count - registrableCount
        if splitIndex <= 0 {
            return HostDisplayParts(prefix: "", registrableDomain: trimmed, suffix: portSuffix)
        }
        let prefix = labels[..<splitIndex].joined(separator: ".") + "."
        let registrable = labels[splitIndex...].joined(separator: ".")
        return HostDisplayParts(prefix: prefix, registrableDomain: registrable, suffix: portSuffix)
    }

    static func formatRecipients(
        _ recipients: [String],
        maxVisible: Int = 2,
        maxLength: Int = 30
    ) -> (displayed: String, overflowCount: Int) {
        guard let first = recipients.first else {
            return ("", 0)
        }
        guard recipients.count > 1, maxVisible > 1 else {
            return (first, max(0, recipients.count - 1))
        }
        var shown = [first]
        let limit = min(recipients.count, maxVisible)
        for index in 1..<limit {
            let candidate = (shown + [recipients[index]]).joined(separator: ", ")
            let remainingAfter = recipients.count - (shown.count + 1)
            let suffixLength = remainingAfter > 0 ? " +\(remainingAfter)".count : 0
            if candidate.count + suffixLength <= maxLength {
                shown.append(recipients[index])
            } else {
                break
            }
        }
        return (shown.joined(separator: ", "), recipients.count - shown.count)
    }

    static func header(for url: URL, issues: [String] = []) -> HeaderDisplay {
        if url.isFileURL {
            let parentPath = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            let detail = parentPath.isEmpty ? nil : parentPath
            let tooltip = ([url.path] + issues).joined(separator: "\n")
            return HeaderDisplay(primary: .plain(url.lastPathComponent), detail: detail, isWrapped: false, tooltip: tooltip)
        }

        let safeLink = SafeLinkRouting.destination(for: url)
        let displayURL = safeLink?.url ?? url
        let isWrapped = safeLink?.isSafeLink ?? false

        let components = URLComponents(url: displayURL, resolvingAgainstBaseURL: false)
        let queryParamCount = queryParameterCount(from: components)
        let collapsedPath = components.flatMap { formattedPath($0.path) }

        let primary: HeaderDisplay.Primary
        let detail: String?
        if let rawHost = displayURL.host(percentEncoded: false), !rawHost.isEmpty {
            let port = nonDefaultPort(for: displayURL)
            let parts = splitHost(rawHost, port: port)
            primary = .host(parts)

            let hasSubdomain = !parts.prefix.isEmpty
            let hasPath = collapsedPath != nil
            let hasQuery = queryParamCount > 0
            if hasSubdomain || hasPath || hasQuery {
                detail = parts.fullText + (collapsedPath ?? "")
            } else {
                detail = nil
            }
        } else {
            primary = .plain(URLRouter.hostLabel(for: displayURL))
            detail = collapsedPath
        }

        var tooltipLines: [String] = []
        if isWrapped {
            tooltipLines.append(displayURL.absoluteString)
            tooltipLines.append("Wrapped via Safe Link: \(url.absoluteString)")
        } else {
            tooltipLines.append(url.absoluteString)
        }
        tooltipLines.append(contentsOf: issues)

        return HeaderDisplay(
            primary: primary,
            detail: detail,
            queryParamCount: queryParamCount,
            isWrapped: isWrapped,
            tooltip: tooltipLines.joined(separator: "\n")
        )
    }

    static func header(for mailto: MailtoLink) -> HeaderDisplay {
        let primary: HeaderDisplay.Primary
        if mailto.to.isEmpty {
            primary = .plain("(no recipient)")
        } else {
            let formatted = formatRecipients(mailto.to)
            primary = .recipients(displayed: formatted.displayed, overflowCount: formatted.overflowCount)
        }

        let detail = mailto.subject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyDetail = (detail?.isEmpty == false) ? detail : nil

        var tooltipLines: [String] = []
        if !mailto.to.isEmpty { tooltipLines.append("To: \(mailto.to.joined(separator: ", "))") }
        if !mailto.cc.isEmpty { tooltipLines.append("Cc: \(mailto.cc.joined(separator: ", "))") }
        if !mailto.bcc.isEmpty { tooltipLines.append("Bcc: \(mailto.bcc.joined(separator: ", "))") }
        if let nonEmptyDetail { tooltipLines.append("Subject: \(nonEmptyDetail)") }
        if tooltipLines.isEmpty { tooltipLines.append(mailto.originalURL.absoluteString) }

        return HeaderDisplay(primary: primary, detail: nonEmptyDetail, isWrapped: false, tooltip: tooltipLines.joined(separator: "\n"))
    }

    static func formattedPath(_ rawPath: String) -> String? {
        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawSegments.isEmpty else { return nil }
        var collapsed: [String] = []
        collapsed.reserveCapacity(rawSegments.count)
        for segment in rawSegments {
            if isTokenLikePathSegment(segment) {
                if collapsed.last != "…" {
                    collapsed.append("…")
                }
            } else {
                collapsed.append(segment)
            }
        }
        return "/" + collapsed.joined(separator: "/")
    }

    static func isTokenLikePathSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty,
              segment.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }

        if isUUID(segment) { return true }

        if segment.count >= 24 {
            let dotParts = segment.split(separator: ".", omittingEmptySubsequences: false)
            if dotParts.count == 3 && dotParts.allSatisfy({ !$0.isEmpty && isBase64URLChars($0) }) {
                return true
            }
        }

        if segment.count >= 16 && isBase64OrURLChars(segment) {
            if segment.hasSuffix("=") || segment.contains("+") {
                return true
            }
        }

        guard segment.count >= 24 else { return false }

        if !segment.contains("-") && !segment.contains(".") && isBase64OrURLChars(segment) {
            return true
        }

        if isBase64OrURLChars(segment) {
            var hasUpper = false
            var hasLower = false
            var digitCount = 0
            var hasUnderscore = false
            for byte in segment.utf8 {
                if byte >= 65 && byte <= 90 { hasUpper = true }
                else if byte >= 97 && byte <= 122 { hasLower = true }
                else if byte >= 48 && byte <= 57 { digitCount += 1 }
                else if byte == 95 { hasUnderscore = true }
            }
            let hasLongChunk = segment.split(separator: "-").contains { $0.count >= 16 }
            if (hasUpper && hasLower && digitCount > 0) ||
                (hasUnderscore && (hasUpper || digitCount >= 4)) ||
                digitCount >= 6 ||
                hasLongChunk {
                return true
            }
        }

        return false
    }

    private static func queryParameterCount(from components: URLComponents?) -> Int {
        guard let items = components?.queryItems, !items.isEmpty else { return 0 }
        return items.filter { !($0.name.isEmpty && ($0.value?.isEmpty ?? true)) }.count
    }

    private static func isUUID(_ segment: String) -> Bool {
        guard segment.count == 36 else { return false }
        let bytes = Array(segment.utf8)
        let dashIndices: Set<Int> = [8, 13, 18, 23]
        for (index, byte) in bytes.enumerated() {
            if dashIndices.contains(index) {
                if byte != 45 { return false }
            } else {
                let isHex = (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 70) || (byte >= 97 && byte <= 102)
                if !isHex { return false }
            }
        }
        return true
    }

    private static func isBase64URLChars<S: StringProtocol>(_ value: S) -> Bool {
        value.utf8.allSatisfy { byte in
            (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) ||
            (byte >= 48 && byte <= 57) || byte == 45 || byte == 95
        }
    }

    private static func isBase64OrURLChars(_ value: String) -> Bool {
        value.utf8.allSatisfy { byte in
            (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) ||
            (byte >= 48 && byte <= 57) || byte == 43 || byte == 45 ||
            byte == 95 || byte == 61
        }
    }

    private static func nonDefaultPort(for url: URL) -> Int? {
        guard let port = url.port else { return nil }
        let scheme = url.scheme?.lowercased()
        if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) { return nil }
        return port
    }

    private static func isIPv4(_ labels: [String]) -> Bool {
        labels.count == 4 && labels.allSatisfy { label in
            guard !label.isEmpty, let value = Int(label), value >= 0, value <= 255 else { return false }
            return label.allSatisfy(\.isNumber)
        }
    }
}
