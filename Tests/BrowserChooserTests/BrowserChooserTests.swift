import CoreServices
import XCTest
@testable import BrowserChooser

final class BrowserChooserTests: XCTestCase {
    private func safeLink(_ target: String, host: String = "safelinks.protection.outlook.com") -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "url", value: target), URLQueryItem(name: "data", value: "fictional")]
        return components.url!
    }

    func testSafeLinkExtractsOneDestinationAndPreservesItsQuery() {
        let target = "https://work.example.com/path?part=one&next=two#section"
        for host in ["safelinks.protection.outlook.com", "eur03.safelinks.protection.outlook.com"] {
            let outer = safeLink(target, host: host)
            let destination = SafeLinkRouting.destination(for: outer)
            XCTAssertEqual(destination?.url.absoluteString, target)
            XCTAssertEqual(destination?.isSafeLink, true)
            let request = BrowserLaunchRequest(url: outer, profile: BrowserProfile(browser: .chrome, directory: "Default", name: "Work"))
            XCTAssertEqual(request.arguments.last, outer.absoluteString, "The browser must receive the original Microsoft wrapper")
        }
    }

    func testSafeLinkRejectsSpoofsAndAmbiguousOrUnsupportedTargets() {
        let target = "https://work.example.com/path"
        for host in ["safelinks.protection.outlook.com.evil.test", "fake-safelinks.protection.outlook.com", "outlook.com", "-region.safelinks.protection.outlook.com", "region-.safelinks.protection.outlook.com", "region..safelinks.protection.outlook.com"] {
            let outer = safeLink(target, host: host)
            XCTAssertEqual(SafeLinkRouting.destination(for: outer)?.url, outer)
            XCTAssertEqual(SafeLinkRouting.destination(for: outer)?.isSafeLink, false)
        }
        var empty = URLComponents(url: safeLink(target), resolvingAgainstBaseURL: false)!
        empty.queryItems = [URLQueryItem(name: "url", value: "")]
        XCTAssertNil(SafeLinkRouting.destination(for: empty.url!))
        var duplicate = URLComponents(url: safeLink(target), resolvingAgainstBaseURL: false)!
        duplicate.queryItems = [URLQueryItem(name: "url", value: target), URLQueryItem(name: "url", value: "https://other.example.com")]
        XCTAssertNil(SafeLinkRouting.destination(for: duplicate.url!))
        for invalid in ["file:///tmp/demo", "ftp://work.example.com", "https://user:pass@work.example.com", "https://work.example.com/%ZZ", "https://work.example.com/white space", safeLink(target).absoluteString] {
            XCTAssertNil(SafeLinkRouting.destination(for: safeLink(invalid)))
        }
        var wrongPath = URLComponents(url: safeLink(target), resolvingAgainstBaseURL: false)!
        wrongPath.path = "/elsewhere"
        XCTAssertNil(SafeLinkRouting.destination(for: wrongPath.url!))
        var wrongPort = URLComponents(url: safeLink(target), resolvingAgainstBaseURL: false)!
        wrongPort.port = 8443
        XCTAssertNil(SafeLinkRouting.destination(for: wrongPort.url!))
        var insecure = URLComponents(url: safeLink(target), resolvingAgainstBaseURL: false)!
        insecure.scheme = "http"
        XCTAssertNil(SafeLinkRouting.destination(for: insecure.url!))
    }

    private func teamsSafeLink(
        queryItems: [URLQueryItem],
        host: String = "teams.public.onecdn.static.microsoft",
        path: String = "/evergreen-assets/safelinks/2/atp-safelinks.html"
    ) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = queryItems
        return components.url!
    }

    func testTeamsSafeLinkUnwrapsURLParamLegacyHostAndRealisticPayload() {
        let target = "https://photos.app.goo.gl/2zfZd5aoWS18DRdu8"
        let pcPayload = Data(#"{"isExternal":false,"isTelemetryEnabled":false}"#.utf8).base64EncodedString()
        let realistic = teamsSafeLink(queryItems: [
            URLQueryItem(name: "url", value: target),
            URLQueryItem(name: "locale", value: "en-us"),
            URLQueryItem(name: "dest", value: "https://eur01.safelinks.protection.outlook.com/GetUrlReputation"),
            URLQueryItem(name: "pc", value: pcPayload),
            URLQueryItem(name: "bg", value: "#f0f0f0"),
            URLQueryItem(name: "fg", value: "#242424"),
            URLQueryItem(name: "fg2", value: "#9092c1")
        ])

        let unwrapped = SafeLinkRouting.destination(for: realistic)
        XCTAssertEqual(unwrapped?.url.absoluteString, target)
        XCTAssertEqual(unwrapped?.isSafeLink, true)

        let legacy = teamsSafeLink(
            queryItems: [URLQueryItem(name: "url", value: "https://admin.shopify.com/store/demo/orders?x=1&y=2")],
            host: "statics.teams.cdn.office.net",
            path: "/evergreen-assets/safelinks/1/atp-safelinks.html"
        )
        let legacyUnwrapped = SafeLinkRouting.destination(for: legacy)
        XCTAssertEqual(legacyUnwrapped?.url.absoluteString, "https://admin.shopify.com/store/demo/orders?x=1&y=2")
        XCTAssertEqual(legacyUnwrapped?.isSafeLink, true)

        // Browser still opens the original Teams wrapper URL
        let request = BrowserLaunchRequest(url: realistic, profile: BrowserProfile(browser: .chrome, directory: "Default", name: "Work"))
        XCTAssertEqual(request.arguments.last, realistic.absoluteString)
    }

    func testTeamsSafeLinkUnwrapsUParamBase64JSONAndFallbackParams() {
        let target = "https://photos.app.goo.gl/2zfZd5aoWS18DRdu8"

        // Plain URL in `u` param
        let plainU = teamsSafeLink(queryItems: [
            URLQueryItem(name: "u", value: target),
            URLQueryItem(name: "bg", value: "#f0f0f0")
        ])
        XCTAssertEqual(SafeLinkRouting.destination(for: plainU)?.url.absoluteString, target)
        XCTAssertEqual(SafeLinkRouting.destination(for: plainU)?.isSafeLink, true)

        // Standard base64 JSON in `u` param (matching ...mZhbHNlfQ== -> ...false})
        let jsonData = Data(#"{"url":"https://photos.app.goo.gl/2zfZd5aoWS18DRdu8","isTelemetry":false}"#.utf8)
        let base64JSON = jsonData.base64EncodedString()
        XCTAssertTrue(base64JSON.hasSuffix("mZhbHNlfQ==") || base64JSON.contains("ZmFsc2V9") || base64JSON.hasSuffix("fQ=="))
        let uBase64JSON = teamsSafeLink(queryItems: [
            URLQueryItem(name: "u", value: base64JSON),
            URLQueryItem(name: "bg", value: "#f0f0f0"),
            URLQueryItem(name: "fg", value: "#242424"),
            URLQueryItem(name: "fg2", value: "#9092c1")
        ])
        XCTAssertEqual(SafeLinkRouting.destination(for: uBase64JSON)?.url.absoluteString, target)
        XCTAssertEqual(SafeLinkRouting.destination(for: uBase64JSON)?.isSafeLink, true)

        // Base64url (unpadded, - and _) JSON in `url` param
        let base64URLJSON = Data(#"{"targetUrl":"https://work.example.com/a/b?x=1&y=2","checked":false}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let urlBase64URL = teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: base64URLJSON)])
        XCTAssertEqual(SafeLinkRouting.destination(for: urlBase64URL)?.url.absoluteString, "https://work.example.com/a/b?x=1&y=2")
        XCTAssertEqual(SafeLinkRouting.destination(for: urlBase64URL)?.isSafeLink, true)

        // Base64url raw URL in `u` param
        let rawBase64URL = Data(target.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let uRawBase64 = teamsSafeLink(queryItems: [URLQueryItem(name: "u", value: rawBase64URL)])
        XCTAssertEqual(SafeLinkRouting.destination(for: uRawBase64)?.url.absoluteString, target)
        XCTAssertEqual(SafeLinkRouting.destination(for: uRawBase64)?.isSafeLink, true)

        // Fallback scan: URL or base64 JSON in another parameter name
        let fallbackPlain = teamsSafeLink(queryItems: [
            URLQueryItem(name: "locale", value: "en-us"),
            URLQueryItem(name: "target", value: target)
        ])
        XCTAssertEqual(SafeLinkRouting.destination(for: fallbackPlain)?.url.absoluteString, target)
        XCTAssertEqual(SafeLinkRouting.destination(for: fallbackPlain)?.isSafeLink, true)

        let fallbackJSON = teamsSafeLink(queryItems: [
            URLQueryItem(name: "locale", value: "en-us"),
            URLQueryItem(name: "payload", value: base64JSON)
        ])
        XCTAssertEqual(SafeLinkRouting.destination(for: fallbackJSON)?.url.absoluteString, target)
        XCTAssertEqual(SafeLinkRouting.destination(for: fallbackJSON)?.isSafeLink, true)
    }

    func testTeamsSafeLinkRejectsMalformedAndLeavesNonSafeLinkStaticURLsAlone() {
        let target = "https://photos.app.goo.gl/2zfZd5aoWS18DRdu8"

        // Malformed Teams Safe Links return nil (chooser shows wrapper)
        let missingDestination = teamsSafeLink(queryItems: [
            URLQueryItem(name: "bg", value: "#f0f0f0"),
            URLQueryItem(name: "fg", value: "#242424"),
            URLQueryItem(name: "fg2", value: "#9092c1")
        ])
        XCTAssertNil(SafeLinkRouting.destination(for: missingDestination))

        let emptyURL = teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: "")])
        XCTAssertNil(SafeLinkRouting.destination(for: emptyURL))

        let duplicateURL = teamsSafeLink(queryItems: [
            URLQueryItem(name: "url", value: target),
            URLQueryItem(name: "url", value: "https://other.example.com")
        ])
        XCTAssertNil(SafeLinkRouting.destination(for: duplicateURL))

        let jsonWithoutURL = Data(#"{"isExternal":false}"#.utf8).base64EncodedString()
        XCTAssertNil(SafeLinkRouting.destination(for: teamsSafeLink(queryItems: [URLQueryItem(name: "u", value: jsonWithoutURL)])))

        // Reputation endpoint in `dest` without real destination must not be unwrapped
        let destReputationOnly = teamsSafeLink(queryItems: [
            URLQueryItem(name: "locale", value: "en-us"),
            URLQueryItem(name: "dest", value: "https://eur01.safelinks.protection.outlook.com/GetUrlReputation")
        ])
        XCTAssertNil(SafeLinkRouting.destination(for: destReputationOnly))

        let teamsReputationOnly = teamsSafeLink(queryItems: [
            URLQueryItem(name: "locale", value: "en-us"),
            URLQueryItem(name: "dest", value: "https://teams.microsoft.com/api/geturlreputationsitev2")
        ])
        XCTAssertNil(SafeLinkRouting.destination(for: teamsReputationOnly))

        // Unsupported schemes, credentials, and nested Safe Links rejected
        for badTarget in [
            "ftp://example.com/file",
            "file:///tmp/demo.html",
            "https://user:pass@example.com/",
            safeLink(target).absoluteString,
            teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: target)]).absoluteString
        ] {
            XCTAssertNil(SafeLinkRouting.destination(for: teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: badTarget)])), badTarget)
        }

        // Non-HTTPS or non-443 Teams Safe Link rejected
        var insecure = URLComponents(url: teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: target)]), resolvingAgainstBaseURL: false)!
        insecure.scheme = "http"
        XCTAssertNil(SafeLinkRouting.destination(for: insecure.url!))

        var wrongPort = URLComponents(url: teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: target)]), resolvingAgainstBaseURL: false)!
        wrongPort.port = 8443
        XCTAssertNil(SafeLinkRouting.destination(for: wrongPort.url!))

        // Ordinary `.static.microsoft` assets (not `/safelinks/` + `atp-safelinks.html`) pass through as normal URLs
        let ordinaryAsset = URL(string: "https://res.public.onecdn.static.microsoft/assets/icon.png")!
        XCTAssertEqual(SafeLinkRouting.destination(for: ordinaryAsset)?.url, ordinaryAsset)
        XCTAssertEqual(SafeLinkRouting.destination(for: ordinaryAsset)?.isSafeLink, false)

        // Spoofed hosts are not treated as Teams Safe Links
        for spoofHost in ["teams.static.microsoft.evil.test", "notstatic.microsoft", "static.microsoft"] {
            let spoof = teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: target)], host: spoofHost)
            XCTAssertEqual(SafeLinkRouting.destination(for: spoof)?.url, spoof, spoofHost)
            XCTAssertEqual(SafeLinkRouting.destination(for: spoof)?.isSafeLink, false, spoofHost)
        }
    }

    @MainActor func testTeamsSafeLinksRouteRulesHintsAndLaunchOriginalWrapper() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "work.example.com", profileID: "safari:safari")])

        let rave = BrowserProfile(browser: .chrome, directory: "Profile 8", name: "RAVE Yoga")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var opened: [URL] = []
        var fallbacks: [URL] = []
        let app = AppDelegate(
            ruleStore: store,
            profileProvider: { ([rave, safari], []) },
            browserOpener: { url, _, done in opened.append(url); done(.success(())) },
            fallbackObserver: { url, _ in fallbacks.append(url) }
        )

        let ruled = teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: "https://work.example.com/ticket/42")])
        let hinted = teamsSafeLink(queryItems: [URLQueryItem(name: "url", value: "https://admin.shopify.com/store/demo/orders?x=1&y=2")])
        let malformed = teamsSafeLink(queryItems: [URLQueryItem(name: "bg", value: "#f0f0f0")])

        app.application(NSApplication.shared, open: [ruled, hinted, malformed])
        XCTAssertEqual(opened, [ruled], "Rule matches embedded destination but launches original Teams wrapper")
        XCTAssertEqual(fallbacks, [hinted, malformed])
        XCTAssertEqual(ProfileHints.suggestedProfileID(for: hinted, profiles: [rave, safari]), "chrome:Profile 8")
        XCTAssertNil(ProfileHints.suggestedProfileID(for: malformed, profiles: [rave, safari]))

        // Wrapped Notion page opens in browser, not native Notion app
        let wrappedNotion = teamsSafeLink(queryItems: [
            URLQueryItem(name: "url", value: "https://app.notion.com/p/0123456789abcdef0123456789abcdef")
        ])
        XCTAssertFalse(DestinationPresentation.destinations(for: wrappedNotion, profiles: [safari], notionInstalled: true).contains(.notion))
    }

    @MainActor func testSafeLinksRouteExistingRulesButLaunchOriginalURL() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([
            RoutingRule(host: "work.example.com", profileID: "safari:safari"),
            RoutingRule(host: "github.com", profileID: "safari:safari", pathPrefix: "/acme")
        ])
        let profile = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var opened: [URL] = []
        var completions: [@MainActor (Result<Void, Error>) -> Void] = []
        var fallback: [URL] = []
        let app = AppDelegate(ruleStore: store, profileProvider: { ([profile], []) }, browserOpener: { url, _, completion in
            opened.append(url); completions.append(completion)
        }, fallbackObserver: { url, _ in fallback.append(url) })
        let work = safeLink("https://work.example.com/ticket?id=fictional")
        let github = safeLink("https://github.com/acme/tool/pull/7")
        let other = safeLink("https://github.com/other/repo")
        app.application(NSApplication.shared, open: [work, github, other])
        XCTAssertEqual(opened, [work])
        completions[0](.success(()))
        XCTAssertEqual(opened, [work, github])
        completions[1](.success(()))
        XCTAssertEqual(fallback, [other])
    }
    func testDefaultRuleStoreCanLoadWithoutCustomSuite() {
        _ = RoutingRuleStore().load()
    }
    func testRuleNormalizesHostOnlyAndRejectsInvalidHosts() {
        XCTAssertEqual(RuleRouting.normalizedHost(" HTTPS://Work.Example.com./tickets?id=secret "), "work.example.com")
        XCTAssertEqual(RuleRouting.normalizedHost("work.example.com"), "work.example.com")
        for invalid in ["", ".work.example.com", "work.example.com..", "work..example.com", "https://user:pass@work.example.com", "file://work.example.com", "localhost:bad", "https://work.example.com:bad/"] {
            XCTAssertNil(RuleRouting.normalizedHost(invalid), invalid)
        }
    }

    func testRuleMatchesOnlyExactHostAndEnabledWebLinks() {
        let rule = RoutingRule(host: "work.example.com", profileID: "chrome:Default")
        let urls = ["https://work.example.com/a?secret=1", "http://WORK.EXAMPLE.COM/b"]
        for raw in urls { XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: raw)!, in: [rule]), rule) }
        for raw in ["https://sub.work.example.com", "https://work.example.com.evil.test", "https://other.example.com", "file://work.example.com/file"] {
            XCTAssertNil(RuleRouting.matchingRule(for: URL(string: raw)!, in: [rule]), raw)
        }
        XCTAssertNil(RuleRouting.matchingRule(for: URL(string: urls[0])!, in: [RoutingRule(host: rule.host, profileID: rule.profileID, enabled: false)]))
    }

    func testRuleStorePersistsAndRejectsCollisionsWithoutRealPreferences() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        let rule = RoutingRule(host: "work.example.com", profileID: "chrome:Default")
        try store.save([rule])
        XCTAssertEqual(RoutingRuleStore(defaults: defaults).load(), [rule])
        XCTAssertThrowsError(try store.save([rule, rule]))
        XCTAssertEqual(store.load(), [rule])
    }

    func testMissingProfileDirectoryForcesChooser() {
        let rule = RoutingRule(host: "work.example.com", profileID: "chrome:Default")
        let profile = BrowserProfile(browser: .chrome, directory: "Default", name: "Work")
        XCTAssertNil(RuleRouting.availableProfile(for: rule, profiles: [profile], directoryExists: { _ in false }))
        XCTAssertEqual(RuleRouting.availableProfile(for: rule, profiles: [profile], directoryExists: { _ in true }), profile)
        XCTAssertNil(RuleRouting.availableProfile(for: rule, profiles: [BrowserProfile(browser: .edge, directory: "Default", name: "Work")], directoryExists: { _ in true }))
    }

    @MainActor func testSettingsWindowConstructsWithMissingRuleTarget() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "work.example.com", profileID: "chrome:Profile 9")])
        let settings = SettingsWindowController(store: store, profiles: [BrowserProfile(browser: .safari, directory: nil, name: "Safari")], closed: {})
        XCTAssertEqual(settings.window?.title, "Routing settings")
        XCTAssertEqual(store.load().count, 1)
        XCTAssertEqual(settings.window?.contentLayoutRect.size, NSSize(width: 560, height: 520))
        settings.beginEditingRule(at: 0)
        XCTAssertNil(settings.selectedProfileID)
        XCTAssertNotNil(settings.validationMessage)
    }
    func testDomainInURLDecodesOnceAndUsesDomainBoundaries() {
        let rule = RoutingRule(host: "personal.example.com", profileID: "edge:Default", matchKind: .urlDomain)
        for text in ["https://personal.example.com/", "https://www.personal.example.com/", "https://accounts.example.org/?authuser=person%40personal.example.com", "https://example.org/personal.example.com/file", "https://example.org/?domain=PERSONAL.EXAMPLE.COM", "https://example.org/?next=https%3A%2F%2Fpersonal.example.com%2F"] {
            XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: text)!, in: [rule]), rule, text)
        }
        for text in ["https://notpersonal.example.com/", "https://personal.example.com.evil.test/", "https://personal.example.com-evil.test/", "https://example.org/?email=person%40personal.example.com.evil", "https://example.org/?domain=personal.example.com%2Eevil", "https://example.org/?domain=personal%252Eexample.com", "https://example.org/?domain=personal.example.com1", "https://example.org/?domain=personal.example.com%C3%A9", "https://example.org/?domain=%C3%A9personal.example.com", "https://example.org/?domain=personal.example.com%E3%80%82evil.test", "https://example.org/?domain=personal.example.com%EF%BC%8Eevil.test", "https://example.org/?domain=personal.example.com%EF%BD%A1evil.test"] {
            XCTAssertNil(RuleRouting.matchingRule(for: URL(string: text)!, in: [rule]), text)
        }
        var disabled = rule
        disabled.enabled = false
        XCTAssertNil(RuleRouting.matchingRule(for: URL(string: "https://personal.example.com")!, in: [disabled]))
        let work = RoutingRule(host: "work.example.com", profileID: "chrome:Default", pathPrefix: "/acme")
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://work.example.com/acme/repo?authuser=person%40personal.example.com")!, in: [rule, work]), work)
    }

    func testDomainRuleStoreAndCLIKeepLegacyCompatibility() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        let rule = RoutingRule(host: "personal.example.com", profileID: "edge:Default", matchKind: .urlDomain)
        let host = RoutingRule(host: rule.host, profileID: "chrome:Default")
        try store.save([rule, host])
        XCTAssertEqual(store.load(), [rule, host])
        XCTAssertThrowsError(try store.save([RoutingRule(host: rule.host, profileID: rule.profileID, pathPrefix: "/path", matchKind: .urlDomain)]))
        XCTAssertEqual(AddRuleArguments.parse([rule.host, "--url-domain", "--profile", rule.profileID])?.matchKind, .urlDomain)
        XCTAssertEqual(AddRuleArguments.parse([rule.host, "--profile", rule.profileID, "--url-domain"])?.matchKind, .urlDomain)
        XCTAssertNil(AddRuleArguments.parse([rule.host, "--url-domain", "--path-prefix", "/acme", "--profile", rule.profileID]))
    }

    @MainActor func testSafeLinkDomainRuleLaunchesOriginalAndIgnoresWrapperMetadata() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        let rule = RoutingRule(host: "personal.example.com", profileID: "safari:safari", matchKind: .urlDomain)
        try store.save([rule])
        let profile = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var opened: [URL] = []
        var fallbacks: [URL] = []
        let app = AppDelegate(ruleStore: store, profileProvider: { ([profile], []) }, browserOpener: { url, _, done in opened.append(url); done(.success(())) }, fallbackObserver: { url, _ in fallbacks.append(url) })
        let matching = URL(string: "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Faccounts.example.org%2F%3Fauthuser%3Dperson%2540personal.example.com&data=opaque")!
        let metadataOnly = URL(string: "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Faccounts.example.org%2F&data=personal.example.com")!
        app.application(NSApplication.shared, open: [matching, metadataOnly])
        XCTAssertEqual(opened, [matching])
        XCTAssertEqual(fallbacks, [metadataOnly])
        let settings = SettingsWindowController(store: store, profiles: [profile], closed: {})
        settings.beginEditingRule(at: 0)
        XCTAssertEqual(settings.selectedMatchKind, .urlDomain)
        XCTAssertEqual(settings.selectedProfileID, profile.id)
    }

    func testPathPrefixMatchingUsesWholeSegmentsAndSpecificRuleWins() {
        let hostRule = RoutingRule(host: "github.com", profileID: "safari:safari")
        let orgRule = RoutingRule(host: "github.com", profileID: "chrome:Default", pathPrefix: "/acme")
        let repoRule = RoutingRule(host: "github.com", profileID: "edge:Default", pathPrefix: "/acme/tool")
        let rules = [hostRule, orgRule, repoRule]
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme")!, in: rules), orgRule)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme/tool/pull/7?tab=files#diff")!, in: rules), repoRule)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme/tooling")!, in: rules), orgRule)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme/blob/main/file%20name")!, in: rules), orgRule)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme-other")!, in: rules), hostRule)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com.evil.test/acme")!, in: rules), nil)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme/../personal")!, in: [orgRule]), nil)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme/%2e%2e/personal")!, in: [orgRule]), nil)
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://github.com/acme/tool")!, in: [hostRule, RoutingRule(host: orgRule.host, profileID: orgRule.profileID, enabled: false, pathPrefix: orgRule.pathPrefix)]), hostRule)
    }

    func testPathRuleStoreKeepsHostAndMultiplePrefixesAndLoadsLegacyJSON() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        let hostRule = RoutingRule(host: "github.com", profileID: "safari:safari")
        let pathRule = RoutingRule(host: "github.com", profileID: "chrome:Default", pathPrefix: "/acme")
        let another = RoutingRule(host: "github.com", profileID: "edge:Default", pathPrefix: "/other")
        try store.save([hostRule, pathRule, another])
        XCTAssertEqual(store.load(), [hostRule, pathRule, another])
        XCTAssertThrowsError(try store.save([pathRule, pathRule]))
        defaults.set(#"[{"host":"work.example.com","profileID":"chrome:Default","enabled":true}]"#.data(using: .utf8)!, forKey: "routingRules.v1")
        XCTAssertEqual(store.load(), [RoutingRule(host: "work.example.com", profileID: "chrome:Default")])
    }

    func testPathPrefixValidationAndCLIOptionOrder() {
        XCTAssertEqual(RuleRouting.normalizedPathPrefix(" /acme/tools/ "), "/acme/tools")
        for invalid in ["acme", "/", "//acme", "/acme//tools", "/acme?x=1", "/acme#x", "/acme/../other", "/acme/%2e%2e"] {
            XCTAssertNil(RuleRouting.normalizedPathPrefix(invalid), invalid)
        }
        let first = AddRuleArguments.parse(["github.com", "--path-prefix", "/acme", "--profile", "chrome:Default"])
        let second = AddRuleArguments.parse(["github.com", "--profile", "chrome:Default", "--path-prefix", "/acme"])
        XCTAssertEqual(first, second)
        XCTAssertEqual(first?.pathPrefix, "/acme")
        XCTAssertNil(AddRuleArguments.parse(["github.com", "--path-prefix", "/bad?query", "--profile", "chrome:Default"]))
    }

    @MainActor func testUnavailableSpecificRuleDoesNotFallThroughToHostRule() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([
            RoutingRule(host: "github.com", profileID: "safari:safari"),
            RoutingRule(host: "github.com", profileID: "chrome:Profile 9", pathPrefix: "/acme")
        ])
        var launches = 0
        var issues: [String] = []
        let app = AppDelegate(ruleStore: store,
                              profileProvider: { ([BrowserProfile(browser: .safari, directory: nil, name: "Safari")], []) },
                              browserOpener: { _, _, _ in launches += 1 },
                              fallbackObserver: { _, warnings in issues = warnings })
        app.application(NSApplication.shared, open: [URL(string: "https://github.com/acme/repo")!])
        XCTAssertEqual(launches, 0)
        XCTAssertTrue(issues.contains { $0.contains("Saved route unavailable") })
    }

    @MainActor func testAutomaticRoutesSerializeAndFailureReturnsSameURLToChooser() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "work.example.com", profileID: "safari:safari")])
        let profile = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var opened: [URL] = []
        var completions: [@MainActor (Result<Void, Error>) -> Void] = []
        var fallbacks: [URL] = []
        let app = AppDelegate(ruleStore: store, profileProvider: { ([profile], []) }, browserOpener: { url, _, completion in
            opened.append(url)
            completions.append(completion)
        }, fallbackObserver: { url, _ in fallbacks.append(url) })
        let first = URL(string: "https://work.example.com/one")!
        let second = URL(string: "https://work.example.com/two")!
        app.application(NSApplication.shared, open: [first, second])
        XCTAssertEqual(opened, [first])
        XCTAssertFalse(app.canPresentEntry, "cold-start URL delivery must suppress the empty URL entry window")
        XCTAssertTrue(fallbacks.isEmpty)
        completions[0](.success(()))
        XCTAssertEqual(opened, [first, second])
        completions[1](.failure(BrowserLaunchError.exited(1)))
        XCTAssertEqual(fallbacks, [second])
        completions[0](.success(()))
        XCTAssertEqual(fallbacks, [second], "stale completion must not present a second chooser")
    }

    @MainActor func testHiddenChooserDoesNotCloseOnSettingsFocus() {
        let chooser = ChooserWindowController(url: URL(string: "https://example.com")!, destinations: [.browser(BrowserProfile(browser: .safari, directory: nil, name: "Safari"))], issues: [], choose: { _, _ in }, closed: { _ in })
        XCTAssertTrue(chooser.shouldCloseOnResignKey)
        chooser.hideForSettings()
        XCTAssertFalse(chooser.shouldCloseOnResignKey)
    }
    func testRouterAcceptsOnlyWebURLs() {
        XCTAssertEqual(URLRouter.validatedWebURL(from: ["BrowserChooser", "https://example.com/a?b=c"])?.host, "example.com")
        XCTAssertNil(URLRouter.validatedWebURL(from: ["BrowserChooser", "zoommtg://zoom.us/join"]))
        XCTAssertNil(URLRouter.validatedWebURL(from: ["BrowserChooser", "file:///tmp/test"]))
        XCTAssertNil(URLRouter.validatedWebURL(from: ["BrowserChooser", "https:///missing-host"]))
    }

    func testIncomingLocalHTMLFileAcceptsUnicodeAndSpacesButRejectsOtherFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let html = directory.appendingPathComponent("Hjemmeside æ ø.html")
        let htm = directory.appendingPathComponent("older.HTM")
        let text = directory.appendingPathComponent("notes.txt")
        for file in [html, htm, text] { try Data("test".utf8).write(to: file) }

        XCTAssertEqual(URLRouter.validatedIncomingURL(html), html)
        XCTAssertEqual(URLRouter.validatedIncomingURL(from: ["BrowserChooser", html.path]), html)
        XCTAssertEqual(URLRouter.validatedIncomingURL(from: ["BrowserChooser", html.absoluteString]), html)
        XCTAssertEqual(URLRouter.validatedIncomingURL(htm), htm)
        XCTAssertEqual(URLRouter.hostLabel(for: html), "Hjemmeside æ ø.html")
        XCTAssertNil(URLRouter.validatedIncomingURL(text))
        XCTAssertNil(URLRouter.validatedIncomingURL(from: ["BrowserChooser", text.path]))
        XCTAssertNil(URLRouter.validatedIncomingURL(directory.appendingPathComponent("missing.html")))
        XCTAssertNil(URLRouter.validatedIncomingURL(URL(string: "file://remote.example.com/tmp/test.html")!))
        XCTAssertNil(URLRouter.validatedIncomingURL(URL(string: "zoommtg://zoom.us/join")!))
    }

    @MainActor func testHTMLFileContainingSavedDomainAlwaysShowsChooserAndLaunchesOriginalFileURL() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("work.example.com æ.html")
        try Data("<html></html>".utf8).write(to: file)
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "work.example.com", profileID: "chrome:Default", matchKind: .urlDomain)])
        let chrome = BrowserProfile(browser: .chrome, directory: "Default", name: "Work")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var automaticLaunches: [URL] = []
        var choices: [URL] = []
        let app = AppDelegate(ruleStore: store, profileProvider: { ([chrome, safari], []) },
                              browserOpener: { url, _, _ in automaticLaunches.append(url) },
                              fallbackObserver: { url, _ in choices.append(url) })
        app.application(NSApplication.shared, open: [file])
        XCTAssertEqual(choices, [file])
        XCTAssertTrue(automaticLaunches.isEmpty)
        XCTAssertEqual(DestinationPresentation.destinations(for: file, profiles: [chrome, safari], notionInstalled: true),
                       [.browser(chrome), .browser(safari)])
        XCTAssertEqual(BrowserLaunchRequest(url: file, profile: chrome).arguments.last, file.absoluteString)
        XCTAssertEqual(BrowserLaunchRequest(url: file, profile: safari).arguments.last, file.absoluteString)
    }

    func testProfileDiscoveryUsesNamesAndSkipsMalformedEntries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("Local State")
        let json = #"{"profile":{"info_cache":{"Profile 2":{"name":"Client"},"Default":{"name":"Work"},"":{"name":"Ignore"},"Profile 4":{}}}}"#
        try json.data(using: .utf8)!.write(to: state)
        let profiles = ProfileDiscovery().profiles(for: .chrome, localStateURL: state)
        XCTAssertEqual(profiles.map(\.directory), ["Profile 2", "Profile 4", "Default"])
        XCTAssertEqual(profiles.map(\.name), ["Client", "Profile 4", "Work"])
    }

    func testSafariIsAlwaysAvailableFallback() {
        XCTAssertTrue(ProfileDiscovery().allProfiles().contains(BrowserProfile(browser: .safari, directory: nil, name: "Safari")))
    }

    func testPersonalShortcutOrderAndRoutingStayBoundToProfileDirectories() {
        let profiles = [
            BrowserProfile(browser: .chrome, directory: "Profile 2", name: "ClientA"),
            BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Consulting"),
            BrowserProfile(browser: .chrome, directory: "Default", name: "Work"),
            BrowserProfile(browser: .chrome, directory: "Profile 4", name: "Studio"),
            BrowserProfile(browser: .chrome, directory: "Profile 6", name: "ClientB"),
            BrowserProfile(browser: .edge, directory: "Default", name: "Profile 1"),
            BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        ]
        let ordered = ProfilePresentation.ordered(profiles)
        XCTAssertEqual(ordered.map(\.displayName), [
            "Edge - Personal", "Chrome - Work", "Chrome - Consulting",
            "Chrome - ClientB", "Chrome - Studio", "Safari", "Chrome - ClientA"
        ])
        XCTAssertEqual(ordered.map(\.menuName), [
            "Personal", "Work", "Consulting", "ClientB", "Studio", "Safari", "ClientA"
        ])
        XCTAssertEqual(ordered.map(\.id), [
            "edge:Default", "chrome:Default", "chrome:Profile 3", "chrome:Profile 6",
            "chrome:Profile 4", "safari:safari", "chrome:Profile 2"
        ])
        let url = URL(string: "https://example.com")!
        XCTAssertEqual(BrowserLaunchRequest(url: url, profile: ordered[0]).arguments[3], "--profile-directory=Default")
        XCTAssertEqual(BrowserLaunchRequest(url: url, profile: ordered[1]).arguments[3], "--profile-directory=Default")
        let anotherEdge = BrowserProfile(browser: .edge, directory: "Profile 2", name: "Other")
        XCTAssertEqual(ProfilePresentation.ordered(profiles + [anotherEdge]).dropLast().last, anotherEdge)
        XCTAssertEqual(anotherEdge.displayName, "Edge - Other")
    }

    func testChromiumLaunchUsesBundleIdentifierAndExactProfileDirectory() {
        let profile = BrowserProfile(browser: .chrome, directory: "Profile 9", name: "Client")
        let request = BrowserLaunchRequest(url: URL(string: "https://example.com/a")!, profile: profile)
        XCTAssertEqual(request.executablePath, "/usr/bin/open")
        XCTAssertEqual(request.arguments, ["-b", "com.google.Chrome", "--args", "--profile-directory=Profile 9", "https://example.com/a"])
    }

    func testRunningChromiumGetsLinkFromItsOwnBinary() {
        let profile = BrowserProfile(browser: .chrome, directory: "Profile 9", name: "Client")
        let binary = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let request = BrowserLaunchRequest(url: URL(string: "https://example.com/a")!, profile: profile, runningExecutable: binary)
        XCTAssertEqual(request.executablePath, binary)
        XCTAssertEqual(request.arguments, ["--profile-directory=Profile 9", "https://example.com/a"])
    }

    func testURLTextRuleMatchesAnywhereAfterHostAndDomainRules() {
        let joe = RoutingRule(host: "joejuice", profileID: "chrome:Default", matchKind: .urlText)
        let personal = RoutingRule(host: "personal.example.com", profileID: "edge:Default", matchKind: .urlDomain)
        for link in ["https://joejuice.sharepoint.com/sites/x", "https://joejuice-my.sharepoint.com/a", "https://example.com/?to=Ann%40JoeJuice.com"] {
            XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: link)!, in: [joe, personal])?.profileID, "chrome:Default", link)
        }
        XCTAssertNil(RuleRouting.matchingRule(for: URL(string: "https://joeandthejuice.com")!, in: [joe]))
        XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: "https://personal.example.com/joejuice")!, in: [joe, personal])?.profileID, "edge:Default")
        XCTAssertEqual(AddRuleArguments.parse(["joejuice", "--url-text", "--profile", "chrome:Default"])?.matchKind, .urlText)
        XCTAssertNil(AddRuleArguments.parse(["joejuice", "--url-text", "--path-prefix", "/a", "--profile", "chrome:Default"]))
    }

    func testProfileOrderPinsClientProfilesAndPutsDSLast() {
        let ids = ["chrome:Profile 2", "edge:Profile 1", "chrome:Profile 4", "chrome:Profile 6", "chrome:Profile 3", "chrome:Profile 7", "chrome:Default", "edge:Default"]
        let profiles = ids.map { id -> BrowserProfile in
            let parts = id.split(separator: ":").map(String.init)
            return BrowserProfile(browser: BrowserKind(rawValue: parts[0])!, directory: parts[1], name: parts[1])
        } + [BrowserProfile(browser: .safari, directory: nil, name: "Safari")]
        XCTAssertEqual(ProfilePresentation.ordered(profiles).map(\.id), ["edge:Default", "chrome:Default", "chrome:Profile 7", "chrome:Profile 3", "chrome:Profile 6", "chrome:Profile 4", "edge:Profile 1", "safari:safari", "chrome:Profile 2"])
    }

    func testSafariLaunchTargetsSafariInsteadOfDefaultHandler() {
        let profile = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let request = BrowserLaunchRequest(url: URL(string: "https://example.com")!, profile: profile)
        XCTAssertEqual(request.arguments, ["-b", "com.apple.Safari", "https://example.com"])
    }

    func testIncomingLinkQueuePreservesArrivalOrder() {
        var queue = URLQueue()
        let first = URL(string: "https://one.example")!
        let second = URL(string: "https://two.example")!
        queue.enqueue(first)
        queue.enqueue(second)
        XCTAssertEqual(queue.dequeue(), first)
        XCTAssertEqual(queue.dequeue(), second)
        XCTAssertNil(queue.dequeue())
    }

    func testLaunchRequestGateRejectsDuplicateAndStaleCompletions() {
        var gate = LaunchRequestGate()
        let first = UUID()
        let second = UUID()
        XCTAssertTrue(gate.begin(first))
        XCTAssertFalse(gate.begin(second))
        XCTAssertFalse(gate.finish(second))
        XCTAssertTrue(gate.finish(first))
        XCTAssertTrue(gate.begin(second))
    }

    @MainActor func testChooserWindowKeepsSevenProfileButtonsInVisibleContent() throws {
        let profiles = (1...6).map { BrowserProfile(browser: .chrome, directory: "Profile \($0)", name: "Test \($0)") } +
            [BrowserProfile(browser: .safari, directory: nil, name: "Safari")]
        let chooser = ChooserWindowController(url: URL(string: "https://example.com")!, destinations: profiles.map(ChooserDestination.browser), issues: [], choose: { _, _ in }, closed: { _ in })
        let window = try XCTUnwrap(chooser.window)
        let scroll = try XCTUnwrap(window.contentViewController?.view.subviews.compactMap { $0 as? NSScrollView }.first)
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        let buttons = (scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton } ?? []
        XCTAssertEqual(buttons.count, 7)
        XCTAssertEqual(window.styleMask, .borderless)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertEqual(window.title, "Choose a browser")
        XCTAssertEqual(window.contentLayoutRect.width, ChooserView.width)
        XCTAssertGreaterThan(window.contentLayoutRect.height, 265)
        for button in buttons {
            let frame = button.convert(button.bounds, to: scroll.documentView)
            XCTAssertTrue(scroll.documentVisibleRect.contains(frame), "\(button.title) is outside the visible chooser")
            for child in button.subviews {
                let childCenter = NSPoint(x: child.bounds.midX, y: child.bounds.midY)
                let point = child.convert(childCenter, to: scroll.documentView)
                XCTAssertTrue(scroll.documentView?.hitTest(point) === button, "Row child intercepted a click")
            }
        }
    }

    @MainActor func testChooserRowsUseAlignedBrowserAndProfileColumns() throws {
        let profiles = [
            BrowserProfile(browser: .edge, directory: "Default", name: "Profile 1"),
            BrowserProfile(browser: .chrome, directory: "Default", name: "CONSULTING WORK"),
            BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        ]
        let chooser = ChooserWindowController(url: URL(string: "https://example.com")!, destinations: profiles.map(ChooserDestination.browser), issues: [], choose: { _, _ in }, closed: { _ in })
        let window = try XCTUnwrap(chooser.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(window.contentViewController?.view.subviews.compactMap { $0 as? NSScrollView }.first)
        scroll.documentView?.layoutSubtreeIfNeeded()
        let rows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(rows.count, 3)

        func column(_ name: String, in row: NSButton) throws -> NSTextField {
            try XCTUnwrap(row.subviews.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == name })
        }
        let numbers = try rows.map { try column("shortcut", in: $0) }
        let browsers = try rows.map { try column("browser", in: $0) }
        let names = try rows.map { try column("profile", in: $0) }
        XCTAssertEqual(numbers.map(\.stringValue), ["1.", "2.", "3."])
        XCTAssertEqual(browsers.map(\.stringValue), ["Edge", "Chrome", "Safari"])
        XCTAssertEqual(names.map(\.stringValue), ["Personal", "CONSULTING WORK", ""])
        XCTAssertEqual(Set(numbers.map { $0.frame.minX }).count, 1)
        XCTAssertEqual(Set(browsers.map { $0.frame.minX }).count, 1)
        XCTAssertEqual(Set(names.map { $0.frame.minX }).count, 1)
        XCTAssertLessThan(numbers[0].frame.minX, browsers[0].frame.minX)
        XCTAssertLessThan(browsers[0].frame.minX, names[0].frame.minX)
        XCTAssertGreaterThanOrEqual(names[1].frame.width, names[1].intrinsicContentSize.width)
        XCTAssertEqual(window.contentLayoutRect.width, ChooserView.width)
        XCTAssertGreaterThan(window.contentLayoutRect.height, 137)
    }

    @MainActor func testLongChooserStartsAtFirstProfiles() throws {
        let profiles = (1...10).map { BrowserProfile(browser: .chrome, directory: "Profile \($0)", name: "Test \($0)") }
        let chooser = ChooserWindowController(url: URL(string: "https://example.com")!, destinations: profiles.map(ChooserDestination.browser), issues: [], choose: { _, _ in }, closed: { _ in })
        let window = try XCTUnwrap(chooser.window)
        let scroll = try XCTUnwrap(window.contentViewController?.view.subviews.compactMap { $0 as? NSScrollView }.first)
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        let rows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews)
        XCTAssertEqual(rows.count, 10)
        XCTAssertEqual(window.contentLayoutRect.width, ChooserView.width)
        XCTAssertGreaterThan(window.contentLayoutRect.height, 265)
        let first = rows[0].convert(rows[0].bounds, to: scroll.documentView)
        let seventh = rows[6].convert(rows[6].bounds, to: scroll.documentView)
        let last = rows[9].convert(rows[9].bounds, to: scroll.documentView)
        XCTAssertTrue(scroll.documentVisibleRect.contains(first), "The first prioritized profile must be visible")
        XCTAssertTrue(scroll.documentVisibleRect.contains(seventh), "Seven rows should fit without scrolling")
        XCTAssertFalse(scroll.documentVisibleRect.intersects(last), "Later profiles should start below the fold")
    }

    func testChooserPlacementPrefersBelowRightAndFlipsAtScreenEdges() {
        let screen = NSRect(x: -1920, y: -200, width: 1920, height: 1080)
        let size = NSSize(width: 360, height: 360)
        let middle = ChooserPlacement.frame(for: size, near: NSPoint(x: -1000, y: 500), in: screen)
        XCTAssertEqual(middle.origin, NSPoint(x: -988, y: 128))
        let bottomRight = ChooserPlacement.frame(for: size, near: NSPoint(x: -20, y: -180), in: screen)
        XCTAssertEqual(bottomRight.origin, NSPoint(x: -392, y: -168))
        XCTAssertTrue(screen.contains(bottomRight))
        let topLeft = ChooserPlacement.frame(for: size, near: NSPoint(x: -1900, y: 860), in: screen)
        XCTAssertEqual(topLeft.origin, NSPoint(x: -1888, y: 488))
        XCTAssertTrue(screen.contains(topLeft))
    }

    func testChooserPlacementFitsWithinSmallVisibleFrame() {
        let screen = NSRect(x: 400, y: 100, width: 300, height: 250)
        let frame = ChooserPlacement.frame(for: NSSize(width: 360, height: 400), near: NSPoint(x: 690, y: 110), in: screen)
        XCTAssertEqual(frame.size, NSSize(width: 276, height: 226))
        XCTAssertEqual(frame.origin, NSPoint(x: 412, y: 112))
        XCTAssertTrue(screen.contains(frame))
    }

    func testProfileInspectionReportsUnreadableDataWithoutNames() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = ProfileDiscovery().inspect(.chrome, localStateURL: missing)
        XCTAssertTrue(result.profiles.isEmpty)
        XCTAssertEqual(result.issue, "Chrome: profile data was not found")
    }

    func testLumifonePrecedesOtherDiscoveredProfilesWithoutChangingLaunchDirectory() {
        let profiles = [
            BrowserProfile(browser: .chrome, directory: "Profile 2", name: "Other"),
            BrowserProfile(browser: .chrome, directory: "Profile 7", name: "Lumifone"),
            BrowserProfile(browser: .edge, directory: "Default", name: "Personal"),
            BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        ]
        let ordered = ProfilePresentation.ordered(profiles)
        XCTAssertEqual(ordered.map(\.id), ["edge:Default", "chrome:Default", "chrome:Profile 7", "chrome:Profile 2"])
        XCTAssertEqual(BrowserLaunchRequest(url: URL(string: "https://example.com")!, profile: ordered[2]).arguments[3], "--profile-directory=Profile 7")
    }

    func testNotionPageHostsRequireRealPageIDAndExactHost() {
        let id = "0123456789abcdef0123456789abcdef"
        for link in ["https://app.notion.com/p/\(id)", "https://notion.so/Workspace-\(id)", "https://www.notion.so/\(id)", "https://www.notion.com/p/\(id)"] {
            XCTAssertTrue(DestinationPresentation.isNotionPage(URL(string: link)!))
        }
        for link in ["https://www.notion.com/help/", "https://www.notion.com/", "https://app.notion.com/login", "https://app.notion.com.evil.test/p/\(id)", "https://fake-notion.so/\(id)", "https://notion.so/a\(id)"] {
            XCTAssertFalse(DestinationPresentation.isNotionPage(URL(string: link)!))
        }
    }

    func testNotionDestinationsKeepOriginalBrowserProfilesAndWrappedSafeLink() {
        let page = URL(string: "https://app.notion.com/p/0123456789abcdef0123456789abcdef")!
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        let lumifone = BrowserProfile(browser: .chrome, directory: "Profile 7", name: "Lumifone")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let profiles = [lumifone, personal, joe]
        XCTAssertEqual(DestinationPresentation.destinations(for: page, profiles: profiles, notionInstalled: true),
                       [.notion, .browser(joe), .browser(personal), .browser(lumifone)])
        XCTAssertEqual(DestinationPresentation.destinations(for: page, profiles: profiles, notionInstalled: false),
                       [.browser(joe), .browser(personal), .browser(lumifone)])
        XCTAssertEqual(DestinationPresentation.destinations(for: page, profiles: [], notionInstalled: true), [.notion])
        let wrapped = safeLink(page.absoluteString)
        XCTAssertEqual(DestinationPresentation.destinations(for: wrapped, profiles: profiles, notionInstalled: true),
                       [.browser(joe), .browser(personal), .browser(lumifone)])
        XCTAssertEqual(BrowserLaunchRequest(url: wrapped, profile: joe).arguments.last, wrapped.absoluteString)
        let help = URL(string: "https://www.notion.com/help")!
        XCTAssertEqual(DestinationPresentation.destinations(for: help, profiles: profiles, notionInstalled: true),
                       [.browser(personal), .browser(joe), .browser(lumifone)])
    }

    func testNativeNotionRequestPassesOriginalHTTPPageURLToInstalledApp() {
        let page = URL(string: "https://app.notion.com/p/0123456789abcdef0123456789abcdef?source=fixture")!
        let request = NotionLaunchRequest(url: page)
        XCTAssertEqual(request?.bundleIdentifier, "notion.id")
        XCTAssertEqual(request?.url, page)
        XCTAssertNil(NotionLaunchRequest(url: safeLink(page.absoluteString)))
        XCTAssertNil(NotionLaunchRequest(url: URL(string: "https://www.notion.com/help")!))
    }

    @MainActor func testSelectingNativeNotionDispatchesOriginalURLAndReturnsFailure() {
        let page = URL(string: "https://app.notion.com/p/0123456789abcdef0123456789abcdef")!
        var browserCalls = 0
        var receivedURL: URL?
        var resultWasFailure = false
        DestinationLauncher.open(page, in: .notion, browserOpener: { _, _, _ in browserCalls += 1 },
                                 notionOpener: { url, completion in
                                     receivedURL = url
                                     completion(.failure(BrowserLaunchError.couldNotStart("fixture")))
                                 }, completion: { result in
                                     if case .failure = result { resultWasFailure = true }
                                 })
        XCTAssertEqual(receivedURL, page)
        XCTAssertEqual(browserCalls, 0)
        XCTAssertTrue(resultWasFailure, "the chooser must receive a native launch failure so it can unlock and show an error")
    }

    @MainActor func testSavedNotionPageRouteShowsChooserWarning() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "app.notion.com", profileID: "chrome:Default")])
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        var browserLaunches = 0
        var fallbacks: [(URL, [String])] = []
        let app = AppDelegate(ruleStore: store, profileProvider: { ([joe], []) },
                              browserOpener: { _, _, _ in browserLaunches += 1 },
                              notionAvailable: { true },
                              fallbackObserver: { url, issues in fallbacks.append((url, issues)) })
        let page = URL(string: "https://app.notion.com/p/0123456789abcdef0123456789abcdef")!
        app.application(NSApplication.shared, open: [page])
        XCTAssertEqual(browserLaunches, 0)
        XCTAssertEqual(fallbacks.count, 1)
        XCTAssertEqual(fallbacks[0].0, page)
        XCTAssertTrue(fallbacks[0].1.contains { $0.contains("saved route is paused") })
    }

    // MARK: - Feature 1: URL Formatting & Big Header

    func testURLDisplayFormatterSplitsRegistrableDomainAndPublicSuffixes() {
        XCTAssertEqual(
            URLDisplayFormatter.splitHost("example.com"),
            HostDisplayParts(prefix: "", registrableDomain: "example.com", suffix: "")
        )
        XCTAssertEqual(
            URLDisplayFormatter.splitHost("docs.sub.example.com"),
            HostDisplayParts(prefix: "docs.sub.", registrableDomain: "example.com", suffix: "")
        )
        XCTAssertEqual(
            URLDisplayFormatter.splitHost("shop.rave-yoga.co.uk"),
            HostDisplayParts(prefix: "shop.", registrableDomain: "rave-yoga.co.uk", suffix: "")
        )
        XCTAssertEqual(
            URLDisplayFormatter.splitHost("localhost", port: 3000),
            HostDisplayParts(prefix: "", registrableDomain: "localhost", suffix: ":3000")
        )
        XCTAssertEqual(
            URLDisplayFormatter.splitHost("127.0.0.1"),
            HostDisplayParts(prefix: "", registrableDomain: "127.0.0.1", suffix: "")
        )
    }

    func testURLDisplayFormatterShowsRegistrableDomainFullHostPathQueryChipAndSafeLinkFlag() {
        let hostOnly = URLDisplayFormatter.header(for: URL(string: "https://example.com/")!)
        XCTAssertEqual(hostOnly.primary, .host(HostDisplayParts(prefix: "", registrableDomain: "example.com", suffix: "")))
        XCTAssertEqual(hostOnly.primary.text, "example.com")
        XCTAssertNil(hostOnly.detail)
        XCTAssertEqual(hostOnly.queryParamCount, 0)
        XCTAssertNil(hostOnly.queryParamChipText)
        XCTAssertFalse(hostOnly.hasDetailLine)
        XCTAssertFalse(hostOnly.isWrapped)

        // Subdomain-only URL shows registrable domain on line 1 and full host on line 2
        let subdomainOnly = URLDisplayFormatter.header(for: URL(string: "https://admin.shopify.com/#top")!)
        XCTAssertEqual(subdomainOnly.primary.text, "shopify.com")
        XCTAssertEqual(subdomainOnly.detail, "admin.shopify.com")
        XCTAssertEqual(subdomainOnly.queryParamCount, 0)
        XCTAssertTrue(subdomainOnly.hasDetailLine)

        // Path + query + fragment: never shows raw query or fragment; counts query params
        let withPath = URLDisplayFormatter.header(for: URL(string: "https://docs.example.com/guide/start?tab=mac&q=hello%20world#top")!)
        XCTAssertEqual(withPath.primary, .host(HostDisplayParts(prefix: "docs.", registrableDomain: "example.com", suffix: "")))
        XCTAssertEqual(withPath.primary.text, "example.com")
        XCTAssertEqual(withPath.detail, "docs.example.com/guide/start")
        XCTAssertEqual(withPath.queryParamCount, 2)
        XCTAssertEqual(withPath.queryParamChipText, "+2 params")
        XCTAssertTrue(withPath.hasDetailLine)
        XCTAssertTrue(withPath.tooltip.contains("https://docs.example.com/guide/start?tab=mac&q=hello%20world#top"))

        // Single query param uses singular "+1 param"
        let wrappedWithPath = URLDisplayFormatter.header(for: safeLink("https://docs.example.com/guide?id=1"))
        XCTAssertEqual(wrappedWithPath.primary.text, "example.com")
        XCTAssertTrue(wrappedWithPath.isWrapped)
        XCTAssertEqual(wrappedWithPath.detail, "docs.example.com/guide")
        XCTAssertEqual(wrappedWithPath.queryParamCount, 1)
        XCTAssertEqual(wrappedWithPath.queryParamChipText, "+1 param")
        XCTAssertTrue(wrappedWithPath.tooltip.contains("https://docs.example.com/guide?id=1"))
        XCTAssertTrue(wrappedWithPath.tooltip.contains("safelinks.protection.outlook.com"))

        // Teams Safe Link unwraps to registrable domain + full host/path
        let teamsWrapped = URLDisplayFormatter.header(for: teamsSafeLink(queryItems: [
            URLQueryItem(name: "url", value: "https://photos.app.goo.gl/2zfZd5aoWS18DRdu8"),
            URLQueryItem(name: "bg", value: "#f0f0f0"),
            URLQueryItem(name: "fg", value: "#242424")
        ]))
        XCTAssertEqual(teamsWrapped.primary.text, "goo.gl")
        XCTAssertEqual(teamsWrapped.detail, "photos.app.goo.gl/2zfZd5aoWS18DRdu8")
        XCTAssertEqual(teamsWrapped.queryParamCount, 0)
        XCTAssertTrue(teamsWrapped.isWrapped)
        XCTAssertTrue(teamsWrapped.tooltip.contains("https://photos.app.goo.gl/2zfZd5aoWS18DRdu8"))
        XCTAssertTrue(teamsWrapped.tooltip.contains("teams.public.onecdn.static.microsoft"))

        // Malformed Teams Safe Link shows wrapper registrable domain alone, path only, and query chip
        let malformedTeams = URLDisplayFormatter.header(for: teamsSafeLink(queryItems: [
            URLQueryItem(name: "bg", value: "#f0f0f0"),
            URLQueryItem(name: "fg", value: "#242424"),
            URLQueryItem(name: "fg2", value: "#9092c1")
        ]))
        XCTAssertEqual(malformedTeams.primary.text, "static.microsoft")
        XCTAssertEqual(malformedTeams.detail, "teams.public.onecdn.static.microsoft/evergreen-assets/safelinks/2/atp-safelinks.html")
        XCTAssertEqual(malformedTeams.queryParamCount, 3)
        XCTAssertEqual(malformedTeams.queryParamChipText, "+3 params")
        XCTAssertFalse(malformedTeams.isWrapped)

        let wrappedHostOnly = URLDisplayFormatter.header(for: safeLink("https://example.com/"))
        XCTAssertEqual(wrappedHostOnly.primary.text, "example.com")
        XCTAssertTrue(wrappedHostOnly.isWrapped)
        XCTAssertNil(wrappedHostOnly.detail)
        XCTAssertEqual(wrappedHostOnly.queryParamCount, 0)
    }

    func testURLDisplayFormatterCollapsesLongTokenAndIDSegmentsAndCountsParams() {
        // UUID, 24-char ObjectId, 32-char hex, Drive ID, JWT, and base64 with '=' collapse to '…'
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/workspace/550e8400-e29b-41d4-a716-446655440000/reports"),
            "/workspace/…/reports"
        )
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/orders/507f1f77bcf86cd799439011/receipt"),
            "/orders/…/receipt"
        )
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/p/0123456789abcdef0123456789abcdef"),
            "/p/…"
        )
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/spreadsheets/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit"),
            "/spreadsheets/d/…/edit"
        )
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/auth/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123def456/callback"),
            "/auth/…/callback"
        )
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/verify/Zm9vYmFyYmF6MTIzNA==/done"),
            "/verify/…/done"
        )
        // Consecutive tokens coalesce to a single '…'
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/a/507f1f77bcf86cd799439011/0123456789abcdef0123456789abcdef/view"),
            "/a/…/view"
        )
        // Short Google Photos code (< 24 chars) and readable lowercase slugs stay intact
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/2zfZd5aoWS18DRdu8"),
            "/2zfZd5aoWS18DRdu8"
        )
        XCTAssertEqual(
            URLDisplayFormatter.formattedPath("/blog/how-to-configure-routing-rules"),
            "/blog/how-to-configure-routing-rules"
        )

        // Giant link with 6 query params and fragment
        let giant = URL(string: "https://docs.sub.example.com/items/550e8400-e29b-41d4-a716-446655440000/details?a=1&b=2&c=3&d=4&e=5&f=6#section-2")!
        let header = URLDisplayFormatter.header(for: giant)
        XCTAssertEqual(header.primary.text, "example.com")
        XCTAssertEqual(header.detail, "docs.sub.example.com/items/…/details")
        XCTAssertEqual(header.queryParamCount, 6)
        XCTAssertEqual(header.queryParamChipText, "+6 params")
        XCTAssertTrue(header.tooltip.contains("?a=1&b=2&c=3&d=4&e=5&f=6#section-2"))
    }

    func testURLDisplayFormatterFormatsMailtoSingleAndMultiRecipientTruncation() throws {
        let empty = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:?subject=Hi")!))
        let emptyHeader = URLDisplayFormatter.header(for: empty)
        XCTAssertEqual(emptyHeader.primary, .plain("(no recipient)"))
        XCTAssertEqual(emptyHeader.detail, "Hi")

        let single = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:test@example.com")!))
        let singleHeader = URLDisplayFormatter.header(for: single)
        XCTAssertEqual(singleHeader.primary, .recipients(displayed: "test@example.com", overflowCount: 0))
        XCTAssertEqual(singleHeader.primary.text, "test@example.com")
        XCTAssertNil(singleHeader.detail)

        let twoShort = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:a@b.co,c@d.co?subject=Quick")!))
        let twoShortHeader = URLDisplayFormatter.header(for: twoShort)
        XCTAssertEqual(twoShortHeader.primary, .recipients(displayed: "a@b.co, c@d.co", overflowCount: 0))
        XCTAssertEqual(twoShortHeader.primary.text, "a@b.co, c@d.co")
        XCTAssertEqual(twoShortHeader.detail, "Quick")

        let threeShort = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:a@b.co,c@d.co,e@f.co")!))
        let threeShortHeader = URLDisplayFormatter.header(for: threeShort)
        XCTAssertEqual(threeShortHeader.primary, .recipients(displayed: "a@b.co, c@d.co", overflowCount: 1))
        XCTAssertEqual(threeShortHeader.primary.text, "a@b.co, c@d.co +1")
        XCTAssertTrue(threeShortHeader.tooltip.contains("e@f.co"))

        let twoNormal = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:test@example.com,second@example.com?subject=Hello")!))
        let twoNormalHeader = URLDisplayFormatter.header(for: twoNormal)
        XCTAssertEqual(twoNormalHeader.primary, .recipients(displayed: "test@example.com", overflowCount: 1))
        XCTAssertEqual(twoNormalHeader.primary.text, "test@example.com +1")
        XCTAssertEqual(twoNormalHeader.detail, "Hello")
        XCTAssertTrue(twoNormalHeader.tooltip.contains("test@example.com, second@example.com"))

        let threeNormal = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com,bob@example.com,carol@example.com")!))
        let threeNormalHeader = URLDisplayFormatter.header(for: threeNormal)
        XCTAssertEqual(threeNormalHeader.primary, .recipients(displayed: "alice@example.com", overflowCount: 2))
        XCTAssertEqual(threeNormalHeader.primary.text, "alice@example.com +2")
    }

    @MainActor func testChooserWindowTopHeaderHighlightsRegistrableDomainAndShowsSafeLinkTagAndSourceApp() throws {
        let profiles = [
            BrowserProfile(browser: .edge, directory: "Default", name: "Personal"),
            BrowserProfile(browser: .chrome, directory: "Default", name: "Work"),
            BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        ]
        let wrappedURL = safeLink("https://admin.shopify.com/store/demo/orders?x=1&y=2")
        let safariURL = AppAssetCache.shared.appURL(forBundleIdentifier: BrowserKind.safari.bundleIdentifier)
        let source = SourceApp(name: "Outlook", bundleIdentifier: BrowserKind.safari.bundleIdentifier, bundleURL: safariURL)
        let chooser = ChooserWindowController(
            url: wrappedURL,
            destinations: profiles.map(ChooserDestination.browser),
            issues: ["Saved route unavailable for shopify.com."],
            sourceApp: source,
            choose: { _, _ in },
            closed: { _ in }
        )
        let window = try XCTUnwrap(chooser.window)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        XCTAssertEqual(window.contentLayoutRect.width, ChooserView.width)
        let allViews = allSubviews(of: contentView)
        let headerView = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "chooser-header" })
        let scrollView = try XCTUnwrap(contentView.subviews.compactMap { $0 as? NSScrollView }.first)
        // Header sits ABOVE the rows (higher minY in standard AppKit bottom-up coordinates)
        XCTAssertGreaterThan(headerView.frame.minY, scrollView.frame.minY)
        XCTAssertGreaterThanOrEqual(headerView.frame.minY, scrollView.frame.maxY)

        // Old footer is completely gone
        let allLabels = allViews.compactMap { $0 as? NSTextField }
        XCTAssertNil(allLabels.first { $0.identifier?.rawValue == "footer-primary" })
        XCTAssertNil(allLabels.first { $0.identifier?.rawValue == "footer-detail" })

        let sourceLabel = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-source-app" })
        let sourceRow = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "header-source-row" })
        XCTAssertFalse(sourceRow.isHidden)
        XCTAssertEqual(sourceLabel.stringValue, "from Outlook")

        let primary = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-primary" })
        let detail = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-detail" })
        let queryChip = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "header-query-chip" })
        let queryChipLabel = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-query-chip-label" })
        let safeLinkPill = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "header-safe-link-pill" })
        let safeLinkTag = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-safe-link-tag" })
        let warningBanner = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "header-warning-banner" })
        let warningLabel = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-warning" })

        XCTAssertEqual(primary.stringValue, "shopify.com")
        XCTAssertEqual(detail.stringValue, "admin.shopify.com/store/demo/orders")
        XCTAssertFalse(detail.isHidden)
        XCTAssertEqual(detail.maximumNumberOfLines, 1)
        XCTAssertEqual(detail.lineBreakMode, .byTruncatingMiddle)
        XCTAssertFalse(queryChip.isHidden)
        XCTAssertEqual(queryChipLabel.stringValue, "+2 params")
        XCTAssertFalse(safeLinkPill.isHidden)
        XCTAssertEqual(safeLinkTag.stringValue, "wrapped by Safe Links")
        XCTAssertFalse(warningBanner.isHidden)
        XCTAssertTrue(warningLabel.stringValue.contains("Saved route unavailable"))
        XCTAssertTrue(primary.toolTip?.contains("https://admin.shopify.com/store/demo/orders?x=1&y=2") == true)
        XCTAssertTrue(primary.toolTip?.contains("safelinks.protection.outlook.com") == true)

        let attr = primary.attributedStringValue
        let domainFont = try XCTUnwrap(attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(domainFont.pointSize, 21)
        XCTAssertEqual(primary.font?.pointSize, 21)
        XCTAssertTrue(NSFontManager.shared.traits(of: domainFont).contains(.boldFontMask))
        let minimumLineHeight = floor(domainFont.ascender - domainFont.descender + domainFont.leading)
        XCTAssertGreaterThanOrEqual(primary.frame.height, minimumLineHeight, "Primary 21pt label must never clip vertically")
    }

    @MainActor func testHeaderPrimaryLabelNeverClipsAcrossHostAndMailtoAndQueryChipStaysVisible() throws {
        let profiles = [
            BrowserProfile(browser: .edge, directory: "Default", name: "Personal"),
            BrowserProfile(browser: .chrome, directory: "Default", name: "Work")
        ]
        let longURL = URL(string: "https://teams.public.onecdn.static.microsoft/evergreen-assets/safelinks/2/atp-safelinks.html?a=1&b=2&c=3&d=4&e=5&f=6")!
        let chooser = ChooserWindowController(
            url: longURL,
            destinations: profiles.map(ChooserDestination.browser),
            issues: [],
            choose: { _, _ in },
            closed: { _ in }
        )
        let window = try XCTUnwrap(chooser.window)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        let views = allSubviews(of: contentView)
        let labels = views.compactMap { $0 as? NSTextField }
        let primary = try XCTUnwrap(labels.first { $0.identifier?.rawValue == "header-primary" })
        let detail = try XCTUnwrap(labels.first { $0.identifier?.rawValue == "header-detail" })
        let queryChip = try XCTUnwrap(views.first { $0.identifier?.rawValue == "header-query-chip" })
        let queryChipLabel = try XCTUnwrap(labels.first { $0.identifier?.rawValue == "header-query-chip-label" })

        XCTAssertEqual(primary.stringValue, "static.microsoft")
        let hostFont = try XCTUnwrap(primary.font)
        XCTAssertEqual(hostFont.pointSize, 21)
        XCTAssertGreaterThanOrEqual(primary.frame.height, floor(hostFont.ascender - hostFont.descender + hostFont.leading))
        XCTAssertEqual(queryChipLabel.stringValue, "+6 params")
        XCTAssertFalse(queryChip.isHidden)
        XCTAssertGreaterThanOrEqual(queryChip.frame.width, queryChipLabel.intrinsicContentSize.width)
        XCTAssertLessThanOrEqual(detail.frame.maxX, queryChip.frame.minX)

        // Reuse for mailto and verify mailto primary also never clips
        let mailto = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com?subject=Quarterly%20Review")!))
        chooser.configure(
            mailto: mailto,
            destinations: [.copyAddress],
            choose: { _, _ in },
            closed: { _ in }
        )
        contentView.layoutSubtreeIfNeeded()
        let mailtoFont = try XCTUnwrap(primary.font)
        XCTAssertEqual(mailtoFont.pointSize, 20)
        XCTAssertGreaterThanOrEqual(primary.frame.height, floor(mailtoFont.ascender - mailtoFont.descender + mailtoFont.leading))
        XCTAssertTrue(queryChip.isHidden)
    }

    // MARK: - Feature 2: Keyword Profile Hints

    func testKeywordHintsMatchBuiltInKeywordsAndConditionalYogo() {
        let rave = BrowserProfile(browser: .chrome, directory: "Profile 8", name: "RAVE Yoga")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE & THE JUICE")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let profiles = [personal, joe, rave, safari]

        for link in [
            "https://rave-yoga.dk/classes",
            "https://example.com/search?q=Rave%20Yoga",
            "https://example.com/search?q=rave+yoga",
            "https://www.klaviyo.com/campaigns",
            "https://admin.shopify.com/store/demo",
            "https://demo-store.myshopify.com/admin",
            "https://app.yogo.dk/rave/schedule",
            "https://hover.com/control_panel",
            "https://www.hover.com/domains",
            "https://help.hover.com/hc/en-us"
        ] {
            XCTAssertEqual(ProfileHints.suggestedProfileID(for: URL(string: link)!, profiles: profiles), "chrome:Profile 8", link)
        }

        // yogo without rave and non-host "hover" / "hoover" occurrences must NOT match RAVE Yoga
        for link in [
            "https://app.yogo.dk/studio/schedule",
            "https://example.com/hover",
            "https://example.com/?q=hover.com",
            "https://example.com/hoover/report",
            "https://not-hover.com/",
            "https://hover.com.evil.test/"
        ] {
            XCTAssertNil(ProfileHints.suggestedProfileID(for: URL(string: link)!, profiles: profiles), link)
        }

        for link in [
            "https://business.facebook.com/latest/home",
            "https://www.facebook.com/business/tools",
            "https://adsmanager.facebook.com/adsmanager/manage",
            "https://tagmanager.google.com/#/home",
            "https://analytics.google.com/analytics/web/"
        ] {
            XCTAssertEqual(ProfileHints.suggestedProfileID(for: URL(string: link)!, profiles: profiles), "edge:Default", link)
        }

        XCTAssertEqual(
            ProfileHints.suggestedProfileID(for: URL(string: "https://joejuice.sharepoint.com/sites/intranet")!, profiles: profiles),
            "chrome:Default"
        )

        // Safe Link inspects embedded destination and ignores wrapper metadata
        let wrappedRave = safeLink("https://www.klaviyo.com/flows")
        XCTAssertEqual(ProfileHints.suggestedProfileID(for: wrappedRave, profiles: profiles), "chrome:Profile 8")
        let metadataOnly = URL(string: "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fexample.com%2F&data=klaviyo")!
        XCTAssertNil(ProfileHints.suggestedProfileID(for: metadataOnly, profiles: profiles))

        // Unrelated URL produces no hint
        XCTAssertNil(ProfileHints.suggestedProfileID(for: URL(string: "https://example.com/about")!, profiles: profiles))
    }

    @MainActor func testKeywordHintsSkipUninstalledProfilesAndMarkSuggestedRowFirst() throws {
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        let rave = BrowserProfile(browser: .chrome, directory: "Profile 8", name: "RAVE Yoga")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let url = URL(string: "https://www.klaviyo.com/campaigns")!

        // When Profile 8 is not installed, hint is skipped
        XCTAssertNil(ProfileHints.suggestedProfileID(for: url, profiles: [personal, joe, safari]))

        // When installed, Profile 8 moves to index 0 while others keep order
        let hintID = ProfileHints.suggestedProfileID(for: url, profiles: [personal, joe, rave, safari])
        XCTAssertEqual(hintID, "chrome:Profile 8")
        let destinations = DestinationPresentation.destinations(for: url, profiles: [personal, joe, rave, safari], notionInstalled: false, suggestedProfileID: hintID)
        XCTAssertEqual(destinations, [.browser(rave), .browser(personal), .browser(joe), .browser(safari)])

        let chooser = ChooserWindowController(url: url, destinations: destinations, issues: [], suggestedProfileID: hintID, choose: { _, _ in }, closed: { _ in })
        let window = try XCTUnwrap(chooser.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(window.contentViewController?.view.subviews.compactMap { $0 as? NSScrollView }.first)
        scroll.documentView?.layoutSubtreeIfNeeded()
        let rows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(rows.count, 4)

        let firstShortcut = allSubviews(of: rows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "shortcut" }
        let firstProfile = allSubviews(of: rows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "profile" }
        let firstBadge = allSubviews(of: rows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }
        let secondBadge = allSubviews(of: rows[1]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }
        XCTAssertEqual(firstShortcut?.stringValue, "1.")
        XCTAssertEqual(firstProfile?.stringValue, "RAVE Yoga")
        XCTAssertEqual(firstBadge?.stringValue, "suggested")
        XCTAssertNil(secondBadge)
    }

    @MainActor func testSavedRoutingRulesBeatKeywordHintsAndHintsNeverAutoOpen() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "www.klaviyo.com", profileID: "safari:safari")])

        let rave = BrowserProfile(browser: .chrome, directory: "Profile 8", name: "RAVE Yoga")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var opened: [(URL, String)] = []
        var fallbacks: [URL] = []
        let app = AppDelegate(
            ruleStore: store,
            profileProvider: { ([rave, safari], []) },
            browserOpener: { url, profile, completion in
                opened.append((url, profile.id))
                completion(.success(()))
            },
            fallbackObserver: { url, _ in fallbacks.append(url) }
        )

        let ruledURL = URL(string: "https://www.klaviyo.com/campaigns")!
        let hintedOnlyURL = URL(string: "https://admin.shopify.com/store/demo")!
        app.application(NSApplication.shared, open: [ruledURL, hintedOnlyURL])

        XCTAssertEqual(opened.count, 1, "Saved rule auto-opens; keyword hint must never auto-open")
        XCTAssertEqual(opened[0].0, ruledURL)
        XCTAssertEqual(opened[0].1, "safari:safari")
        XCTAssertEqual(fallbacks, [hintedOnlyURL])
    }

    // MARK: - Feature 3: mailto: Chooser

    func testMailtoParsingHandlesMultipleRecipientsSubjectBodyCcBccAndDisplayNames() throws {
        let simple = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com")!))
        XCTAssertEqual(simple.to, ["alice@example.com"])
        XCTAssertEqual(simple.copyableAddresses, "alice@example.com")
        XCTAssertTrue(simple.cc.isEmpty)
        XCTAssertTrue(simple.bcc.isEmpty)
        XCTAssertNil(simple.subject)
        XCTAssertNil(simple.body)

        let complexURL = URL(string: "MAILTO:alice@example.com,bob+tag@example.com?to=carol@example.com,alice@example.com&CC=d1@example.com,d2@example.com&bcc=secret@example.com&Subject=Hello%20World%20%2B%20More&body=Line%201%0ALine%202%20(1+1=2)")!
        let complex = try XCTUnwrap(MailtoLink.parse(complexURL))
        XCTAssertEqual(complex.to, ["alice@example.com", "bob+tag@example.com", "carol@example.com"])
        XCTAssertEqual(complex.copyableAddresses, "alice@example.com, bob+tag@example.com, carol@example.com")
        XCTAssertEqual(complex.cc, ["d1@example.com", "d2@example.com"])
        XCTAssertEqual(complex.bcc, ["secret@example.com"])
        XCTAssertEqual(complex.subject, "Hello World + More")
        XCTAssertEqual(complex.body, "Line 1\nLine 2 (1+1=2)")

        let displayNameURL = URL(string: "mailto:%22Smith,%20Alice%22%20%3Calice@example.com%3E,bob@example.com")!
        let displayName = try XCTUnwrap(MailtoLink.parse(displayNameURL))
        XCTAssertEqual(displayName.to, ["alice@example.com", "bob@example.com"])
        XCTAssertEqual(displayName.copyableAddresses, "alice@example.com, bob@example.com")

        XCTAssertNil(MailtoLink.parse(URL(string: "https://example.com")!))
        XCTAssertNil(MailtoLink.parse(URL(string: "tel:12345678")!))
    }

    func testMailtoGmailComposeURLMappingAndPercentEncoding() throws {
        let mailto = try XCTUnwrap(MailtoLink.parse(
            URL(string: "mailto:alice@example.com,bob@example.com?subject=Q%26A%20%2B%20Notes%20100%25&body=Line%201%0ALine%202&cc=carol@example.com&bcc=dave@example.com")!
        ))
        let gmailURL = mailto.gmailComposeURL(authUser: "sender@example.com")
        XCTAssertEqual(
            gmailURL.absoluteString,
            "https://mail.google.com/mail/?authuser=sender%40example.com&view=cm&fs=1&to=alice%40example.com%2Cbob%40example.com&su=Q%26A%20%2B%20Notes%20100%25&body=Line%201%0ALine%202&cc=carol%40example.com&bcc=dave%40example.com"
        )

        let minimal = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com")!))
        XCTAssertEqual(
            minimal.gmailComposeURL(authUser: "sender@example.com").absoluteString,
            "https://mail.google.com/mail/?authuser=sender%40example.com&view=cm&fs=1&to=alice%40example.com"
        )
    }

    func testMailtoDestinationsHideMissingAppsAndKeepCopyFirst() throws {
        let mailto = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com")!))
        let proton = URL(fileURLWithPath: "/Applications/Proton Mail.app")
        let apple = URL(fileURLWithPath: "/System/Applications/Mail.app")
        let outlook = URL(fileURLWithPath: "/Applications/Microsoft Outlook.app")

        let all = MailtoPresentation.destinations(
            for: mailto,
            availability: MailtoAvailability(protonMailURL: proton, appleMailURL: apple, edgeAvailable: true, outlookURL: outlook)
        )
        XCTAssertEqual(all, [.copyAddress, .protonMail(appURL: proton), .appleMail(appURL: apple), .gmailInEdge, .outlook(appURL: outlook)])

        let partial = MailtoPresentation.destinations(
            for: mailto,
            availability: MailtoAvailability(protonMailURL: nil, appleMailURL: apple, edgeAvailable: true, outlookURL: nil)
        )
        XCTAssertEqual(partial, [.copyAddress, .appleMail(appURL: apple), .gmailInEdge])

        let noneInstalled = MailtoPresentation.destinations(
            for: mailto,
            availability: MailtoAvailability(protonMailURL: nil, appleMailURL: nil, edgeAvailable: false, outlookURL: nil)
        )
        XCTAssertEqual(noneInstalled, [.copyAddress])

        let noRecipient = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:?subject=Share")!))
        let noRecipientItems = MailtoPresentation.destinations(
            for: noRecipient,
            availability: MailtoAvailability(protonMailURL: nil, appleMailURL: apple, edgeAvailable: false, outlookURL: nil)
        )
        XCTAssertEqual(noRecipientItems, [.appleMail(appURL: apple)])
    }

    @MainActor func testMailtoLauncherDispatchesCopyNativeAppsAndGmailInEdge() throws {
        let url = URL(string: "mailto:alice@example.com,bob@example.com?subject=Hi")!
        let mailto = try XCTUnwrap(MailtoLink.parse(url))
        let proton = URL(fileURLWithPath: "/Applications/Proton Mail.app")
        let apple = URL(fileURLWithPath: "/System/Applications/Mail.app")
        let outlook = URL(fileURLWithPath: "/Applications/Microsoft Outlook.app")

        var copiedText: String?
        var openedApps: [(URL, URL)] = []
        var openedBrowsers: [(URL, BrowserProfile)] = []

        MailtoLauncher.open(mailto, in: .copyAddress,
                            browserOpener: { _, _, _ in XCTFail("Should not open browser") },
                            appOpener: { _, _, _ in XCTFail("Should not open mail app") },
                            pasteboardWriter: { copiedText = $0 },
                            completion: { _ in })
        XCTAssertEqual(copiedText, "alice@example.com, bob@example.com")

        for (dest, expectedApp) in [
            (MailtoDestination.protonMail(appURL: proton), proton),
            (MailtoDestination.appleMail(appURL: apple), apple),
            (MailtoDestination.outlook(appURL: outlook), outlook)
        ] {
            MailtoLauncher.open(mailto, in: dest,
                                browserOpener: { _, _, _ in XCTFail("Should not open browser") },
                                appOpener: { link, app, done in openedApps.append((link, app)); done(.success(())) },
                                pasteboardWriter: { _ in XCTFail("Should not copy") },
                                completion: { _ in })
            XCTAssertEqual(openedApps.last?.0, url)
            XCTAssertEqual(openedApps.last?.1, expectedApp)
        }

        MailtoLauncher.open(mailto, in: .gmailInEdge,
                            browserOpener: { link, profile, done in openedBrowsers.append((link, profile)); done(.success(())) },
                            appOpener: { _, _, _ in XCTFail("Should not open native app") },
                            pasteboardWriter: { _ in XCTFail("Should not copy") },
                            completion: { _ in })
        XCTAssertEqual(openedBrowsers.count, 1)
        XCTAssertEqual(openedBrowsers[0].0, mailto.gmailComposeURL())
        XCTAssertEqual(openedBrowsers[0].1.id, "edge:Default")
    }

    @MainActor func testMailtoNeverFallsThroughToBrowserRulesOrBrowserChooser() throws {
        let suite = "test.browserchooser.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        try store.save([RoutingRule(host: "joejuice", profileID: "chrome:Default", matchKind: .urlText)])

        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        var browserOpens = 0
        var browserFallbacks = 0
        var mailtoObserved: [(MailtoLink, [MailtoDestination])] = []
        let availability = MailtoAvailability(
            protonMailURL: URL(fileURLWithPath: "/Applications/Proton Mail.app"),
            appleMailURL: URL(fileURLWithPath: "/System/Applications/Mail.app"),
            edgeAvailable: true,
            outlookURL: URL(fileURLWithPath: "/Applications/Microsoft Outlook.app")
        )

        let app = AppDelegate(
            ruleStore: store,
            profileProvider: { ([joe], []) },
            browserOpener: { _, _, _ in browserOpens += 1 },
            fallbackObserver: { _, _ in browserFallbacks += 1 },
            mailtoAvailabilityProvider: { availability },
            mailtoObserver: { mailto, destinations in mailtoObserved.append((mailto, destinations)) }
        )

        let mailtoURL = URL(string: "mailto:person@joejuice.com?subject=Store%20Update")!
        XCTAssertEqual(URLRouter.validatedIncomingURL(mailtoURL), mailtoURL)
        XCTAssertEqual(URLRouter.validatedIncomingURL(from: ["BrowserChooser", mailtoURL.absoluteString]), mailtoURL)
        app.application(NSApplication.shared, open: [mailtoURL])

        XCTAssertEqual(browserOpens, 0)
        XCTAssertEqual(browserFallbacks, 0)
        XCTAssertEqual(mailtoObserved.count, 1)
        XCTAssertEqual(mailtoObserved[0].0.to, ["person@joejuice.com"])
        XCTAssertEqual(mailtoObserved[0].0.subject, "Store Update")
        XCTAssertEqual(mailtoObserved[0].1.first, .copyAddress)
        XCTAssertEqual(mailtoObserved[0].1.count, 5)
    }

    @MainActor func testMailtoChooserWindowDefaultsToCopyOnReturnAndShowsHeader() throws {
        let mailto = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com,bob@example.com?subject=Quarterly%20Plan")!))
        let apple = URL(fileURLWithPath: "/System/Applications/Mail.app")
        let destinations: [MailtoDestination] = [.copyAddress, .appleMail(appURL: apple), .gmailInEdge]
        var chosen: [MailtoDestination] = []

        let chooser = ChooserWindowController(mailto: mailto, destinations: destinations, choose: { _, dest in
            chosen.append(dest)
        }, closed: { _ in })

        let window = try XCTUnwrap(chooser.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let viewController = try XCTUnwrap(window.contentViewController as? ChooserView)

        let allViews = allSubviews(of: try XCTUnwrap(window.contentView))
        let allLabels = allViews.compactMap { $0 as? NSTextField }
        let primary = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-primary" })
        let detail = try XCTUnwrap(allLabels.first { $0.identifier?.rawValue == "header-detail" })
        let sourceRow = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "header-source-row" })
        let settingsButton = try XCTUnwrap(allViews.first { $0.identifier?.rawValue == "settings-button" })
        XCTAssertEqual(primary.stringValue, "alice@example.com +1")
        XCTAssertEqual(detail.stringValue, "Quarterly Plan")
        XCTAssertFalse(detail.isHidden)
        XCTAssertTrue(sourceRow.isHidden)
        XCTAssertTrue(settingsButton.isHidden)

        // Return triggers default row 0 (Copy address)
        XCTAssertTrue(viewController.handleKeyDown(keyCode: 36, characters: "\r"))
        XCTAssertEqual(chosen, [.copyAddress])

        // Digit 2 triggers Apple Mail
        XCTAssertTrue(viewController.handleKeyDown(keyCode: 19, characters: "2"))
        XCTAssertEqual(chosen, [.copyAddress, .appleMail(appURL: apple)])

        // Digit 3 triggers Gmail in Edge
        XCTAssertTrue(viewController.handleKeyDown(keyCode: 20, characters: "3"))
        XCTAssertEqual(chosen, [.copyAddress, .appleMail(appURL: apple), .gmailInEdge])
    }

    func testInfoPlistRegistersMailtoScheme() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("App/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let urlTypes = try XCTUnwrap(plist["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = Set(urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        XCTAssertTrue(schemes.contains("http"))
        XCTAssertTrue(schemes.contains("https"))
        XCTAssertTrue(schemes.contains("mailto"))
    }

    func testLaunchAgentPlistEnablesKeepAliveAndInteractiveProcessType() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/local.browser-chooser.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["ProcessType"] as? String, "Interactive")
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        let args = try XCTUnwrap(plist["ProgramArguments"] as? [String])
        XCTAssertEqual(args, ["/Applications/Browser Chooser.app/Contents/MacOS/BrowserChooser", "--background"])
    }

    // MARK: - Feature 4: Source App Detection

    @MainActor func testSourceAppResolverHandlesSenderPIDAuditTokenFrontmostAndFiltering() throws {
        func makeGetURLEvent() -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor.appleEvent(
                withEventClass: AEEventClass(kInternetEventClass),
                eventID: AEEventID(kAEGetURL),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            event.setParam(NSAppleEventDescriptor(string: "https://example.com"), forKeyword: AEKeyword(keyDirectObject))
            return event
        }

        func makeAuditTokenDescriptor(pid: pid_t) -> NSAppleEventDescriptor {
            var token = audit_token_t()
            token.val.5 = UInt32(bitPattern: pid)
            let data = withUnsafeBytes(of: &token) { Data($0) }
            return NSAppleEventDescriptor(descriptorType: DescType(typeAuditToken), data: data)!
        }

        func makeKernelPIDDescriptor(pid: pid_t) -> NSAppleEventDescriptor {
            var value = pid
            let data = withUnsafeBytes(of: &value) { Data($0) }
            return NSAppleEventDescriptor(descriptorType: DescType(typeKernelProcessID), data: data)!
        }

        let outlookInfo = RunningAppInfo(
            pid: 101,
            name: "Microsoft Outlook",
            bundleIdentifier: "com.microsoft.Outlook",
            bundleURL: URL(fileURLWithPath: "/Applications/Microsoft Outlook.app")
        )
        let slackInfo = RunningAppInfo(
            pid: 202,
            name: "Slack",
            bundleIdentifier: "com.tinyspeck.slackmacgap",
            bundleURL: URL(fileURLWithPath: "/Applications/Slack.app")
        )
        let t3Info = RunningAppInfo(
            pid: 303,
            name: "T3 Code",
            bundleIdentifier: "com.t3code.app",
            bundleURL: URL(fileURLWithPath: "/Applications/T3 Code.app")
        )
        let selfInfo = RunningAppInfo(pid: 999, name: "Browser Chooser", bundleIdentifier: "dk.lvc.browserchooser")
        let daemonInfo = RunningAppInfo(pid: 404, name: "lsd", bundleIdentifier: "com.apple.lsd", isProhibited: true)
        let uiAgentInfo = RunningAppInfo(pid: 505, name: "CoreServicesUIAgent", bundleIdentifier: "com.apple.coreservices.uiagent")

        let appsByPID: [pid_t: RunningAppInfo] = [
            101: outlookInfo,
            202: slackInfo,
            303: t3Info,
            999: selfInfo,
            404: daemonInfo,
            505: uiAgentInfo
        ]

        // 1. Direct keySenderPIDAttr wins over frontmost app
        let resolverWithFrontmost = SourceAppResolver(
            currentPID: 999,
            currentBundleIdentifier: "dk.lvc.browserchooser",
            appForPID: { appsByPID[$0] },
            frontmostApp: { t3Info }
        )
        let pidAttrs: [AEKeyword: NSAppleEventDescriptor] = [
            AEKeyword(keySenderPIDAttr): NSAppleEventDescriptor(int32: 101)
        ]
        XCTAssertEqual(resolverWithFrontmost.resolve { pidAttrs[$0] }?.name, "Microsoft Outlook")
        XCTAssertEqual(resolverWithFrontmost.resolve { pidAttrs[$0] }?.displayLabel, "from Microsoft Outlook")

        // 2. Falls back to keyOriginalAddressAttr audit token when keySenderPIDAttr is a prohibited daemon
        let auditAttrs: [AEKeyword: NSAppleEventDescriptor] = [
            AEKeyword(keySenderPIDAttr): NSAppleEventDescriptor(int32: 404),
            AEKeyword(keyOriginalAddressAttr): makeAuditTokenDescriptor(pid: 202)
        ]
        XCTAssertEqual(resolverWithFrontmost.resolve { auditAttrs[$0] }?.name, "Slack")

        // 3. Falls back to keyAddressAttr audit token and typeKernelProcessID on a real NSAppleEventDescriptor
        let addrEvent = makeGetURLEvent()
        addrEvent.setAttribute(makeAuditTokenDescriptor(pid: 202), forKeyword: AEKeyword(keyAddressAttr))
        XCTAssertEqual(resolverWithFrontmost.resolve(from: addrEvent)?.name, "Slack")

        let kpidEvent = makeGetURLEvent()
        kpidEvent.setAttribute(makeKernelPIDDescriptor(pid: 101), forKeyword: AEKeyword(keyAddressAttr))
        XCTAssertEqual(resolverWithFrontmost.resolve(from: kpidEvent)?.name, "Microsoft Outlook")

        // 4. Falls back to frontmostApplication when event has no usable sender PID
        let noSenderEvent = makeGetURLEvent()
        XCTAssertEqual(resolverWithFrontmost.resolve(from: noSenderEvent)?.name, "T3 Code")

        // 5. Ignores self PID, prohibited daemons, and CoreServicesUIAgent; returns nil when frontmost is self or nil
        let selfOnlyResolver = SourceAppResolver(
            currentPID: 999,
            currentBundleIdentifier: "dk.lvc.browserchooser",
            appForPID: { appsByPID[$0] },
            frontmostApp: { selfInfo }
        )
        let ignoredAttrs: [AEKeyword: NSAppleEventDescriptor] = [
            AEKeyword(keySenderPIDAttr): NSAppleEventDescriptor(int32: 505),
            AEKeyword(keyAddressAttr): makeAuditTokenDescriptor(pid: 999)
        ]
        XCTAssertNil(selfOnlyResolver.resolve { ignoredAttrs[$0] })

        let unknownResolver = SourceAppResolver(
            currentPID: 999,
            currentBundleIdentifier: "dk.lvc.browserchooser",
            appForPID: { _ in nil },
            frontmostApp: { nil }
        )
        XCTAssertNil(unknownResolver.resolve(from: makeGetURLEvent()))
    }

    @MainActor func testHandleGetURLEventPassesResolvedSourceAppToTimingWithoutLoggingURL() {
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String] = []
            func append(_ line: String) {
                lock.lock(); storage.append(line); lock.unlock()
            }
            var lines: [String] {
                lock.lock(); defer { lock.unlock() }; return storage
            }
        }

        let collector = LineCollector()
        let timer = PerfTimer(enabled: true, sink: { collector.append($0) })
        let resolver = SourceAppResolver(
            currentPID: 999,
            currentBundleIdentifier: "dk.lvc.browserchooser",
            appForPID: { pid in
                pid == 321 ? RunningAppInfo(pid: 321, name: "Slack", bundleIdentifier: "com.tinyspeck.slackmacgap") : nil
            },
            frontmostApp: { nil }
        )
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        var observedURLs: [URL] = []
        let app = AppDelegate(
            profileProvider: { ([safari], []) },
            fallbackObserver: { url, _ in observedURLs.append(url) },
            sourceAppResolver: resolver,
            timer: timer
        )

        var token = audit_token_t()
        token.val.5 = UInt32(bitPattern: 321)
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kInternetEventClass),
            eventID: AEEventID(kAEGetURL),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(NSAppleEventDescriptor(string: "https://secret.example.com/private?token=xyz"), forKeyword: AEKeyword(keyDirectObject))
        event.setAttribute(NSAppleEventDescriptor(descriptorType: DescType(typeAuditToken), data: tokenData)!, forKeyword: AEKeyword(keyAddressAttr))
        let reply = NSAppleEventDescriptor.null()
        app.handleGetURLEvent(event, withReplyEvent: reply)

        XCTAssertEqual(observedURLs.map(\.absoluteString), ["https://secret.example.com/private?token=xyz"])
        XCTAssertEqual(collector.lines.count, 1)
        XCTAssertTrue(collector.lines[0].contains("source_app=\"Slack\""))
        XCTAssertFalse(collector.lines[0].contains("secret.example.com"))
        XCTAssertFalse(collector.lines[0].contains("token=xyz"))
    }

    @MainActor func testReusedChooserPanelSwitchesCleanlyBetweenMailtoAndBrowserRequests() throws {
        let appleMailURL = AppAssetCache.shared.appURL(forBundleIdentifier: MailtoConfiguration.appleMailBundleID)
            ?? URL(fileURLWithPath: "/System/Applications/Mail.app")
        let safariURL = AppAssetCache.shared.appURL(forBundleIdentifier: BrowserKind.safari.bundleIdentifier)
        let mailtoWithSubject = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com,bob@example.com?subject=Quarterly%20Plan")!))
        let mailtoDestinations: [MailtoDestination] = [.copyAddress, .appleMail(appURL: appleMailURL), .gmailInEdge]
        let outlookSource = SourceApp(name: "Outlook", bundleIdentifier: BrowserKind.safari.bundleIdentifier, bundleURL: safariURL)

        var mailtoChosen: [MailtoDestination] = []
        var mailtoClosedCount = 0
        let controller = ChooserWindowController(
            mailto: mailtoWithSubject,
            destinations: mailtoDestinations,
            sourceApp: outlookSource,
            choose: { _, dest in mailtoChosen.append(dest) },
            closed: { _ in mailtoClosedCount += 1 }
        )
        let originalWindow = try XCTUnwrap(controller.window)
        let mailtoRequestID = controller.requestID
        let viewController = try XCTUnwrap(originalWindow.contentViewController as? ChooserView)
        let scroll = try XCTUnwrap(originalWindow.contentView?.subviews.compactMap { $0 as? NSScrollView }.first)

        originalWindow.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(originalWindow.title, "Choose an email action")
        XCTAssertEqual(originalWindow.contentLayoutRect.width, ChooserView.width)

        let mailtoViews = allSubviews(of: try XCTUnwrap(originalWindow.contentView))
        let mailtoLabels = mailtoViews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(mailtoLabels.first { $0.identifier?.rawValue == "header-primary" }?.stringValue, "alice@example.com +1")
        XCTAssertEqual(mailtoLabels.first { $0.identifier?.rawValue == "header-detail" }?.stringValue, "Quarterly Plan")
        XCTAssertEqual(mailtoLabels.first { $0.identifier?.rawValue == "header-detail" }?.isHidden, false)
        XCTAssertEqual(mailtoViews.first { $0.identifier?.rawValue == "header-source-row" }?.isHidden, false)
        XCTAssertEqual(mailtoLabels.first { $0.identifier?.rawValue == "header-source-app" }?.stringValue, "from Outlook")
        XCTAssertEqual(mailtoViews.first { $0.identifier?.rawValue == "header-safe-link-pill" }?.isHidden, true)
        XCTAssertEqual(mailtoViews.first { $0.identifier?.rawValue == "settings-button" }?.isHidden, true)

        let mailtoRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(mailtoRows.count, 3)
        XCTAssertEqual(mailtoRows.compactMap { row in
            allSubviews(of: row).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "mailto-title" }?.stringValue
        }, ["Copy address", "Apple Mail", "Gmail"])
        XCTAssertNil(allSubviews(of: mailtoRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "browser" })
        let copyIconView = try XCTUnwrap(allSubviews(of: mailtoRows[0]).compactMap { $0 as? NSImageView }.first)
        XCTAssertNotNil(copyIconView.contentTintColor)

        // Show copied feedback, then dismiss (reusing panel rather than destroying it)
        controller.showCopiedFeedback(at: 0)
        XCTAssertEqual(allSubviews(of: mailtoRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "mailto-title" }?.stringValue, "Copied")
        XCTAssertEqual(allSubviews(of: mailtoRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "mailto-subtitle" }?.stringValue, "✓")
        controller.dismiss()
        XCTAssertEqual(mailtoClosedCount, 1)
        XCTAssertFalse(controller.shouldCloseOnResignKey)

        // Reuse the exact same panel for a wrapped browser request with path + suggested pill + warning + new source app
        let rave = BrowserProfile(browser: .chrome, directory: "Profile 8", name: "RAVE Yoga")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let browserURL = safeLink("https://docs.example.com/guide?tab=1")
        let browserDestinations: [ChooserDestination] = [.browser(rave), .browser(personal), .browser(joe), .browser(safari)]
        let slackSource = SourceApp(name: "Slack", bundleIdentifier: nil, bundleURL: nil)

        var browserChosen: [ChooserDestination] = []
        var browserClosedCount = 0
        controller.configure(
            url: browserURL,
            destinations: browserDestinations,
            issues: ["Sample warning"],
            suggestedProfileID: "chrome:Profile 8",
            sourceApp: slackSource,
            choose: { _, dest in browserChosen.append(dest) },
            closed: { _ in browserClosedCount += 1 }
        )

        XCTAssertTrue(controller.window === originalWindow)
        XCTAssertNotEqual(controller.requestID, mailtoRequestID)
        XCTAssertTrue(controller.shouldCloseOnResignKey)
        XCTAssertEqual(originalWindow.title, "Choose a browser")
        XCTAssertEqual(originalWindow.contentLayoutRect.width, ChooserView.width)

        originalWindow.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()

        let browserViews = allSubviews(of: try XCTUnwrap(originalWindow.contentView))
        let browserHeaderLabels = browserViews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(browserHeaderLabels.first { $0.identifier?.rawValue == "header-primary" }?.stringValue, "example.com")
        XCTAssertEqual(browserHeaderLabels.first { $0.identifier?.rawValue == "header-detail" }?.stringValue, "docs.example.com/guide")
        XCTAssertEqual(browserHeaderLabels.first { $0.identifier?.rawValue == "header-detail" }?.isHidden, false)
        XCTAssertEqual(browserViews.first { $0.identifier?.rawValue == "header-query-chip" }?.isHidden, false)
        XCTAssertEqual(browserHeaderLabels.first { $0.identifier?.rawValue == "header-query-chip-label" }?.stringValue, "+1 param")
        XCTAssertEqual(browserHeaderLabels.first { $0.identifier?.rawValue == "header-source-app" }?.stringValue, "from Slack")
        XCTAssertEqual(browserViews.first { $0.identifier?.rawValue == "header-source-row" }?.isHidden, false)
        XCTAssertEqual(browserViews.first { $0.identifier?.rawValue == "header-safe-link-pill" }?.isHidden, false)
        XCTAssertEqual(browserViews.first { $0.identifier?.rawValue == "header-warning-banner" }?.isHidden, false)
        XCTAssertEqual(browserViews.first { $0.identifier?.rawValue == "settings-button" }?.isHidden, false)

        let browserRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(browserRows.count, 4)
        XCTAssertEqual(browserRows.compactMap { row in
            allSubviews(of: row).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "browser" }?.stringValue
        }, ["Chrome", "Edge", "Chrome", "Safari"])
        XCTAssertEqual(browserRows.compactMap { row in
            allSubviews(of: row).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "profile" }?.stringValue
        }, ["RAVE Yoga", "Personal", "JOE", ""])
        XCTAssertNil(allSubviews(of: browserRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "mailto-title" })
        XCTAssertEqual(allSubviews(of: browserRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }?.stringValue, "suggested")
        XCTAssertNil(allSubviews(of: browserRows[1]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" })
        let reusedRow0Icon = try XCTUnwrap(allSubviews(of: browserRows[0]).compactMap { $0 as? NSImageView }.first)
        XCTAssertNil(reusedRow0Icon.contentTintColor, "Tint from previous Copy address row must be cleared")

        // Pressing Return triggers the browser callback, not the prior mailto callback
        XCTAssertTrue(viewController.handleKeyDown(keyCode: 36, characters: "\r"))
        XCTAssertEqual(browserChosen, [.browser(rave)])
        XCTAssertTrue(mailtoChosen.isEmpty)

        // Reuse again for a host-only browser URL without suggestion, source app, Safe Link, or warnings
        controller.configure(
            url: URL(string: "https://example.com/")!,
            destinations: [.browser(personal), .browser(joe), .browser(safari)],
            issues: [],
            suggestedProfileID: nil,
            sourceApp: nil,
            choose: { _, dest in browserChosen.append(dest) },
            closed: { _ in browserClosedCount += 1 }
        )
        originalWindow.contentView?.layoutSubtreeIfNeeded()
        let hostOnlyViews = allSubviews(of: try XCTUnwrap(originalWindow.contentView))
        let hostOnlyLabels = hostOnlyViews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(hostOnlyLabels.first { $0.identifier?.rawValue == "header-primary" }?.stringValue, "example.com")
        XCTAssertEqual(hostOnlyLabels.first { $0.identifier?.rawValue == "header-detail" }?.isHidden, true)
        XCTAssertEqual(hostOnlyViews.first { $0.identifier?.rawValue == "header-source-row" }?.isHidden, true)
        XCTAssertEqual(hostOnlyViews.first { $0.identifier?.rawValue == "header-safe-link-pill" }?.isHidden, true)
        XCTAssertEqual(hostOnlyViews.first { $0.identifier?.rawValue == "header-warning-banner" }?.isHidden, true)
        XCTAssertEqual(hostOnlyViews.first { $0.identifier?.rawValue == "settings-button" }?.isHidden, false)
        let hostOnlyRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertNil(allSubviews(of: hostOnlyRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" })

        // Reuse back to mailto without subject or source app and verify Copy address text reset from prior Copied state
        let mailtoNoSubject = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com")!))
        controller.configure(
            mailto: mailtoNoSubject,
            destinations: mailtoDestinations,
            sourceApp: nil,
            choose: { _, dest in mailtoChosen.append(dest) },
            closed: { _ in mailtoClosedCount += 1 }
        )
        originalWindow.contentView?.layoutSubtreeIfNeeded()
        let secondMailtoViews = allSubviews(of: try XCTUnwrap(originalWindow.contentView))
        let secondMailtoLabels = secondMailtoViews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(secondMailtoLabels.first { $0.identifier?.rawValue == "header-primary" }?.stringValue, "alice@example.com")
        XCTAssertEqual(secondMailtoLabels.first { $0.identifier?.rawValue == "header-detail" }?.isHidden, true)
        XCTAssertEqual(secondMailtoViews.first { $0.identifier?.rawValue == "header-source-row" }?.isHidden, true)
        XCTAssertEqual(secondMailtoViews.first { $0.identifier?.rawValue == "settings-button" }?.isHidden, true)
        let secondMailtoRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(allSubviews(of: secondMailtoRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "mailto-title" }?.stringValue, "Copy address")
        XCTAssertEqual(allSubviews(of: secondMailtoRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "mailto-subtitle" }?.stringValue, "↩")

        controller.dismiss()
        XCTAssertEqual(mailtoClosedCount, 2)
        XCTAssertEqual(browserClosedCount, 0)
    }

    @MainActor private func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }
}
