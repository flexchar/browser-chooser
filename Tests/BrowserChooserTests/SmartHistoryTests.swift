import AppKit
import Foundation
import XCTest
@testable import BrowserChooser

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) {
        self.current = initial
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(interval)
        lock.unlock()
    }
}

final class SmartHistoryTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "test.browserchooser.smart.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeIsolatedSeenStore(
        defaults: UserDefaults,
        knownDomains: [String] = []
    ) throws -> (dir: URL, store: SeenDomainStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seen-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = SeenDomainStore(
            fileURL: dir.appendingPathComponent("seen-domains.json"),
            settings: PhishingGuardSettings(defaults: defaults)
        )
        for domain in knownDomains {
            store.record(registrableDomain: domain)
        }
        return (dir, store)
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }

    // MARK: - Slice 1: Account normalization, extraction, rule matching, Settings & Guard

    func testNormalizedAccountAcceptsValidAndRejectsURLsAndMalformed() {
        XCTAssertEqual(RuleRouting.normalizedAccount("  TEAM@Studio.Example  "), "team@studio.example")
        XCTAssertEqual(RuleRouting.normalizedAccount("name+tag_1.dev@sub.example.dk"), "name+tag_1.dev@sub.example.dk")

        for invalid in [
            "",
            "   ",
            "notanemail",
            "a@b@c.com",
            "https://a@example.com",
            "http://a@example.com",
            "a@localhost",
            ".a@example.com",
            "a.@example.com",
            "a..b@example.com",
            "a@-example.com",
            "a@example-.com",
            "a@example..com",
            "a@example.com/path",
            "a@example.com?x=1",
            "a@example.com#frag",
            "a b@example.com",
            "name%a@example.com",
            "@example.com",
            "a@"
        ] {
            XCTAssertNil(RuleRouting.normalizedAccount(invalid), "Expected nil for \(invalid)")
        }
    }

    func testURLAccountExtractorHandlesAllowlistNestedContinueAndRejectsConflicts() {
        for raw in [
            "https://docs.google.com/spreadsheets/d/abc/edit?authuser=team@studio.example",
            "https://docs.google.com/spreadsheets/d/abc/edit?AUTHUSER=TEAM%40Studio.Example",
            "https://accounts.google.com/o/oauth2/auth?client_id=abc&login_hint=team%40studio.example",
            "https://app.example.org/auth?email=team%40studio.example",
            "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmail.google.com%2Fmail%2F%3Fauthuser%3Dteam%2540studio.example",
            "https://accounts.google.com/o/oauth2/auth?authuser=team@studio.example&login_hint=TEAM@studio.example"
        ] {
            XCTAssertEqual(URLAccountExtractor.extractAccount(from: URL(string: raw)!), "team@studio.example", raw)
        }

        // Literal + and %2B in email local part must remain + (never space).
        XCTAssertEqual(
            URLAccountExtractor.extractAccount(from: URL(string: "https://docs.google.com/d/1?authuser=name+tag@studio.example")!),
            "name+tag@studio.example"
        )
        XCTAssertEqual(
            URLAccountExtractor.extractAccount(from: URL(string: "https://docs.google.com/d/1?authuser=name%2Btag%40studio.example")!),
            "name+tag@studio.example"
        )

        // Conflicts, mixed numeric+email selectors, hostless continue, non-allowlisted params, nested-nested, non-HTTPS, fragments/paths must return nil.
        for raw in [
            "https://accounts.google.com/o/oauth2/auth?authuser=a@studio.example&login_hint=b@studio.example",
            "https://accounts.google.com/o/oauth2/auth?authuser=0&login_hint=team@studio.example",
            "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2F%2F%3Fauthuser%3Dteam%40studio.example",
            "https://accounts.google.com/ServiceLogin?login_hint=a@studio.example&continue=https%3A%2F%2Fmail.google.com%2F%3Fauthuser%3Db%40studio.example",
            "https://docs.google.com/d/1?authuser=0",
            "https://example.org/?other=team@studio.example",
            "https://example.org/?user=team@studio.example",
            "https://example.org/?account=team@studio.example",
            "https://example.org/?q=team@studio.example",
            "https://example.org/users/team@studio.example",
            "https://example.org/#email=team@studio.example",
            "http://docs.google.com/d/1?authuser=team@studio.example",
            "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Faccounts.google.com%2Fnext%3Fcontinue%3Dhttps%253A%252F%252Fmail.google.com%252F%253Fauthuser%253Dteam%2540studio.example",
            "mailto:team@studio.example",
            "file:///tmp/team@studio.example.html"
        ] {
            XCTAssertNil(URLAccountExtractor.extractAccount(from: URL(string: raw)!), "Expected nil for \(raw)")
        }
    }

    func testURLAccountRulePrecedenceValidationStoreLossyDecodeAndCLI() throws {
        let accountRule = RoutingRule(host: "team@studio.example", profileID: "chrome:Profile 3", matchKind: .urlAccount)
        let hostRule = RoutingRule(host: "mail.google.com", profileID: "edge:Default")
        let domainRule = RoutingRule(host: "studio.example", profileID: "safari:safari", matchKind: .urlDomain)
        let textRule = RoutingRule(host: "studio", profileID: "chrome:Default", matchKind: .urlText)
        let rules = [textRule, domainRule, hostRule, accountRule]

        // .urlAccount beats .host, .urlDomain, .urlText on HTTPS.
        let matching = URL(string: "https://mail.google.com/mail/u/0/?authuser=team@studio.example#inbox")!
        XCTAssertEqual(RuleRouting.matchingRule(for: matching, in: rules), accountRule)

        // Plain HTTP must NOT match .urlAccount (falls back to host rule).
        let insecure = URL(string: "http://mail.google.com/mail/u/0/?authuser=team@studio.example")!
        XCTAssertEqual(RuleRouting.matchingRule(for: insecure, in: rules), hostRule)

        // Conflicting account hints must NOT match .urlAccount.
        let conflict = URL(string: "https://mail.google.com/?authuser=team@studio.example&login_hint=other@studio.example")!
        XCTAssertEqual(RuleRouting.matchingRule(for: conflict, in: rules), hostRule)

        // CLI argument parsing: both flag orders work; --path-prefix is rejected.
        let parsed1 = AddRuleArguments.parse(["TEAM@Studio.Example", "--url-account", "--profile", "chrome:Profile 3"])
        XCTAssertEqual(parsed1?.host, "team@studio.example")
        XCTAssertEqual(parsed1?.matchKind, .urlAccount)
        XCTAssertEqual(parsed1?.profileID, "chrome:Profile 3")

        let parsed2 = AddRuleArguments.parse(["TEAM@Studio.Example", "--profile", "chrome:Profile 3", "--url-account"])
        XCTAssertEqual(parsed2, parsed1)

        XCTAssertNil(AddRuleArguments.parse(["team@studio.example", "--url-account", "--path-prefix", "/a", "--profile", "chrome:Profile 3"]))
        XCTAssertNil(AddRuleArguments.parse(["not-an-email", "--url-account", "--profile", "chrome:Profile 3"]))

        // Store validation and per-element lossy decode.
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)

        XCTAssertThrowsError(try store.save([RoutingRule(host: "bad-account", profileID: "chrome:Profile 3", matchKind: .urlAccount)])) { error in
            XCTAssertEqual(error as? RuleError, .invalidAccount)
        }

        let mixedJSON = """
        [
          {"host":"work.example.com","profileID":"edge:Default","enabled":true},
          {"host":"future-value","profileID":"edge:Default","enabled":true,"matchKind":"futureUnknownKind"},
          {"host":"team@studio.example","profileID":"chrome:Profile 3","enabled":true,"matchKind":"urlAccount"}
        ]
        """
        defaults.set(Data(mixedJSON.utf8), forKey: "routingRules.v1")
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded.map(\.host), ["work.example.com", "team@studio.example"])
        XCTAssertEqual(loaded[1].kind, .urlAccount)
    }

    @MainActor
    func testSettingsWindowAccountRuleEditSaveAndIndex3() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoutingRuleStore(defaults: defaults)
        let profile = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        let settings = SettingsWindowController(store: store, profiles: [profile], closed: {})

        let views = allSubviews(of: try XCTUnwrap(settings.window?.contentView))
        let popup = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first { $0.numberOfItems == 4 })
        popup.selectItem(at: 3)
        popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(settings.selectedMatchKind, .urlAccount)

        let textFields = views.compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertGreaterThanOrEqual(textFields.count, 2)
        let hostField = textFields[0]
        let pathField = textFields[1]
        XCTAssertFalse(pathField.isEnabled)
        hostField.stringValue = " TEAM@Studio.Example "

        let saveButton = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Save rule" })
        saveButton.performClick(nil)

        let saved = store.load()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].kind, .urlAccount)
        XCTAssertEqual(saved[0].host, "team@studio.example")

        settings.beginEditingRule(at: 0)
        XCTAssertEqual(settings.selectedMatchKind, .urlAccount)
        XCTAssertEqual(settings.selectedProfileID, "chrome:Profile 3")
    }

    @MainActor
    func testAccountRuleGuardPauseAndRouteEvaluator() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (seenDir, seenStore) = try makeIsolatedSeenStore(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: seenDir) }

        let ruleStore = RoutingRuleStore(defaults: defaults)
        try ruleStore.save([
            RoutingRule(host: "team@studio.example", profileID: "safari:safari", matchKind: .urlAccount)
        ])

        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        var opened: [(URL, String)] = []
        var fallbacks: [(URL, [String])] = []

        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: PhishingGuardSettings(defaults: defaults),
            seenDomainStore: seenStore,
            profileProvider: { ([personal, safari], []) },
            browserOpener: { url, profile, completion in
                opened.append((url, profile.id))
                completion(.success(()))
            },
            fallbackObserver: { url, issues in
                fallbacks.append((url, issues))
            }
        )

        let oauthURL = URL(string: "https://accounts.google.com/o/oauth2/auth?client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A8085%2F&authuser=team%40studio.example")!
        let docsURL = URL(string: "https://docs.google.com/spreadsheets/d/abc/edit?authuser=team@studio.example")!
        let evilFirstVisit = URL(string: "https://evil-unseen.example/login?email=team@studio.example")!
        let publicHosting = URL(string: "https://sites.google.com/view/demo?email=team@studio.example")!
        let unhintedOAuth = URL(string: "https://accounts.google.com/o/oauth2/auth?client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A8085%2F")!
        let plainHTTP = URL(string: "http://mail.google.com/?authuser=team@studio.example")!

        app.application(NSApplication.shared, open: [oauthURL, docsURL, evilFirstVisit, publicHosting, unhintedOAuth, plainHTTP])

        XCTAssertEqual(opened.map(\.0), [oauthURL, docsURL])
        XCTAssertEqual(opened.map(\.1), ["safari:safari", "safari:safari"])
        XCTAssertEqual(fallbacks.map(\.0), [evilFirstVisit, publicHosting, unhintedOAuth, plainHTTP])

        // Unavailable account profile error must NOT leak the email address.
        let decision = RouteEvaluator.decide(
            for: docsURL,
            destination: SafeLinkRouting.destination(for: docsURL),
            profiles: [personal],
            rules: ruleStore.load()
        )
        XCTAssertTrue(decision.matchedRule)
        XCTAssertNil(decision.profile)
        XCTAssertNotNil(decision.issue)
        XCTAssertFalse(decision.issue?.contains("team@studio.example") == true)
    }

    // MARK: - Slice 2: Hashed Smart List, Unified RoutePlanner, Chooser Badges & Ordering

    func testLinkKeyExtractorAndSmartPicksPrivacyAndDecay() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)

        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = SmartPicksStore(
            defaults: defaults,
            guardSettings: guardSettings,
            historySettings: historySettings,
            now: { clock.now }
        )

        let studio = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let profiles = [personal, joe, studio, safari]

        // Account-hinted HTTPS URL uses account key without polluting bare host key.
        let docsWithAccount = URL(string: "https://docs.google.com/d/1?authuser=team@studio.example")!
        let bareDocs = URL(string: "https://docs.google.com/d/2")!
        XCTAssertEqual(LinkKeyExtractor.primaryKey(for: docsWithAccount), LinkKey(kind: .account, rawValue: "team@studio.example"))
        XCTAssertEqual(LinkKeyExtractor.lookupKeys(for: docsWithAccount).map(\.canonical), ["account:team@studio.example", "host:docs.google.com"])
        XCTAssertEqual(LinkKeyExtractor.primaryKey(for: bareDocs), LinkKey(kind: .host, rawValue: "docs.google.com"))

        store.recordPick(for: docsWithAccount, profileID: studio.id)
        XCTAssertEqual(store.promotedProfiles(for: docsWithAccount, profiles: profiles), [
            PromotedProfile(profileID: studio.id, badge: .usual)
        ])
        XCTAssertTrue(store.promotedProfiles(for: bareDocs, profiles: profiles).isEmpty, "Account pick must not pollute bare host")

        // Verify persisted smartPicks.v1 has ZERO plaintext hosts or emails.
        let storedData = try XCTUnwrap(defaults.data(forKey: SmartPicksStore.storageKey))
        let storedText = String(decoding: storedData, as: UTF8.self).lowercased()
        XCTAssertFalse(storedText.contains("team@studio.example"))
        XCTAssertFalse(storedText.contains("docs.google.com"))

        // Split domain: Studio clicked twice, Personal clicked once -> Studio (#1 usual), Personal (#2 used).
        let splitSite = URL(string: "https://studio-portal.example/booking")!
        store.recordPick(for: splitSite, profileID: personal.id)
        clock.advance(by: 60)
        store.recordPick(for: splitSite, profileID: studio.id)
        clock.advance(by: 60)
        store.recordPick(for: splitSite, profileID: studio.id)

        XCTAssertEqual(store.promotedProfiles(for: splitSite, profiles: profiles), [
            PromotedProfile(profileID: studio.id, badge: .usual),
            PromotedProfile(profileID: personal.id, badge: .used)
        ])

        // 30-day decay allows a fresh recent pick to overtake an old 2-click entry.
        clock.advance(by: 45 * 86_400)
        store.recordPick(for: splitSite, profileID: personal.id)
        XCTAssertEqual(store.promotedProfiles(for: splitSite, profiles: profiles).map(\.profileID), [personal.id, studio.id])

        // After 100 more days without clicks, decayed scores drop below 0.15 and expire.
        clock.advance(by: 120 * 86_400)
        XCTAssertTrue(store.promotedProfiles(for: splitSite, profiles: profiles).isEmpty)

        // Cross-process cache invalidation + disabled toggle + clear.
        store.recordPick(for: splitSite, profileID: studio.id)
        XCTAssertEqual(store.promotedProfiles(for: splitSite, profiles: profiles).map(\.profileID), [studio.id])

        let secondStore = SmartPicksStore(defaults: defaults, guardSettings: guardSettings, historySettings: historySettings, now: { clock.now })
        secondStore.clear()
        XCTAssertTrue(store.promotedProfiles(for: splitSite, profiles: profiles).isEmpty)

        store.recordPick(for: splitSite, profileID: studio.id)
        historySettings.smartListEnabled = false
        XCTAssertTrue(store.promotedProfiles(for: splitSite, profiles: profiles).isEmpty)
    }

    func testSmartPicksEvictsLowestDecayedKeysAtCap() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = SmartPicksStore(
            defaults: defaults,
            guardSettings: guardSettings,
            historySettings: historySettings,
            maxKeys: 3,
            now: { clock.now }
        )
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let profiles = [safari]

        for i in 1...4 {
            clock.advance(by: 60)
            store.recordPick(for: URL(string: "https://site\(i).example/")!, profileID: safari.id)
        }
        // site1 (oldest / lowest decayed) should be evicted; site2, site3, site4 remain.
        XCTAssertTrue(store.promotedProfiles(for: URL(string: "https://site1.example/")!, profiles: profiles).isEmpty)
        XCTAssertEqual(store.promotedProfiles(for: URL(string: "https://site4.example/")!, profiles: profiles).map(\.profileID), [safari.id])
    }

    @MainActor
    func testSmartPicksTrainingEligibilityAndAppDelegateIntegration() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let ruleStore = RoutingRuleStore(defaults: defaults)
        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)
        let smartPicks = SmartPicksStore(defaults: defaults, guardSettings: guardSettings, historySettings: historySettings)
        let seenStore = SeenDomainStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("seen-\(UUID().uuidString).json"),
            settings: guardSettings
        )

        let studio = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let profiles = [personal, joe, studio, safari]

        var shouldFailLaunch = false
        var opened: [(URL, String)] = []

        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenStore,
            historySettings: historySettings,
            smartPicksStore: smartPicks,
            profileProvider: { (profiles, []) },
            browserOpener: { url, profile, completion in
                if shouldFailLaunch {
                    completion(.failure(BrowserLaunchError.couldNotStart("simulated failure")))
                } else {
                    opened.append((url, profile.id))
                    completion(.success(()))
                }
            },
            notionAvailable: { true }
        )

        // 1. Clean manual click trains smart picks.
        let cleanURL = URL(string: "https://example.org/pricing")!
        app.application(NSApplication.shared, open: [cleanURL])
        let chooser1 = try XCTUnwrap(app.chooserController)
        let view1 = try XCTUnwrap(chooser1.window?.contentViewController as? ChooserView)
        // Pick Studio (index 2 in static order [personal, joe, studio, safari]).
        view1.activateRow(at: 2)
        XCTAssertEqual(opened.last?.1, studio.id)
        XCTAssertEqual(smartPicks.promotedProfiles(for: cleanURL, profiles: profiles), [
            PromotedProfile(profileID: studio.id, badge: .usual)
        ])

        // 2. Failed browser launch must NOT train smart picks.
        shouldFailLaunch = true
        let otherClean = URL(string: "https://iana.org/domains")!
        app.application(NSApplication.shared, open: [otherClean])
        let chooser2 = try XCTUnwrap(app.chooserController)
        let view2 = try XCTUnwrap(chooser2.window?.contentViewController as? ChooserView)
        view2.activateRow(at: 2)
        XCTAssertTrue(smartPicks.promotedProfiles(for: otherClean, profiles: profiles).isEmpty)
        chooser2.dismiss()
        shouldFailLaunch = false

        // 3. Warn URL (plain HTTP / shortener) must NOT train smart picks.
        let shortenerURL = URL(string: "https://bit.ly/demo-link")!
        app.application(NSApplication.shared, open: [shortenerURL])
        let chooser3 = try XCTUnwrap(app.chooserController)
        let view3 = try XCTUnwrap(chooser3.window?.contentViewController as? ChooserView)
        view3.activateRow(at: 2)
        XCTAssertTrue(smartPicks.promotedProfiles(for: shortenerURL, profiles: profiles).isEmpty)

        // 4. Danger URL must NOT train smart picks.
        let dangerURL = URL(string: "https://micros0ft.com/login")!
        app.application(NSApplication.shared, open: [dangerURL])
        let chooser4 = try XCTUnwrap(app.chooserController)
        let view4 = try XCTUnwrap(chooser4.window?.contentViewController as? ChooserView)
        view4.handleRowClick(at: 2)
        view4.handleRowClick(at: 2)
        XCTAssertTrue(smartPicks.promotedProfiles(for: dangerURL, profiles: profiles).isEmpty)

        // 5. Notion page must NOT train smart picks.
        let notionURL = URL(string: "https://app.notion.com/p/0123456789abcdef0123456789abcdef")!
        app.application(NSApplication.shared, open: [notionURL])
        let chooser5 = try XCTUnwrap(app.chooserController)
        let view5 = try XCTUnwrap(chooser5.window?.contentViewController as? ChooserView)
        // Row 0 is Notion App, row 1 is JOE Chrome, row 2 is Edge Personal, row 3 is Studio Chrome
        view5.activateRow(at: 3)
        XCTAssertTrue(smartPicks.promotedProfiles(for: notionURL, profiles: profiles).isEmpty)

        // 6. Malformed Safe Link must NOT train wrapper host.
        let badWrapper = URL(string: "https://eur01.safelinks.protection.outlook.com/?bg=abc")!
        app.application(NSApplication.shared, open: [badWrapper])
        let chooser6 = try XCTUnwrap(app.chooserController)
        let view6 = try XCTUnwrap(chooser6.window?.contentViewController as? ChooserView)
        view6.activateRow(at: 2)
        XCTAssertTrue(smartPicks.promotedProfiles(for: badWrapper, profiles: profiles).isEmpty)
    }

    @MainActor
    func testChooserBubblesUsualAndUsedBadgesRespectsDangerAndPanelReuse() throws {
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let joe = BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")
        let studio = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let url = URL(string: "https://example.org/")!

        let promoted = [
            PromotedProfile(profileID: studio.id, badge: .usual),
            PromotedProfile(profileID: personal.id, badge: .used)
        ]
        let destinations = DestinationPresentation.destinations(
            for: url,
            profiles: [personal, joe, studio, safari],
            notionInstalled: false,
            promotedProfiles: promoted
        )
        XCTAssertEqual(destinations, [.browser(studio), .browser(personal), .browser(joe), .browser(safari)])

        let controller = ChooserWindowController(
            url: url,
            destinations: destinations,
            issues: [],
            promotedProfiles: promoted,
            choose: { _, _ in },
            closed: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSScrollView }.first)
        let rows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(rows.count, 4)

        let badge0 = allSubviews(of: rows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }
        let badge1 = allSubviews(of: rows[1]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }
        let badge2 = allSubviews(of: rows[2]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }
        XCTAssertEqual(badge0?.stringValue, "usual")
        XCTAssertEqual(badge1?.stringValue, "used")
        XCTAssertNil(badge2)

        // Reconfigure the same panel with .suggested badge (panel reuse fast-path must update badge!).
        controller.configure(
            url: URL(string: "https://www.klaviyo.com/")!,
            destinations: [.browser(studio), .browser(personal), .browser(joe), .browser(safari)],
            issues: [],
            promotedProfiles: [PromotedProfile(profileID: studio.id, badge: .suggested)],
            choose: { _, _ in },
            closed: { _ in }
        )
        window.contentView?.layoutSubtreeIfNeeded()
        let reusedRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(allSubviews(of: reusedRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" }?.stringValue, "suggested")
        XCTAssertNil(allSubviews(of: reusedRows[1]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" })

        // Reconfigure in danger mode -> hides all badges and keeps static order if passed unpromoted.
        controller.configure(
            url: URL(string: "https://micros0ft.com/")!,
            destinations: [.browser(studio), .browser(personal)],
            issues: [],
            promotedProfiles: promoted,
            guardAssessment: PhishingAssessment(signals: [PhishingSignal(kind: .lookalikeDomain, severity: .danger, reason: "Lookalike")]),
            choose: { _, _ in },
            closed: { _ in }
        )
        window.contentView?.layoutSubtreeIfNeeded()
        let dangerRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertNil(allSubviews(of: dangerRows[0]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" })
        XCTAssertNil(allSubviews(of: dangerRows[1]).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "suggested" })
    }

    @MainActor
    func testRoutePlannerExplainRouteParityAndSettingsLaunchGuard() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (seenDir, seenStore) = try makeIsolatedSeenStore(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: seenDir) }
        let ruleStore = RoutingRuleStore(defaults: defaults)
        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)
        let smartPicks = SmartPicksStore(defaults: defaults, guardSettings: guardSettings, historySettings: historySettings)

        let studio = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let profiles = [personal, studio]

        let target = URL(string: "https://example.org/work")!
        smartPicks.recordPick(for: target, profileID: studio.id)

        let plan = RoutePlanner.evaluate(
            for: target,
            profiles: profiles,
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenStore,
            phishingGuard: .shared,
            smartPicksStore: smartPicks
        )
        XCTAssertNil(plan.autoRouteProfile)
        XCTAssertEqual(plan.promotionSource, .smart)
        XCTAssertEqual(plan.promotedProfiles, [PromotedProfile(profileID: studio.id, badge: .usual)])
        XCTAssertEqual(CLIHandler.explainRouteSummary(for: plan), "example.org → chooser (smart: chrome:Profile 3 [usual])")

        // Verify isLaunching prevents requestID reset during reevaluateActiveChooserAfterSettings.
        var asyncCompletion: (@MainActor (Result<Void, Error>) -> Void)?
        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenStore,
            historySettings: historySettings,
            smartPicksStore: smartPicks,
            profileProvider: { (profiles, []) },
            browserOpener: { _, _, completion in
                asyncCompletion = completion
            }
        )
        app.application(NSApplication.shared, open: [target])
        let chooser = try XCTUnwrap(app.chooserController)
        let originalRequestID = chooser.requestID
        let view = try XCTUnwrap(chooser.window?.contentViewController as? ChooserView)
        view.activateRow(at: 0)
        XCTAssertTrue(chooser.isLaunching)

        app.reevaluateActiveChooserAfterSettings()
        XCTAssertEqual(chooser.requestID, originalRequestID, "Reevaluating while launching must not invalidate in-flight requestID")
        asyncCompletion?(.success(()))
        XCTAssertNil(app.chooserController)
    }

    // MARK: - Slice 3: Sanitized 7-Day Link Log, Read-Only Report & Settings UI

    func testLinkHistorySanitizesEnforcesPermissionsPrunesAndDeletesOnDisable() throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("history-test-\(UUID().uuidString)", isDirectory: true)
        let storageDir = rootDir.appendingPathComponent("BrowserChooser", isDirectory: true)
        let historyFile = storageDir.appendingPathComponent("open-history.jsonl")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let historySettings = HistorySettings(defaults: defaults)
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = LinkHistoryStore(fileURL: historyFile, settings: historySettings, now: { clock.now })

        // Disabled by default -> records nothing.
        let secretURL = URL(string: "https://docs.google.com/document/d/secret-doc-id/edit?authuser=team@studio.example&token=supersecret123#frag")!
        store.recordOpen(
            url: secretURL,
            mode: "chooser",
            sourceApp: "Slack\nExtra",
            chosenProfileID: "chrome:Profile 3",
            promotedProfileIDs: ["edge:Default"],
            promotionSource: .smart,
            matchedRuleKind: nil,
            guardPaused: false
        )
        store.flushPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path))

        // Enable logging, write an old entry (>7 days ago) and a current entry.
        historySettings.historyLogEnabled = true
        store.recordOpen(
            url: URL(string: "https://old.example/reset/9988")!,
            mode: "chooser",
            sourceApp: nil,
            chosenProfileID: "safari:safari",
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: nil,
            guardPaused: false
        )
        store.flushPendingWrites()

        clock.advance(by: 8 * 86_400)
        store.recordOpen(
            url: secretURL,
            mode: "chooser",
            sourceApp: "Slack\nExtra",
            chosenProfileID: "chrome:Profile 3",
            promotedProfileIDs: ["edge:Default", "chrome:Profile 3"],
            promotionSource: .smart,
            matchedRuleKind: nil,
            guardPaused: false
        )
        store.flushPendingWrites()

        let entries = store.loadEntries()
        XCTAssertEqual(entries.count, 1, "Entry older than 7 days must be pruned on append")
        XCTAssertEqual(entries[0].host, "docs.google.com")
        XCTAssertEqual(entries[0].accountHint, "team@studio.example")
        XCTAssertEqual(entries[0].sourceApp, "Slack Extra")
        XCTAssertEqual(entries[0].promotedProfileIDs, ["edge:Default", "chrome:Profile 3"])

        // Raw file must not leak path, query tokens, or fragments, and must use 0700 dir / 0600 file / backup exclusion.
        let rawContent = try String(contentsOf: historyFile, encoding: .utf8)
        XCTAssertFalse(rawContent.contains("secret-doc-id"))
        XCTAssertFalse(rawContent.contains("supersecret123"))
        XCTAssertFalse(rawContent.contains("frag"))

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: storageDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: historyFile.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let resourceValues = try historyFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        // Startup pruning runs even when logging is later disabled.
        historySettings.historyLogEnabled = false
        clock.advance(by: 8 * 86_400)
        store.pruneExpired()
        store.flushPendingWrites()
        XCTAssertTrue(store.loadEntries().isEmpty)

        // Clear deletes file immediately.
        historySettings.historyLogEnabled = true
        store.recordOpen(
            url: URL(string: "https://example.org/")!,
            mode: "auto",
            sourceApp: nil,
            chosenProfileID: "edge:Default",
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: .host,
            guardPaused: false
        )
        store.flushPendingWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyFile.path))
        store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path))
    }

    func testLinkHistoryReportMutuallyExclusiveBucketsAndTop2Accuracy() {
        let studio = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        let profiles = [personal, studio]
        let nowTs: TimeInterval = 1_800_000_000

        var entries: [LinkHistoryEntry] = []
        // 9/10 manual picks for studio -> candidate only (NOT splitSites).
        for i in 0..<9 {
            entries.append(LinkHistoryEntry(
                timestamp: nowTs - Double(i * 60),
                mode: "chooser",
                host: "candidate.example",
                accountHint: nil,
                sourceApp: nil,
                chosenProfileID: studio.id,
                promotedProfileIDs: [studio.id],
                promotionSource: "smart",
                matchedRuleKind: nil,
                guardPaused: false
            ))
        }
        entries.append(LinkHistoryEntry(
            timestamp: nowTs - 600,
            mode: "chooser",
            host: "candidate.example",
            accountHint: nil,
            sourceApp: nil,
            chosenProfileID: personal.id,
            promotedProfileIDs: [studio.id, personal.id],
            promotionSource: "smart",
            matchedRuleKind: nil,
            guardPaused: false
        ))

        // 7/10 manual picks for split.example (7 Studio, 3 Personal) -> splitSites only (NOT candidate).
        for i in 0..<7 {
            entries.append(LinkHistoryEntry(
                timestamp: nowTs - Double(1000 + i),
                mode: "chooser",
                host: "split.example",
                accountHint: nil,
                sourceApp: nil,
                chosenProfileID: studio.id,
                promotedProfileIDs: [studio.id, personal.id],
                promotionSource: "smart",
                matchedRuleKind: nil,
                guardPaused: false
            ))
        }
        for i in 0..<3 {
            entries.append(LinkHistoryEntry(
                timestamp: nowTs - Double(2000 + i),
                mode: "chooser",
                host: "split.example",
                accountHint: nil,
                sourceApp: nil,
                chosenProfileID: personal.id,
                promotedProfileIDs: [studio.id, personal.id],
                promotionSource: "smart",
                matchedRuleKind: nil,
                guardPaused: false
            ))
        }

        // 3 account-hinted opens -> candidate with --url-account (never bare host).
        for i in 0..<3 {
            entries.append(LinkHistoryEntry(
                timestamp: nowTs - Double(3000 + i),
                mode: "chooser",
                host: "docs.google.com",
                accountHint: "team@studio.example",
                sourceApp: nil,
                chosenProfileID: studio.id,
                promotedProfileIDs: [],
                promotionSource: nil,
                matchedRuleKind: nil,
                guardPaused: false
            ))
        }

        // Guard-paused open + Notion open + auto-routed open must NOT pollute manual buckets.
        entries.append(LinkHistoryEntry(
            timestamp: nowTs - 10,
            mode: "chooser",
            host: "paused.example",
            accountHint: nil,
            sourceApp: nil,
            chosenProfileID: studio.id,
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: "urlText",
            guardPaused: true
        ))
        entries.append(LinkHistoryEntry(
            timestamp: nowTs - 20,
            mode: "auto",
            host: "auto.example",
            accountHint: nil,
            sourceApp: nil,
            chosenProfileID: personal.id,
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: "host",
            guardPaused: false
        ))

        let report = LinkHistoryReport.generate(
            entries: entries,
            rules: [],
            profiles: profiles,
            days: 7,
            now: Date(timeIntervalSince1970: nowTs)
        )

        XCTAssertEqual(report.summary.totalOpens, 25)
        XCTAssertEqual(report.summary.autoOpens, 1)
        XCTAssertEqual(report.summary.manualOpens, 24)
        XCTAssertEqual(report.summary.smartEligibleManualOpens, 20)
        XCTAssertEqual(report.summary.smartTop1Hits, 16)
        XCTAssertEqual(report.summary.smartTop2Hits, 20)

        XCTAssertEqual(Set(report.autoRouteCandidates.map(\.pattern)), ["candidate.example", "team@studio.example"])
        XCTAssertEqual(report.splitSites.map(\.pattern), ["split.example"])
        let accountCandidate = report.autoRouteCandidates.first { $0.pattern == "team@studio.example" }
        XCTAssertEqual(accountCandidate?.matchKind, "urlAccount")
        XCTAssertTrue(accountCandidate?.suggestedCommand.contains("--url-account") == true)
    }

    @MainActor
    func testSettingsWindowSmartListAndHistoryControls() throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("settings-hist-\(UUID().uuidString)", isDirectory: true)
        let historyFile = rootDir.appendingPathComponent("open-history.jsonl")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let ruleStore = RoutingRuleStore(defaults: defaults)
        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)
        let smartPicks = SmartPicksStore(defaults: defaults, guardSettings: guardSettings, historySettings: historySettings)
        let linkHistory = LinkHistoryStore(fileURL: historyFile, settings: historySettings)

        let studio = BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Studio")
        smartPicks.recordPick(for: URL(string: "https://example.org/")!, profileID: studio.id)
        historySettings.historyLogEnabled = true
        linkHistory.recordOpen(
            url: URL(string: "https://example.org/")!,
            mode: "chooser",
            sourceApp: nil,
            chosenProfileID: studio.id,
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: nil,
            guardPaused: false
        )
        linkHistory.flushPendingWrites()

        let settings = SettingsWindowController(
            store: ruleStore,
            profiles: [studio],
            guardSettings: guardSettings,
            historySettings: historySettings,
            smartPicksStore: smartPicks,
            linkHistoryStore: linkHistory,
            closed: {}
        )
        let views = allSubviews(of: try XCTUnwrap(settings.window?.contentView))
        let smartCheckbox = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings-smart-list-enabled" })
        let historyCheckbox = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings-history-log-enabled" })
        let clearSmartButton = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings-clear-smart-picks" })
        let clearHistoryButton = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings-clear-history-log" })

        XCTAssertEqual(smartCheckbox.state, .on)
        XCTAssertEqual(historyCheckbox.state, .on)

        clearSmartButton.performClick(nil)
        XCTAssertTrue(smartPicks.promotedProfiles(for: URL(string: "https://example.org/")!, profiles: [studio]).isEmpty)

        // Disabling history log must also delete the 7-day log file immediately.
        historyCheckbox.performClick(nil)
        XCTAssertFalse(historySettings.historyLogEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path))

        // Re-enable, write, and clear via explicit clear button.
        historyCheckbox.performClick(nil)
        linkHistory.recordOpen(
            url: URL(string: "https://example.org/")!,
            mode: "chooser",
            sourceApp: nil,
            chosenProfileID: studio.id,
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: nil,
            guardPaused: false
        )
        linkHistory.flushPendingWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyFile.path))
        clearHistoryButton.performClick(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path))
    }

    // MARK: - Hardening Regressions (Cross-Family Review)

    func testPhishingGuardDetectsEncodedRedirectQueryKey() {
        let encodedRedirect = URL(string: "https://example.com/?%63ontinue=https%3A%2F%2Fmicros0ft.com%2Flogin")!
        let assessment = PhishingGuard.shared.evaluate(url: encodedRedirect)
        XCTAssertEqual(assessment.level, .danger)
        XCTAssertTrue(assessment.signals.contains { $0.kind == .lookalikeDomain })
    }

    @MainActor
    func testAccountAutoRouteRequiresTrustedHostIndependentOfGuardToggleAndPublicHosting() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (seenDir, seenStore) = try makeIsolatedSeenStore(defaults: defaults, knownDomains: ["google.com", "github.io"])
        defer { try? FileManager.default.removeItem(at: seenDir) }

        let ruleStore = RoutingRuleStore(defaults: defaults)
        try ruleStore.save([
            RoutingRule(host: "team@studio.example", profileID: "safari:safari", matchKind: .urlAccount),
            RoutingRule(host: "docs.google.com", profileID: "edge:Default", matchKind: .host)
        ])

        let guardSettings = PhishingGuardSettings(defaults: defaults)
        guardSettings.isEnabled = false

        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let personal = BrowserProfile(browser: .edge, directory: "Default", name: "Personal")
        var opened: [(URL, String)] = []
        var fallbacks: [URL] = []

        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenStore,
            profileProvider: { ([personal, safari], []) },
            browserOpener: { url, profile, completion in
                opened.append((url, profile.id))
                completion(.success(()))
            },
            fallbackObserver: { url, _ in
                fallbacks.append(url)
            }
        )

        let trustedOAuth = URL(string: "https://accounts.google.com/o/oauth2/auth?login_hint=team@studio.example")!
        let trustedDocs = URL(string: "https://docs.google.com/document/d/1?authuser=team@studio.example")!
        let evilHost = URL(string: "https://evil-unseen.example/?email=team@studio.example")!
        let googleSites = URL(string: "https://sites.google.com/view/demo?email=team@studio.example")!
        let githubPages = URL(string: "https://attacker.github.io/?email=team@studio.example")!

        app.application(NSApplication.shared, open: [trustedOAuth, trustedDocs, evilHost, googleSites, githubPages])

        XCTAssertEqual(opened.map(\.0), [trustedOAuth, trustedDocs])
        XCTAssertEqual(opened.map(\.1), ["safari:safari", "safari:safari"])
        XCTAssertEqual(fallbacks, [evilHost, googleSites, githubPages])
    }

    func testSmartPicksSkipsAccountKeyOnFirstVisitProtectsNewKeyOnEvictionAndDoesNotCreateSaltOnEmptyRead() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (seenDir, seenStore) = try makeIsolatedSeenStore(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: seenDir) }

        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = SmartPicksStore(
            defaults: defaults,
            guardSettings: guardSettings,
            historySettings: historySettings,
            maxKeys: 3,
            now: { clock.now }
        )

        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")

        // Empty store read must NOT create domainHashSalt in defaults.
        _ = store.promotedProfiles(for: URL(string: "https://example.org/")!, profiles: [safari])
        XCTAssertNil(defaults.data(forKey: PhishingGuardSettings.domainHashSaltKey))

        // Record 3 high-score keys (5 clicks each -> score ~5.0).
        for i in 1...3 {
            let u = URL(string: "https://heavy\(i).example/")!
            for _ in 0..<5 {
                clock.advance(by: 1)
                store.recordPick(for: u, profileID: safari.id)
            }
        }
        // Recording a 4th brand-new key (score 1.0) MUST NOT be immediately evicted!
        let newKeyURL = URL(string: "https://brandnew.example/")!
        clock.advance(by: 1)
        store.recordPick(for: newKeyURL, profileID: safari.id)
        XCTAssertEqual(store.promotedProfiles(for: newKeyURL, profiles: [safari]).map(\.profileID), [safari.id])

        // Account pick on trusted Google Docs must NOT promote on an unseen untrusted host with ?email=.
        let docsAccount = URL(string: "https://docs.google.com/d/1?authuser=team@studio.example")!
        store.recordPick(for: docsAccount, profileID: safari.id)
        let evilAccount = URL(string: "https://evil-unseen.example/?email=team@studio.example")!
        let plan = RoutePlanner.evaluate(
            for: evilAccount,
            profiles: [safari],
            ruleStore: RoutingRuleStore(defaults: defaults),
            guardSettings: guardSettings,
            seenDomainStore: seenStore,
            phishingGuard: .shared,
            smartPicksStore: store
        )
        XCTAssertTrue(plan.promotedProfiles.isEmpty, "Unseen untrusted host must not promote account smart pick")
    }

    func testLinkHistoryEnforces7DayCapConsentRefusesSymlinksSweepsTempAndLabelsHostAutoRoute() throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("hardening-hist-\(UUID().uuidString)", isDirectory: true)
        let storageDir = rootDir.appendingPathComponent("BrowserChooser", isDirectory: true)
        let historyFile = storageDir.appendingPathComponent("open-history.jsonl")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let historySettings = HistorySettings(defaults: defaults)
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = LinkHistoryStore(fileURL: historyFile, settings: historySettings, now: { clock.now })

        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)

        // Manually write a 10-day-old entry and a 2-day-old entry directly while enabled.
        historySettings.historyLogEnabled = true
        let encoder = JSONEncoder()
        let oldEntry = LinkHistoryEntry(
            timestamp: clock.now.timeIntervalSince1970 - 10 * 86_400,
            mode: "chooser",
            host: "ten-days.example",
            accountHint: nil,
            sourceApp: nil,
            chosenProfileID: "safari:safari",
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: nil,
            guardPaused: false
        )
        let recentEntry = LinkHistoryEntry(
            timestamp: clock.now.timeIntervalSince1970 - 2 * 86_400,
            mode: "auto",
            host: "host-rule.example",
            accountHint: "team@studio.example",
            sourceApp: nil,
            chosenProfileID: "safari:safari",
            promotedProfileIDs: [],
            promotionSource: nil,
            matchedRuleKind: "host",
            guardPaused: false
        )
        let raw = try [oldEntry, recentEntry].map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
        try raw.write(to: historyFile, atomically: true, encoding: .utf8)

        // Even requesting 30 days must cap to 7 days on read.
        let loaded = store.loadEntries(withinDays: 30)
        XCTAssertEqual(loaded.map(\.host), ["host-rule.example"])

        // topAutoRouted must label host-rule opens by host, not accountHint.
        let report = LinkHistoryReport.generate(entries: loaded, rules: [], profiles: [BrowserProfile(browser: .safari, directory: nil, name: "Safari")], days: 30, now: clock.now)
        XCTAssertEqual(report.days, 7)
        XCTAssertEqual(report.topAutoRouted.first?.pattern, "host-rule.example")

        // When disabled, loadEntries returns [] and startup pruneExpired deletes both log and stale temp files.
        let staleTemp = storageDir.appendingPathComponent(".open-history.jsonl.tmp.stale")
        try "leaked".write(to: staleTemp, atomically: true, encoding: .utf8)
        historySettings.historyLogEnabled = false
        XCTAssertTrue(store.loadEntries().isEmpty)

        store.pruneExpired()
        store.flushPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTemp.path))

        // Symlinked history file must not be followed on read.
        historySettings.historyLogEnabled = true
        let outsideTarget = rootDir.appendingPathComponent("outside.jsonl")
        try raw.write(to: outsideTarget, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: historyFile, withDestinationURL: outsideTarget)
        XCTAssertTrue(store.loadEntries().isEmpty)
    }

    @MainActor
    func testLateGuardWarningPreventsSmartPicksTraining() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (seenDir, seenStore) = try makeIsolatedSeenStore(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: seenDir) }

        let ruleStore = RoutingRuleStore(defaults: defaults)
        let guardSettings = PhishingGuardSettings(defaults: defaults)
        let historySettings = HistorySettings(defaults: defaults)
        let smartPicks = SmartPicksStore(defaults: defaults, guardSettings: guardSettings, historySettings: historySettings)
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")

        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenStore,
            historySettings: historySettings,
            smartPicksStore: smartPicks,
            profileProvider: { ([safari], []) },
            browserOpener: { _, _, completion in completion(.success(())) }
        )

        let target = URL(string: "https://newsite.example/")!
        app.application(NSApplication.shared, open: [target])
        let chooser = try XCTUnwrap(app.chooserController)
        chooser.appendGuardSignals([
            PhishingSignal(kind: .newlyRegisteredDomain, severity: .warn, reason: "Domain registered 2 days ago")
        ])
        let view = try XCTUnwrap(chooser.window?.contentViewController as? ChooserView)
        view.activateRow(at: 0)

        XCTAssertTrue(smartPicks.promotedProfiles(for: target, profiles: [safari]).isEmpty, "Late RDAP warn must prevent training smart picks")
    }
}
