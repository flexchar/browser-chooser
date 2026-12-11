import AppKit
import Foundation

struct MailtoLink: Equatable, Sendable {
    let originalURL: URL
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String?
    let body: String?

    var copyableAddresses: String {
        to.joined(separator: ", ")
    }

    static func parse(_ url: URL) -> MailtoLink? {
        guard url.scheme?.lowercased() == "mailto",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var toList = parseAddressList(components.path)
        var ccList: [String] = []
        var bccList: [String] = []
        var subject: String?
        var body: String?

        for item in components.queryItems ?? [] {
            guard let value = item.value else { continue }
            switch item.name.lowercased() {
            case "to":
                appendUnique(parseAddressList(value), into: &toList)
            case "cc":
                appendUnique(parseAddressList(value), into: &ccList)
            case "bcc":
                appendUnique(parseAddressList(value), into: &bccList)
            case "subject":
                if subject == nil, !value.isEmpty { subject = value }
            case "body":
                if body == nil, !value.isEmpty { body = value }
            default:
                break
            }
        }

        return MailtoLink(
            originalURL: url,
            to: toList,
            cc: ccList,
            bcc: bccList,
            subject: subject,
            body: body
        )
    }

    func gmailComposeURL(authUser: String = MailtoConfiguration.gmailAuthUser) -> URL {
        var pairs: [(String, String)] = [
            ("authuser", authUser),
            ("view", "cm"),
            ("fs", "1")
        ]
        if !to.isEmpty { pairs.append(("to", to.joined(separator: ","))) }
        if let subject, !subject.isEmpty { pairs.append(("su", subject)) }
        if let body, !body.isEmpty { pairs.append(("body", body)) }
        if !cc.isEmpty { pairs.append(("cc", cc.joined(separator: ","))) }
        if !bcc.isEmpty { pairs.append(("bcc", bcc.joined(separator: ","))) }

        let encodedQuery = pairs
            .map { "\($0.0)=\(Self.percentEncodeQueryValue($0.1))" }
            .joined(separator: "&")

        var components = URLComponents()
        components.scheme = "https"
        components.host = "mail.google.com"
        components.path = "/mail/"
        components.percentEncodedQuery = encodedQuery
        return components.url!
    }

    static func percentEncodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? value
    }

    static func extractAddress(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.lastIndex(of: "<"),
              let close = trimmed.lastIndex(of: ">"),
              open < close else {
            return trimmed
        }
        let inside = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
        return inside.contains("@") ? inside : trimmed
    }

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func parseAddressList(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for character in raw {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" && inQuotes {
                current.append(character)
                escaped = true
            } else if character == "\"" {
                inQuotes.toggle()
                current.append(character)
            } else if character == "," && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)

        var result: [String] = []
        appendUnique(parts.map(extractAddress).filter { !$0.isEmpty }, into: &result)
        return result
    }

    private static func appendUnique(_ candidates: [String], into target: inout [String]) {
        var seen = Set(target.map { $0.lowercased() })
        for item in candidates {
            let key = item.lowercased()
            if seen.insert(key).inserted {
                target.append(item)
            }
        }
    }
}

enum MailtoConfiguration {
    static let protonMailPath = "/Applications/Proton Mail.app"
    static let appleMailBundleID = "com.apple.mail"
    static let outlookPath = "/Applications/Microsoft Outlook.app"
    // Local only, so the public repo carries no account: defaults write dk.lvc.browserchooser gmailAuthUser you@example.com
    static var gmailAuthUser: String { UserDefaults.standard.string(forKey: "gmailAuthUser") ?? "0" }
    static let gmailEdgeProfile = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
}

struct MailtoAvailability: Equatable, Sendable {
    let protonMailURL: URL?
    let appleMailURL: URL?
    let edgeAvailable: Bool
    let outlookURL: URL?

    @MainActor static func detect(
        fileManager: FileManager = .default,
        assetCache: AppAssetCache = .shared
    ) -> MailtoAvailability {
        let protonURL = existingAppURL(atPath: MailtoConfiguration.protonMailPath, fileManager: fileManager)
        let appleURL = assetCache.appURL(forBundleIdentifier: MailtoConfiguration.appleMailBundleID)
        let edgeAvailable = assetCache.isAvailable(bundleIdentifier: BrowserKind.edge.bundleIdentifier)
        let outlookURL = existingAppURL(atPath: MailtoConfiguration.outlookPath, fileManager: fileManager)
        return MailtoAvailability(
            protonMailURL: protonURL,
            appleMailURL: appleURL,
            edgeAvailable: edgeAvailable,
            outlookURL: outlookURL
        )
    }

    private static func existingAppURL(atPath path: String, fileManager: FileManager) -> URL? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: path)
    }
}

enum MailtoDestination: Equatable, Sendable {
    case copyAddress
    case protonMail(appURL: URL)
    case appleMail(appURL: URL)
    case gmailInEdge
    case outlook(appURL: URL)

    var title: String {
        switch self {
        case .copyAddress: "Copy address"
        case .protonMail: "Proton Mail"
        case .appleMail: "Apple Mail"
        case .gmailInEdge: "Gmail"
        case .outlook: "Outlook"
        }
    }

    var subtitle: String? {
        switch self {
        case .copyAddress: "↩"
        case .protonMail: nil
        case .appleMail: nil
        case .gmailInEdge: "Edge"
        case .outlook: "JOE"
        }
    }

    var displayName: String {
        switch self {
        case .copyAddress: "Copy address"
        case .protonMail: "Proton Mail"
        case .appleMail: "Apple Mail"
        case .gmailInEdge: "Gmail - Edge"
        case .outlook: "Outlook - JOE"
        }
    }
}

enum MailtoPresentation {
    static func destinations(for mailto: MailtoLink, availability: MailtoAvailability) -> [MailtoDestination] {
        var items: [MailtoDestination] = []
        if !mailto.to.isEmpty {
            items.append(.copyAddress)
        }
        if let proton = availability.protonMailURL {
            items.append(.protonMail(appURL: proton))
        }
        if let apple = availability.appleMailURL {
            items.append(.appleMail(appURL: apple))
        }
        if availability.edgeAvailable {
            items.append(.gmailInEdge)
        }
        if let outlook = availability.outlookURL {
            items.append(.outlook(appURL: outlook))
        }
        return items
    }
}

enum MailtoLauncher {
    typealias OpenWithApp = @MainActor (URL, URL, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    typealias WritePasteboard = @MainActor (String) -> Void

    @MainActor static func openWithApp(_ url: URL, appURL: URL, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        if #available(macOS 14.0, *), let bundleID = Bundle(url: appURL)?.bundleIdentifier {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error { completion(.failure(error)) }
                else { completion(.success(())) }
            }
        }
    }

    @MainActor static func writePasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @MainActor static func open(_ mailto: MailtoLink,
                                in destination: MailtoDestination,
                                browserOpener: AppDelegate.OpenBrowser,
                                appOpener: OpenWithApp = openWithApp,
                                pasteboardWriter: WritePasteboard = writePasteboard,
                                completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        switch destination {
        case .copyAddress:
            pasteboardWriter(mailto.copyableAddresses)
            completion(.success(()))
        case .protonMail(let appURL), .appleMail(let appURL), .outlook(let appURL):
            appOpener(mailto.originalURL, appURL, completion)
        case .gmailInEdge:
            let composeURL = mailto.gmailComposeURL()
            browserOpener(composeURL, MailtoConfiguration.gmailEdgeProfile, completion)
        }
    }
}
