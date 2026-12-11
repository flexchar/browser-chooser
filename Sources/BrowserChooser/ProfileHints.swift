import Foundation

struct ProfileHint: Equatable, Sendable {
    let profileID: String
    /// Exact hosts (and their subdomains) that trigger this hint.
    let hosts: [String]
    /// Each inner array is an AND-group of terms; the hint matches if any group matches the decoded URL.
    let matchAny: [[String]]

    init(profileID: String, hosts: [String] = [], matchAny: [[String]] = []) {
        self.profileID = profileID
        self.hosts = hosts
        self.matchAny = matchAny
    }
}

enum ProfileHints {
    // Built-in default keyword hints. Suggestions only: never auto-open, and saved routing rules always win.
    // Match by profile directory and skip hints whose profile is not installed.
    static let defaultHints: [ProfileHint] = [
        // Chrome Profile 8 ("RAVE Yoga")
        ProfileHint(profileID: "chrome:Profile 8", hosts: [
            "hover.com"
        ], matchAny: [
            ["rave-yoga"],
            ["rave yoga"],
            ["klaviyo"],
            ["shopify"],
            ["myshopify.com"],
            ["yogo", "rave"]
        ]),
        // Edge Default ("Personal")
        ProfileHint(profileID: "edge:Default", matchAny: [
            ["business.facebook.com"],
            ["facebook.com/business"],
            ["adsmanager"],
            ["tagmanager.google.com"],
            ["analytics.google.com"]
        ]),
        // Chrome Default ("JOE & THE JUICE")
        ProfileHint(profileID: "chrome:Default", matchAny: [
            ["joejuice"]
        ])
    ]

    static func suggestedProfileID(for url: URL,
                                   profiles: [BrowserProfile],
                                   resolvedDestination: RoutingDestination? = nil,
                                   hints: [ProfileHint] = defaultHints) -> String? {
        guard let target = resolvedDestination ?? SafeLinkRouting.destination(for: url),
              let scheme = target.url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else { return nil }

        let installedIDs = Set(profiles.map(\.id))
        let host = target.url.host.flatMap(RuleRouting.normalizedHost)
        let decoded = (target.url.absoluteString.removingPercentEncoding ?? target.url.absoluteString).lowercased()
        let spaceNormalized = decoded.replacingOccurrences(of: "+", with: " ")

        for hint in hints {
            guard installedIDs.contains(hint.profileID) else { continue }
            if matches(hint, host: host, decoded: decoded, spaceNormalized: spaceNormalized) {
                return hint.profileID
            }
        }
        return nil
    }

    private static func matches(_ hint: ProfileHint, host: String?, decoded: String, spaceNormalized: String) -> Bool {
        if let host, hint.hosts.contains(where: { domain in
            let normalized = domain.lowercased()
            return host == normalized || host.hasSuffix("." + normalized)
        }) {
            return true
        }
        return hint.matchAny.contains { group in
            !group.isEmpty && group.allSatisfy { rawTerm in
                let term = rawTerm.lowercased()
                if term.contains(" ") {
                    return decoded.contains(term) || spaceNormalized.contains(term)
                }
                return decoded.contains(term)
            }
        }
    }
}
