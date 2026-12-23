import Foundation

enum BrowserKind: String, CaseIterable, Sendable {
    case chrome
    case edge
    case safari

    var displayName: String {
        switch self {
        case .chrome: "Chrome"
        case .edge: "Edge"
        case .safari: "Safari"
        }
    }

    var applicationName: String? {
        switch self {
        case .chrome: "Google Chrome"
        case .edge: "Microsoft Edge"
        case .safari: nil
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .chrome: "com.google.Chrome"
        case .edge: "com.microsoft.edgemac"
        case .safari: "com.apple.Safari"
        }
    }

    var localStateURL: URL? {
        let library = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        switch self {
        case .chrome: return library.appendingPathComponent("Google/Chrome/Local State")
        case .edge: return library.appendingPathComponent("Microsoft Edge/Local State")
        case .safari: return nil
        }
    }
}

struct BrowserLaunchRequest: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]

    /// A running Chromium browser gets the link from its own binary, which hands it to the open instance with the
    /// profile flag. `open -n` went through LaunchServices to start a second app instance and sometimes stalled for seconds.
    init(url: URL, profile: BrowserProfile, runningExecutable: String? = nil) {
        let chromiumArguments = ["--profile-directory=\(profile.directory ?? "Default")", url.absoluteString]
        if profile.browser == .safari {
            executablePath = "/usr/bin/open"
            arguments = ["-b", profile.browser.bundleIdentifier, url.absoluteString]
        } else if let runningExecutable {
            executablePath = runningExecutable
            arguments = chromiumArguments
        } else {
            executablePath = "/usr/bin/open"
            arguments = ["-b", profile.browser.bundleIdentifier, "--args"] + chromiumArguments
        }
    }
}

struct BrowserProfile: Identifiable, Equatable, Sendable {
    let browser: BrowserKind
    let directory: String?
    let name: String

    var id: String { "\(browser.rawValue):\(directory ?? "safari")" }
    var displayName: String {
        if id == "edge:Default" { return "Edge - Personal" }
        return browser == .safari ? name : "\(browser.displayName) - \(name)"
    }

    var menuName: String { id == "edge:Default" ? "Personal" : name }

    static func validID(_ id: String) -> Bool {
        if id == "safari:safari" { return true }
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && ["chrome", "edge"].contains(String(parts[0])) &&
            !parts[1].isEmpty && !parts[1].contains("/") && !parts[1].contains("\\")
    }
}

enum ProfilePresentation {
    // These are local profile directories, not account names. Keep routing tied to each directory.
    private static let preferredIDs = ["edge:Default", "chrome:Default", "chrome:Profile 7", "chrome:Profile 3", "chrome:Profile 6", "chrome:Profile 4"]
    private static let lastIDs = ["chrome:Profile 2"]

    static func ordered(_ profiles: [BrowserProfile]) -> [BrowserProfile] {
        let pinned = preferredIDs + lastIDs
        return preferredIDs.compactMap { id in profiles.first { $0.id == id } } +
            profiles.filter { !pinned.contains($0.id) } +
            lastIDs.compactMap { id in profiles.first { $0.id == id } }
    }
}

enum PromotionBadge: String, Equatable, Sendable {
    case suggested
    case usual
    case used
}

enum PromotionSource: String, Codable, Equatable, Sendable {
    case smart
    case hint
}

struct PromotedProfile: Equatable, Sendable {
    let profileID: String
    let badge: PromotionBadge
}

enum ChooserDestination: Equatable {
    case notion
    case browser(BrowserProfile)

    var displayName: String {
        switch self {
        case .notion: "Notion"
        case .browser(let profile): profile.displayName
        }
    }
}

enum DestinationPresentation {
    private static let notionHosts: Set<String> = ["app.notion.com", "www.notion.com", "notion.so", "www.notion.so"]
    private static let pageIDRegex = try! NSRegularExpression(
        pattern: #"(?:^|[^0-9a-fA-F])(?:[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})(?:$|/)"#
    )

    static func isNotionPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), notionHosts.contains(host) else { return false }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        // Page links carry a Notion page ID. Help, login, and marketing pages do not.
        let path = url.path
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        return pageIDRegex.firstMatch(in: path, range: range) != nil
    }

    static func destinations(
        for url: URL,
        profiles: [BrowserProfile],
        notionInstalled: Bool,
        suggestedProfileID: String? = nil,
        promotedProfiles: [PromotedProfile] = []
    ) -> [ChooserDestination] {
        destinations(
            for: url,
            profiles: profiles,
            resolvedDestination: SafeLinkRouting.destination(for: url),
            alreadyOrdered: false,
            suggestedProfileID: suggestedProfileID,
            promotedProfiles: promotedProfiles,
            notionInstalled: { notionInstalled }
        )
    }

    static func destinations(
        for url: URL,
        profiles: [BrowserProfile],
        resolvedDestination: RoutingDestination?,
        alreadyOrdered: Bool = false,
        suggestedProfileID: String? = nil,
        promotedProfiles: [PromotedProfile] = [],
        notionInstalled: () -> Bool
    ) -> [ChooserDestination] {
        let ordered = alreadyOrdered ? profiles : ProfilePresentation.ordered(profiles)
        if let target = resolvedDestination, isNotionPage(target.url) {
            let joe = ordered.first { $0.id == "chrome:Default" }
            let browsers = (joe.map { [$0] } ?? []) + ordered.filter { $0.id != "chrome:Default" }
            let includeNotion = !target.isSafeLink && notionInstalled()
            return (includeNotion ? [.notion] : []) + browsers.map(ChooserDestination.browser)
        }
        let effectivePromotions: [PromotedProfile]
        if !promotedProfiles.isEmpty {
            effectivePromotions = promotedProfiles
        } else if let suggestedProfileID {
            effectivePromotions = [PromotedProfile(profileID: suggestedProfileID, badge: .suggested)]
        } else {
            effectivePromotions = []
        }
        if !effectivePromotions.isEmpty {
            var seenIDs = Set<String>()
            var promoted: [BrowserProfile] = []
            for item in effectivePromotions {
                guard seenIDs.insert(item.profileID).inserted,
                      let profile = ordered.first(where: { $0.id == item.profileID }) else {
                    continue
                }
                promoted.append(profile)
                if promoted.count == 2 { break }
            }
            if !promoted.isEmpty {
                let promotedIDs = Set(promoted.map(\.id))
                return (promoted + ordered.filter { !promotedIDs.contains($0.id) }).map(ChooserDestination.browser)
            }
        }
        return ordered.map(ChooserDestination.browser)
    }
}

enum URLRouter {
    static func validatedIncomingURL(from arguments: [String]) -> URL? {
        for argument in arguments.dropFirst() {
            if let url = URL(string: argument), let validated = validatedIncomingURL(url) { return validated }
            guard !argument.contains("://") else { continue }
            let path = (argument as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)).standardizedFileURL
            if let validated = validatedLocalHTMLURL(url) { return validated }
        }
        return nil
    }

    static func validatedIncomingURL(_ url: URL) -> URL? {
        if url.isFileURL { return validatedLocalHTMLURL(url) }
        if MailtoLink.parse(url) != nil { return url }
        return validatedWebURL(url)
    }

    private static func validatedLocalHTMLURL(_ url: URL) -> URL? {
        guard url.isFileURL, url.host == nil || url.host == "" else { return nil }
        guard ["html", "htm"].contains(url.pathExtension.lowercased()) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return url.standardizedFileURL
    }

    static func validatedWebURL(from arguments: [String]) -> URL? {
        for argument in arguments.dropFirst() {
            guard let url = URL(string: argument), let validated = validatedWebURL(url) else { continue }
            return validated
        }
        return nil
    }

    private static func validatedWebURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = url.host,
              !host.isEmpty else { return nil }
        return url
    }

    static func hostLabel(for url: URL) -> String {
        if url.isFileURL { return url.lastPathComponent }
        return url.host(percentEncoded: false) ?? url.absoluteString
    }
}

struct IncomingLink: Equatable, Sendable {
    let url: URL
    let sourceApp: SourceApp?

    init(url: URL, sourceApp: SourceApp? = nil) {
        self.url = url
        self.sourceApp = sourceApp
    }
}

struct URLQueue {
    private var values: [IncomingLink] = []

    var isEmpty: Bool { values.isEmpty }

    mutating func enqueue(_ url: URL, sourceApp: SourceApp? = nil) {
        values.append(IncomingLink(url: url, sourceApp: sourceApp))
    }

    mutating func enqueue(_ link: IncomingLink) {
        values.append(link)
    }

    mutating func dequeueLink() -> IncomingLink? {
        guard !values.isEmpty else { return nil }
        return values.removeFirst()
    }

    mutating func dequeue() -> URL? {
        dequeueLink()?.url
    }
}

struct ProfileDiscovery {
    struct Result: Sendable {
        let profiles: [BrowserProfile]
        let issue: String?
    }

    private struct LocalState: Decodable {
        let profile: ProfileContainer?
    }

    private struct ProfileContainer: Decodable {
        let infoCache: [String: ProfileInfo]?
        enum CodingKeys: String, CodingKey { case infoCache = "info_cache" }
    }

    private struct ProfileInfo: Decodable {
        let name: String?
    }

    let fileManager: FileManager

    init(fileManager: FileManager = .default) { self.fileManager = fileManager }

    func profiles(for browser: BrowserKind, localStateURL: URL? = nil) -> [BrowserProfile] {
        inspect(browser, localStateURL: localStateURL).profiles
    }

    func inspect(_ browser: BrowserKind, localStateURL: URL? = nil) -> Result {
        guard browser != .safari, let stateURL = localStateURL ?? browser.localStateURL else {
            return Result(profiles: [], issue: nil)
        }
        guard fileManager.fileExists(atPath: stateURL.path) else {
            return Result(profiles: [], issue: "\(browser.displayName): profile data was not found")
        }
        let data: Data
        do { data = try Data(contentsOf: stateURL) }
        catch {
            return Result(profiles: [], issue: "\(browser.displayName): cannot read profiles. Check Files & Folders access.")
        }
        guard let state = try? JSONDecoder().decode(LocalState.self, from: data),
              let cache = state.profile?.infoCache else {
            return Result(profiles: [], issue: "\(browser.displayName): profile data could not be parsed")
        }

        let profiles: [BrowserProfile] = cache.compactMap { directory, info in
            guard !directory.isEmpty else { return nil }
            let cleanName = info.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            return BrowserProfile(browser: browser, directory: directory,
                                  name: cleanName?.isEmpty == false ? cleanName! : directory)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return Result(profiles: profiles,
                      issue: profiles.isEmpty ? "\(browser.displayName): no profiles were found" : nil)
    }

    func allProfiles() -> [BrowserProfile] {
        ProfilePresentation.ordered(
            BrowserKind.allCases.filter { $0 != .safari }.flatMap { profiles(for: $0) } +
            [BrowserProfile(browser: .safari, directory: nil, name: "Safari")]
        )
    }
}
