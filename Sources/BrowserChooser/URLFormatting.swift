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
            case .host(let parts): parts.fullText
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
    let isWrapped: Bool
    let tooltip: String

    var hasDetailLine: Bool { detail != nil }
}

enum URLDisplayFormatter {
    private static let twoPartPublicSuffixes: Set<String> = [
        "ac.uk", "co.id", "co.il", "co.in", "co.jp", "co.ke", "co.kr", "co.nz",
        "co.th", "co.uk", "co.za", "com.ar", "com.au", "com.bd", "com.br", "com.cn",
        "com.co", "com.eg", "com.es", "com.hk", "com.mx", "com.my", "com.ng", "com.pe",
        "com.ph", "com.pk", "com.pl", "com.sa", "com.sg", "com.tr", "com.tw", "com.ua",
        "com.ve", "com.vn", "gov.uk", "me.uk", "ne.jp", "net.au", "or.jp", "org.au", "org.uk"
    ]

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
        let lastTwo = labels.suffix(2).joined(separator: ".").lowercased()
        let registrableCount = (labels.count >= 3 && twoPartPublicSuffixes.contains(lastTwo)) ? 3 : 2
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

        let primary: HeaderDisplay.Primary
        if let rawHost = displayURL.host(percentEncoded: false), !rawHost.isEmpty {
            let port = nonDefaultPort(for: displayURL)
            primary = .host(splitHost(rawHost, port: port))
        } else {
            primary = .plain(URLRouter.hostLabel(for: displayURL))
        }

        let detail = formattedPathAndQuery(for: displayURL)

        var tooltipLines: [String] = []
        if isWrapped {
            tooltipLines.append(displayURL.absoluteString)
            tooltipLines.append("Wrapped via Safe Link: \(url.absoluteString)")
        } else {
            tooltipLines.append(url.absoluteString)
        }
        tooltipLines.append(contentsOf: issues)

        return HeaderDisplay(primary: primary, detail: detail, isWrapped: isWrapped, tooltip: tooltipLines.joined(separator: "\n"))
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

    private static func formattedPathAndQuery(for url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let rawPath = components.path
        let rawQuery = components.percentEncodedQuery.map { $0.removingPercentEncoding ?? $0 }
        let rawFragment = components.percentEncodedFragment.map { $0.removingPercentEncoding ?? $0 }

        let hasMeaningfulPath = !rawPath.isEmpty && rawPath != "/"
        let hasQuery = rawQuery.map { !$0.isEmpty } ?? false
        let hasFragment = rawFragment.map { !$0.isEmpty } ?? false
        guard hasMeaningfulPath || hasQuery || hasFragment else { return nil }

        var result = hasMeaningfulPath ? rawPath : ""
        if let rawQuery, !rawQuery.isEmpty { result += "?\(rawQuery)" }
        if let rawFragment, !rawFragment.isEmpty { result += "#\(rawFragment)" }
        return result.isEmpty ? nil : result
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
