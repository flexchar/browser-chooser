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
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 296, height: 265))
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
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 296, height: 137))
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
        XCTAssertEqual(window.contentLayoutRect.height, 265)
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
}
