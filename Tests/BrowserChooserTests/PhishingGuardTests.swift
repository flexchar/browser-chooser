import AppKit
import Foundation
import XCTest
@testable import BrowserChooser

final class PhishingGuardTests: XCTestCase {
    private func makeIsolatedStore(knownDomains: [String] = []) throws -> (URL, UserDefaults, String, PhishingGuardSettings, SeenDomainStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("guard-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "test.browserchooser.guard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = PhishingGuardSettings(defaults: defaults)
        let store = SeenDomainStore(fileURL: dir.appendingPathComponent("seen-domains.json"), settings: settings)
        for domain in knownDomains {
            store.record(registrableDomain: domain)
        }
        return (dir, defaults, suite, settings, store)
    }

    private func outlookSafeLink(_ target: String, host: String = "safelinks.protection.outlook.com") -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/"
        components.queryItems = [
            URLQueryItem(name: "url", value: target),
            URLQueryItem(name: "data", value: "fictional")
        ]
        return components.url!
    }

    private func teamsSafeLink(_ target: String, host: String = "teams.public.onecdn.static.microsoft") -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/evergreen-assets/safelinks/2/atp-safelinks.html"
        components.queryItems = [
            URLQueryItem(name: "url", value: target),
            URLQueryItem(name: "locale", value: "en-us")
        ]
        return components.url!
    }

    // MARK: - Signal 1: Lookalike of Protected Domain

    func testSignal1LookalikeTruePositives() {
        let guardEngine = PhishingGuard()
        let lookalikes = [
            // Punycode / IDN
            "https://xn--80ak6aa92e.com/",         // Cyrillic apple.com
            "https://xn--pple-43d.com/login",      // Mixed Cyrillic а + Latin pple
            // Homoglyphs: 0/o, 1/l/i, rn/m, vv/w
            "https://micros0ft.com/",
            "https://m1crosoft.com/",
            "https://rnicrosoft.com/",
            "https://paypa1.com/",
            "https://1passvvord.com/",
            "https://j0ejuice.com/",
            "https://1vc.dk/",
            "https://g00gle.com/",
            "https://micros0ft-security.com/account/verify?id=abc",
            // Edit distance <= 2 against personal/client and common targets
            "https://joejucie.com/",
            "https://heatharmoni.dk/",
            "https://padelyaard.dk/",
            "https://lumifonne.com/",
            "https://danskebnk.dk/",
            "https://microsft.com/",
            "https://mircosoft.com/",
            "https://mitiid.dk/",
            "https://eb0ks.dk/",
            // Mixed scripts / Unicode confusables directly in host
            "https://micr\u{043E}soft.com/",       // Cyrillic о
            "https://\u{0430}pple.com/"            // Cyrillic а
        ]

        for raw in lookalikes {
            let url = URL(string: raw)!
            let result = guardEngine.evaluate(url: url)
            XCTAssertEqual(result.level, .danger, "Expected danger for \(raw), got \(result.signals)")
            XCTAssertTrue(
                result.signals.contains { $0.kind == .lookalikeDomain },
                "Expected lookalikeDomain for \(raw), got \(result.signals)"
            )
        }
    }

    func testCommonFalsePositivesStayBelowDanger() {
        let guardEngine = PhishingGuard()
        let cases: [(String, PhishingSeverity)] = [
            ("https://xn--kbenhavn-54a.dk/", .info),          // Danish IDN, no brand match
            ("https://noodle.com/", .info),                    // two edits from google
            ("https://news.example.com/paypal", .warn),        // brand in path only
            ("http://localhost:3000/login", .none),
            ("http://127.0.0.1:8080/", .none),
            ("http://app.test/verify", .none)
        ]
        for (raw, expected) in cases {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, expected, "\(raw): \(result.signals)")
        }
    }

    func testPersonalServiceDomainsAreProtected() {
        let guardEngine = PhishingGuard()
        for raw in ["https://b0rger.dk/", "https://flysas-login.xyz/", "https://sundhed.dk.secure-check.com/", "https://1passw0rd.com/"] {
            XCTAssertEqual(guardEngine.evaluate(url: URL(string: raw)!).level, .danger, raw)
        }
        for raw in ["https://borger.dk/", "https://www.flysas.com/", "https://www.sundhed.dk/", "https://my.1password.eu/", "https://account.proton.me/"] {
            XCTAssertLessThan(guardEngine.evaluate(url: URL(string: raw)!).level, .warn, raw)
        }
    }

    func testPunycodeDecoderDecodesKnownVectors() {
        XCTAssertEqual(PunycodeDecoder.decodeLabel("xn--80ak6aa92e"), "аррӏе")
        XCTAssertEqual(PunycodeDecoder.decodeLabel("xn--pple-43d"), "аpple")
        XCTAssertEqual(PunycodeDecoder.decodeLabel("xn--kbenhavn-54a"), "københavn")
        XCTAssertNil(PunycodeDecoder.decodeLabel("apple"))
    }

    // MARK: - Signal 2: Brand Name Inside a Different Domain

    func testSignal2BrandInOtherDomainTruePositives() {
        let guardEngine = PhishingGuard()
        let cases = [
            "https://microsoft.com.secure-login.xyz/",
            "https://login-microsoftonline.support/",
            "https://mitid.verify-account.example/",
            "https://lvc.dk.evil.example/invoice",
            "https://joejuice-payroll.example/payslip",
            "https://microsoft-login.github.io/auth"
        ]

        for raw in cases {
            let url = URL(string: raw)!
            let result = guardEngine.evaluate(url: url)
            XCTAssertEqual(result.level, .danger, "Expected danger for \(raw), got \(result.signals)")
            XCTAssertTrue(
                result.signals.contains { $0.kind == .brandInOtherDomain },
                "Expected brandInOtherDomain for \(raw), got \(result.signals)"
            )
        }

        // Path-only brand matches stay warn at most even with lure words
        for raw in [
            "https://evil.example/paypal/login",
            "https://evil.example/microsoft.com/verify"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .warn, "Expected warn for path-only \(raw), got \(result.signals)")
            XCTAssertTrue(result.signals.contains { $0.kind == .brandInOtherDomain }, raw)
        }
    }

    // MARK: - False Positives (Critical Legitimate Domains & Safe Links)

    func testFalsePositivesLegitimateDomainsAndSafeLinksAreNotDanger() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore(knownDomains: [
            "microsoft.com", "microsoftonline.com", "google.com", "sharepoint.com",
            "github.com", "gitlab.com", "example.com", "lvc.dk", "joejuice.com",
            "heatharmony.dk", "padelyard.dk", "rave-yoga.com", "lumifone.com", "myshopify.com"
        ])
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        let guardEngine = PhishingGuard()
        let legitimateURLs: [URL] = [
            URL(string: "https://microsoft.com/")!,
            URL(string: "https://www.microsoft.com/en-us/security")!,
            URL(string: "https://login.microsoftonline.com/common/oauth2/authorize?redirect_uri=https%3A%2F%2Fportal.azure.com")!,
            URL(string: "https://accounts.google.com/v3/signin/identifier?continue=https%3A%2F%2Fmail.google.com%2Fmail%2F")!,
            URL(string: "https://joejuice.sharepoint.com/sites/Engineering/Shared%20Documents")!,
            URL(string: "https://joejuice-my.sharepoint.com/personal/demo_joejuice_com")!,
            URL(string: "https://rave-yoga.myshopify.com/admin")!,
            URL(string: "https://github.com/microsoft/vscode")!,
            URL(string: "https://github.com/flexchar")!,
            URL(string: "https://gitlab.com/acme/project")!,
            URL(string: "https://lvc.dk/")!,
            URL(string: "https://joejuice.com/")!,
            URL(string: "https://heatharmony.dk/")!,
            URL(string: "https://padelyard.dk/")!,
            URL(string: "https://rave-yoga.com/")!,
            URL(string: "https://lumifone.com/")!,
            URL(string: "https://blog.example.com/2026/apple-silicon-benchmarks")!,
            URL(string: "https://docs.example.com/office/directions")!,
            URL(string: "https://tv.example.com/live")!,
            outlookSafeLink("https://docs.example.com/guide?tab=1"),
            teamsSafeLink("https://docs.example.com/guide?tab=1")
        ]

        for url in legitimateURLs {
            let result = guardEngine.evaluate(url: url, seenStore: store)
            XCTAssertNotEqual(result.level, .danger, "Legitimate URL must not be danger: \(url.absoluteString) -> \(result.signals)")
            XCTAssertEqual(result.level, .none, "Expected clean for known legitimate URL: \(url.absoluteString) -> \(result.signals)")
        }

        // Also check unseen legitimate login domains (never seen yet): must NOT be danger or warn
        let emptyStore = SeenDomainStore(fileURL: dir.appendingPathComponent("empty.json"), settings: PhishingGuardSettings(defaults: defaults))
        for raw in [
            "https://microsoft.com/",
            "https://login.microsoftonline.com/common/oauth2/authorize?redirect_uri=https%3A%2F%2Fportal.azure.com",
            "https://accounts.google.com/signin?continue=https%3A%2F%2Fmail.google.com",
            "https://joejuice.sharepoint.com/sites/Team"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!, seenStore: emptyStore)
            XCTAssertLessThanOrEqual(result.level, .info, "Official URL should never warn or danger even on first visit: \(raw) -> \(result.signals)")
        }
    }

    func testSpoofedSafeLinkWrapperIsFlaggedAsDanger() {
        let guardEngine = PhishingGuard()
        let spoof1 = outlookSafeLink("https://example.com", host: "safelinks.protection.outlook.com.evil.example")
        let spoof2 = outlookSafeLink("https://example.com", host: "fake-safelinks.protection.outlook.com")

        for url in [spoof1, spoof2] {
            let result = guardEngine.evaluate(url: url)
            XCTAssertEqual(result.level, .danger, "Spoofed Safe Link wrapper must be danger: \(url)")
            XCTAssertTrue(result.signals.contains { $0.kind == .spoofedSafeLinkWrapper })
        }

        // Real Safe Link wrapping a phishing destination evaluates the unwrapped destination
        let wrappedPhish = outlookSafeLink("https://micros0ft-security.com/account/verify?id=abc")
        let wrappedResult = guardEngine.evaluate(url: wrappedPhish)
        XCTAssertEqual(wrappedResult.level, .danger)
        XCTAssertTrue(wrappedResult.signals.contains { $0.kind == .lookalikeDomain })
        XCTAssertEqual(wrappedResult.registrableDomain, "micros0ft-security.com")
    }

    // MARK: - Signal 3: Raw IP, user@host, Non-Standard Port

    func testSignal3RawIPUserinfoAndNonStandardPort() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore(knownDomains: ["example.com"])
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        let ipv4 = guardEngine.evaluate(url: URL(string: "https://203.0.113.42/portal")!, seenStore: store)
        XCTAssertEqual(ipv4.level, .warn)
        XCTAssertTrue(ipv4.signals.contains { $0.kind == .rawIPHost })

        let ipv6 = guardEngine.evaluate(url: URL(string: "https://[2001:db8::1]/portal")!, seenStore: store)
        XCTAssertEqual(ipv6.level, .warn)
        XCTAssertTrue(ipv6.signals.contains { $0.kind == .rawIPHost })

        let userinfoDot = guardEngine.evaluate(url: URL(string: "https://microsoft.com@example.com/page")!, seenStore: store)
        XCTAssertEqual(userinfoDot.level, .danger)
        XCTAssertTrue(userinfoDot.signals.contains { $0.kind == .urlUserinfo })

        let userinfoPlain = guardEngine.evaluate(url: URL(string: "https://user@example.com/page")!, seenStore: store)
        XCTAssertEqual(userinfoPlain.level, .warn)
        XCTAssertTrue(userinfoPlain.signals.contains { $0.kind == .urlUserinfo })

        let oddPort = guardEngine.evaluate(url: URL(string: "https://example.com:8443/page")!, seenStore: store)
        XCTAssertEqual(oddPort.level, .warn)
        XCTAssertTrue(oddPort.signals.contains { $0.kind == .nonStandardPort })

        // Standard port 443 is clean
        let stdPort = guardEngine.evaluate(url: URL(string: "https://example.com:443/page")!, seenStore: store)
        XCTAssertEqual(stdPort.level, .none)
    }

    // MARK: - Signal 4: Link Shorteners & Open Redirects

    func testSignal4ShortenersAndOpenRedirects() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore(knownDomains: ["example.com", "microsoftonline.com", "google.com"])
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        for short in ["goo.gl", "bit.ly", "t.co", "tinyurl.com", "ow.ly", "is.gd", "buff.ly", "rebrand.ly", "cutt.ly", "lnkd.in"] {
            let result = guardEngine.evaluate(url: URL(string: "https://\(short)/3xYz")!, seenStore: store)
            XCTAssertEqual(result.level, .warn, "Expected warn for \(short)")
            XCTAssertTrue(result.signals.contains { $0.kind == .linkShortener }, "Missing linkShortener for \(short)")
        }

        // Teams Safe Link wrapping bit.ly must unwrap and flag linkShortener as warn (not danger)
        let teamsBitly = teamsSafeLink("https://bit.ly/3xYz")
        let teamsBitlyResult = guardEngine.evaluate(url: teamsBitly, seenStore: store)
        XCTAssertEqual(teamsBitlyResult.level, .warn)
        XCTAssertTrue(teamsBitlyResult.signals.contains { $0.kind == .linkShortener })

        // Open redirect on unseen non-Microsoft host -> warn
        let openRedirect = guardEngine.evaluate(
            url: URL(string: "https://unseen-click.example/click?next=https%3A%2F%2Fother.example.org%2Flanding")!,
            seenStore: store
        )
        XCTAssertEqual(openRedirect.level, .warn)
        XCTAssertTrue(openRedirect.signals.contains { $0.kind == .openRedirect })

        // Known redirector google.com/url -> warn even though google.com is known
        let googleRedirect = guardEngine.evaluate(
            url: URL(string: "https://www.google.com/url?q=https%3A%2F%2Fother.example.org%2Flanding")!,
            seenStore: store
        )
        XCTAssertEqual(googleRedirect.level, .warn)
        XCTAssertTrue(googleRedirect.signals.contains { $0.kind == .openRedirect })

        // Same-domain redirect on non-Microsoft host -> clean
        let sameDomainRedirect = guardEngine.evaluate(
            url: URL(string: "https://example.com/auth?next=https%3A%2F%2Fapp.example.com%2Fhome")!,
            seenStore: store
        )
        XCTAssertEqual(sameDomainRedirect.level, .none)

        // Microsoft host with external benign redirect_uri -> clean
        let msRedirect = guardEngine.evaluate(
            url: URL(string: "https://login.microsoftonline.com/common?redirect_uri=https%3A%2F%2Fexample.com")!,
            seenStore: store
        )
        XCTAssertEqual(msRedirect.level, .none)
    }

    // MARK: - Signal 5: Plain HTTP

    func testSignal5PlainHTTP() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore(knownDomains: ["example.com"])
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        let httpResult = guardEngine.evaluate(url: URL(string: "http://example.com/page")!, seenStore: store)
        XCTAssertEqual(httpResult.level, .warn)
        XCTAssertTrue(httpResult.signals.contains { $0.kind == .plainHTTP })

        let httpsResult = guardEngine.evaluate(url: URL(string: "https://example.com/page")!, seenStore: store)
        XCTAssertEqual(httpsResult.level, .none)
    }

    // MARK: - Signal 6: Credential Lure Words + Unseen Domain

    func testSignal6CredentialLureCombinedWithNeverSeenDomain() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        for raw in [
            "https://unseen-portal.example/account/verify",
            "https://unseen-hr.example/payslip/2026",
            "https://unseen-dk.example/loenseddel",
            "https://unseen-dk.example/faktura/betaling",
            "https://unseen-dk.example/loen/januar",
            "https://unseen-dk.example/l%C3%B8n/januar",
            "https://unseen-dk.example/sikkerhed/adgangskode"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!, seenStore: store)
            XCTAssertEqual(result.level, .warn, "Expected warn for \(raw)")
            XCTAssertTrue(result.signals.contains { $0.kind == .credentialLureOnNewDomain }, "Missing lure signal for \(raw)")
        }

        // Word-boundary false positive: "london" and "belong" must not match "lon"
        let london = guardEngine.evaluate(url: URL(string: "https://visit-london.example/belong")!, seenStore: store)
        XCTAssertFalse(london.signals.contains { $0.kind == .credentialLureOnNewDomain })
        XCTAssertEqual(london.level, .info) // first visit only

        // Once domain is recorded as seen, Signal 6 and Signal 7 both clear
        store.record(registrableDomain: "unseen-portal.example")
        let afterSeen = guardEngine.evaluate(url: URL(string: "https://unseen-portal.example/account/verify")!, seenStore: store)
        XCTAssertEqual(afterSeen.level, .none)
    }

    // MARK: - Signal 7: First Visit & Known Domains (Routing Rule / Profile Hint)

    func testSignal7FirstVisitAndKnownRulesOrHints() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        // First visit to an unseen non-protected domain -> info ("first visit")
        let firstVisit = guardEngine.evaluate(url: URL(string: "https://unseen-blog.example/post")!, seenStore: store)
        XCTAssertEqual(firstVisit.level, .info)
        XCTAssertEqual(firstVisit.infoChipText, "first visit")
        XCTAssertTrue(firstVisit.signals.contains { $0.kind == .firstVisit })

        // Protected official domains count as known (no "first visit" chip)
        for official in [
            "https://skat.dk/",
            "https://mitid.dk/",
            "https://github.com/flexchar",
            "https://teams.microsoft.com/"
        ] {
            let res = guardEngine.evaluate(url: URL(string: official)!, seenStore: store)
            XCTAssertEqual(res.level, .none, "Expected no first-visit chip on \(official), got \(res.signals)")
            XCTAssertFalse(res.hasFirstVisit, official)
        }

        // Routing rule treats domain as known
        let rule = RoutingRule(host: "docs.ruled.example", profileID: "safari:safari")
        let withRule = guardEngine.evaluate(url: URL(string: "https://app.ruled.example/page")!, rules: [rule], seenStore: store)
        XCTAssertEqual(withRule.level, .none)

        // Profile hint host (hover.com) treats domain as known, but query-string hint keywords do NOT
        let withHintHost = guardEngine.evaluate(url: URL(string: "https://www.hover.com/control_panel")!, seenStore: store)
        XCTAssertEqual(withHintHost.level, .none)

        let queryHintPhish = guardEngine.evaluate(url: URL(string: "https://evil-phish.example/login/password?ref=shopify")!, seenStore: store)
        XCTAssertEqual(queryHintPhish.level, .warn)
        XCTAssertTrue(queryHintPhish.signals.contains { $0.kind == .credentialLureOnNewDomain })

        // After recording unseen-blog.example as seen -> clean
        store.record(registrableDomain: "unseen-blog.example")
        let secondVisit = guardEngine.evaluate(url: URL(string: "https://unseen-blog.example/post")!, seenStore: store)
        XCTAssertEqual(secondVisit.level, .none)
    }

    // MARK: - Signal 8: Risky / Cheap TLDs

    func testSignal8RiskyTLDs() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        for tld in ["zip", "mov", "top", "xyz", "click", "link", "country", "gq", "tk", "ml", "cf", "ga", "support", "rest", "cam"] {
            let domain = "demo.\(tld)"
            store.record(registrableDomain: domain)
            let result = guardEngine.evaluate(url: URL(string: "https://\(domain)/")!, seenStore: store)
            XCTAssertEqual(result.level, .info, "Expected info for .\(tld)")
            XCTAssertTrue(result.signals.contains { $0.kind == .riskyTLD }, "Missing riskyTLD for .\(tld)")
        }
    }

    // MARK: - Mailto Evaluation (Signals 1-2 Only)

    func testMailtoRunsSignals1And2OnRecipientDomains() throws {
        let guardEngine = PhishingGuard()

        let spoof1 = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:ceo@1vc.dk")!))
        let res1 = guardEngine.evaluate(mailto: spoof1)
        XCTAssertEqual(res1.level, .danger)
        XCTAssertTrue(res1.signals.contains { $0.kind == .lookalikeDomain })

        let spoof2 = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:billing@joejucie.com")!))
        let res2 = guardEngine.evaluate(mailto: spoof2)
        XCTAssertEqual(res2.level, .danger)

        let spoof3 = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:alice@example.com?cc=hr@lvc.dk.evil.example")!))
        let res3 = guardEngine.evaluate(mailto: spoof3)
        XCTAssertEqual(res3.level, .danger)
        XCTAssertTrue(res3.signals.contains { $0.kind == .brandInOtherDomain })

        let legit = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:hello@lvc.dk,team@example.com")!))
        let legitRes = guardEngine.evaluate(mailto: legit)
        XCTAssertEqual(legitRes.level, .none)
    }

    // MARK: - Salted SHA-256 SeenDomainStore (No Plaintext on Disk)

    func testSeenDomainStorePersistsOnlySaltedHashesWithNoPlaintextDomainOnDisk() throws {
        let (dir, defaults, suite, settings, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let fileURL = dir.appendingPathComponent("seen-domains.json")

        XCTAssertFalse(store.contains(registrableDomain: "secret-client.example"))
        XCTAssertTrue(store.record(registrableDomain: "secret-client.example"))
        XCTAssertFalse(store.record(registrableDomain: "secret-client.example")) // idempotent
        XCTAssertTrue(store.contains(registrableDomain: "secret-client.example"))
        XCTAssertTrue(store.contains(registrableDomain: "SECRET-CLIENT.EXAMPLE"))

        store.flushPendingWrites()
        let rawText = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawText.contains("secret-client"), "Plaintext domain must never be written to disk")
        XCTAssertFalse(rawText.contains("example"), "Plaintext domain must never be written to disk")
        XCTAssertTrue(rawText.contains(settings.saltedHash(forRegistrableDomain: "secret-client.example")))

        // Reload in fresh store instance with same UserDefaults salt
        let reloaded = SeenDomainStore(fileURL: fileURL, settings: PhishingGuardSettings(defaults: defaults))
        XCTAssertTrue(reloaded.contains(registrableDomain: "secret-client.example"))
        XCTAssertFalse(reloaded.contains(registrableDomain: "other.example"))

        // Different salt cannot match previous hashes
        let otherSuite = "test.browserchooser.salt.\(UUID().uuidString)"
        let otherDefaults = UserDefaults(suiteName: otherSuite)!
        defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
        let otherSettings = PhishingGuardSettings(defaults: otherDefaults)
        XCTAssertNotEqual(
            settings.saltedHash(forRegistrableDomain: "secret-client.example"),
            otherSettings.saltedHash(forRegistrableDomain: "secret-client.example")
        )
    }

    // MARK: - Optional RDAP Domain Age Checker

    func testRDAPNeverCalledWhenToggleOffAndSendsOnlyRegistrableDomainWhenOn() async throws {
        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL] = []
            var responseJSON: String = ""
            var statusCode: Int = 200

            func record(_ url: URL) -> RDAPFetchResponse {
                lock.lock()
                urls.append(url)
                let code = statusCode
                let data = Data(responseJSON.utf8)
                lock.unlock()
                return RDAPFetchResponse(statusCode: code, data: data)
            }

            var recordedURLs: [URL] {
                lock.lock()
                defer { lock.unlock() }
                return urls
            }
        }

        let (dir, defaults, suite, settings, _) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        // Defaults: guard enabled, RDAP OFF
        XCTAssertTrue(settings.isEnabled)
        XCTAssertFalse(settings.checkDomainAgeOnline)

        let recorder = RequestRecorder()
        let fixedNow = ISO8601DateFormatter().date(from: "2026-12-11T12:00:00Z")!
        let cacheURL = dir.appendingPathComponent("rdap-cache.json")
        let checker = DomainAgeChecker(
            settings: settings,
            cacheURL: cacheURL,
            nowProvider: { fixedNow },
            fetcher: { url, _ in recorder.record(url) }
        )

        // 1. Toggle OFF -> fetcher NEVER called
        let offResult = await checker.check(registrableDomain: "fresh-phish-demo.com")
        XCTAssertNil(offResult)
        XCTAssertEqual(recorder.recordedURLs.count, 0, "RDAP must never be called when toggle is off")

        // 2. Toggle ON -> young domain (< 30 days) flagged, called with ONLY registrable domain
        settings.checkDomainAgeOnline = true
        recorder.responseJSON = #"{"events":[{"eventAction":"registration","eventDate":"2026-12-06T10:00:00Z"}]}"#
        let youngSignal = await checker.check(registrableDomain: "fresh-phish-demo.com")
        XCTAssertEqual(recorder.recordedURLs.map(\.absoluteString), ["https://rdap.org/domain/fresh-phish-demo.com"])
        XCTAssertEqual(youngSignal?.kind, .newlyRegisteredDomain)
        XCTAssertEqual(youngSignal?.severity, .warn)
        XCTAssertEqual(youngSignal?.reason, "Domain registered 5 days ago")

        // 3. Second call within 7 days hits disk cache (no second network call) and stores NO plaintext domain on disk
        let cachedSignal = await checker.check(registrableDomain: "fresh-phish-demo.com")
        XCTAssertEqual(recorder.recordedURLs.count, 1, "Second lookup must hit 7-day cache")
        XCTAssertEqual(cachedSignal, youngSignal)

        checker.flushPendingWrites()
        let cacheContents = try String(contentsOf: cacheURL, encoding: .utf8)
        XCTAssertFalse(cacheContents.contains("fresh-phish-demo"), "RDAP cache must not store plaintext domains on disk")

        // 4. Reloaded checker hits persisted disk cache
        let reloadedChecker = DomainAgeChecker(
            settings: settings,
            cacheURL: cacheURL,
            nowProvider: { fixedNow },
            fetcher: { url, _ in recorder.record(url) }
        )
        let persistedSignal = await reloadedChecker.check(registrableDomain: "fresh-phish-demo.com")
        XCTAssertEqual(recorder.recordedURLs.count, 1)
        XCTAssertEqual(persistedSignal, youngSignal)

        // 5. Domain older than 30 days returns nil
        recorder.responseJSON = #"{"events":[{"eventAction":"registration","eventDate":"2020-01-15T08:00:00Z"}]}"#
        let oldSignal = await checker.check(registrableDomain: "established-demo.org")
        XCTAssertNil(oldSignal)
        XCTAssertEqual(recorder.recordedURLs.count, 2)
        XCTAssertEqual(recorder.recordedURLs.last?.absoluteString, "https://rdap.org/domain/established-demo.org")

        // 6. Seen domains (isUnseen: false) are skipped
        let seenSkip = await checker.check(registrableDomain: "already-seen-demo.org", isUnseen: false)
        XCTAssertNil(seenSkip)
        XCTAssertEqual(recorder.recordedURLs.count, 2)

        // 7. Rejects paths/queries/IPs, protected official domains, and private/reserved suffixes
        XCTAssertNil(DomainAgeChecker.rdapURL(forRegistrableDomain: "demo.com/secret?token=1"))
        XCTAssertNil(DomainAgeChecker.rdapURL(forRegistrableDomain: "203.0.113.10"))
        for excluded in [
            "microsoft.com", "mitid.dk", "lvc.dk", "github.com",
            "host.local", "app.internal", "box.lan", "nas.home", "corp.corp",
            "wiki.intranet", "home.arpa", "node.ts.net", "box.localdomain",
            "fresh-phish.example", "bad.invalid", "app.test"
        ] {
            XCTAssertNil(DomainAgeChecker.rdapURL(forRegistrableDomain: excluded), "RDAP must exclude \(excluded)")
            let skipped = await checker.check(registrableDomain: excluded)
            XCTAssertNil(skipped)
        }
        XCTAssertEqual(recorder.recordedURLs.count, 2)

        // 8. Negative-caches non-2xx responses for 24 h
        let mutableNow = LockedDate(fixedNow)
        let negChecker = DomainAgeChecker(
            settings: settings,
            cacheURL: dir.appendingPathComponent("rdap-neg-cache.json"),
            nowProvider: { mutableNow.value },
            fetcher: { url, _ in recorder.record(url) }
        )
        recorder.statusCode = 404
        recorder.responseJSON = "{}"
        let first404 = await negChecker.check(registrableDomain: "missing-rdap-demo.org")
        XCTAssertNil(first404)
        XCTAssertEqual(recorder.recordedURLs.count, 3)

        // 12 hours later -> still negatively cached (no fetch)
        mutableNow.value = fixedNow.addingTimeInterval(12 * 3600)
        let second404 = await negChecker.check(registrableDomain: "missing-rdap-demo.org")
        XCTAssertNil(second404)
        XCTAssertEqual(recorder.recordedURLs.count, 3)

        // 25 hours later -> cache expired, re-fetches
        mutableNow.value = fixedNow.addingTimeInterval(25 * 3600)
        recorder.statusCode = 200
        recorder.responseJSON = #"{"events":[{"eventAction":"registration","eventDate":"2026-12-10T10:00:00Z"}]}"#
        let afterExpiry = await negChecker.check(registrableDomain: "missing-rdap-demo.org")
        XCTAssertEqual(recorder.recordedURLs.count, 4)
        XCTAssertEqual(afterExpiry?.kind, .newlyRegisteredDomain)
    }

    // MARK: - Chooser UI: Danger Mode Double-Press Confirm, Return Disabled, Escape Cancels

    @MainActor
    func testDangerModeHasNoPreselectionDisablesReturnRequiresDoublePressAndEscapeCancels() throws {
        let destinations: [ChooserDestination] = [
            .browser(BrowserProfile(browser: .edge, directory: "Default", name: "Personal")),
            .browser(BrowserProfile(browser: .chrome, directory: "Default", name: "JOE")),
            .browser(BrowserProfile(browser: .safari, directory: nil, name: "Safari"))
        ]
        let dangerURL = URL(string: "https://micros0ft-security.com/account/verify?id=abc")!
        let assessment = PhishingGuard().evaluate(url: dangerURL)
        XCTAssertEqual(assessment.level, .danger)

        var chosen: [ChooserDestination] = []
        var closedCount = 0
        let controller = ChooserWindowController(
            url: dangerURL,
            destinations: destinations,
            issues: [],
            sourceApp: SourceApp(name: "Outlook", bundleIdentifier: nil, bundleURL: nil),
            guardAssessment: assessment,
            choose: { _, dest in chosen.append(dest) },
            closed: { _ in closedCount += 1 }
        )
        let window = try XCTUnwrap(controller.window)
        let chooserView = try XCTUnwrap(window.contentViewController as? ChooserView)
        window.contentView?.layoutSubtreeIfNeeded()

        let views = allSubviews(of: try XCTUnwrap(window.contentView))
        let labels = views.compactMap { $0 as? NSTextField }
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-accent" }?.isHidden, false)
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-banner" }?.isHidden, false)
        XCTAssertEqual(labels.first { $0.identifier?.rawValue == "header-guard-headline" }?.stringValue, "This looks like phishing")
        XCTAssertEqual(labels.first { $0.identifier?.rawValue == "header-guard-hint" }?.isHidden, false)
        XCTAssertEqual(labels.first { $0.identifier?.rawValue == "header-guard-hint" }?.stringValue, "Press a number twice to open")
        XCTAssertEqual(labels.first { $0.identifier?.rawValue == "header-guard-confirm" }?.isHidden, true)
        XCTAssertTrue(labels.first { $0.identifier?.rawValue == "header-guard-reason" }?.stringValue.contains("microsoft.com") == true)

        // Return does NOTHING in danger mode
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 36, characters: "\r"))
        XCTAssertTrue(chosen.isEmpty, "Return must do nothing in danger mode")

        // Arrow keys do not enable Return in danger mode
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 125, characters: nil))
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 36, characters: "\r"))
        XCTAssertTrue(chosen.isEmpty)

        // First press of '2' arms confirm and shows prompt without opening
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 19, characters: "2"))
        XCTAssertTrue(chosen.isEmpty, "First number press must not open in danger mode")
        let confirmLabel = try XCTUnwrap(labels.first { $0.identifier?.rawValue == "header-guard-confirm" })
        XCTAssertFalse(confirmLabel.isHidden)
        XCTAssertEqual(confirmLabel.stringValue, "press 2 again to open anyway")
        XCTAssertEqual(labels.first { $0.identifier?.rawValue == "header-guard-hint" }?.isHidden, true)

        // Pressing a different number '1' switches confirm prompt without opening
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1"))
        XCTAssertTrue(chosen.isEmpty, "Pressing a different number must switch confirmation, not open")
        XCTAssertEqual(confirmLabel.stringValue, "press 1 again to open anyway")

        // Pressing '1' a second time opens destination 0
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1"))
        XCTAssertEqual(chosen, [destinations[0]])

        // Escape always cancels
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 53, characters: "\u{1b}"))
        XCTAssertEqual(closedCount, 1)

        // Reusing panel for a clean URL resets danger state and re-enables Return
        chosen.removeAll()
        controller.configure(
            url: URL(string: "https://example.com/")!,
            destinations: destinations,
            issues: [],
            guardAssessment: .clean,
            choose: { _, dest in chosen.append(dest) },
            closed: { _ in closedCount += 1 }
        )
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-accent" }?.isHidden, true)
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-banner" }?.isHidden, true)
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 36, characters: "\r"))
        XCTAssertEqual(chosen, [destinations[0]])
    }

    @MainActor
    func testAsyncGuardSignalUpdateUpgradesInfoHeaderToWarn() throws {
        let destinations: [ChooserDestination] = [
            .browser(BrowserProfile(browser: .safari, directory: nil, name: "Safari"))
        ]
        let url = URL(string: "https://unseen-site.example/article")!
        let infoAssessment = PhishingGuard().evaluate(url: url)
        XCTAssertEqual(infoAssessment.level, .info)

        let controller = ChooserWindowController(
            url: url,
            destinations: destinations,
            issues: [],
            guardAssessment: infoAssessment,
            choose: { _, _ in },
            closed: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        let views = allSubviews(of: try XCTUnwrap(window.contentView))
        let labels = views.compactMap { $0 as? NSTextField }

        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-info-chip" }?.isHidden, false)
        XCTAssertEqual(labels.first { $0.identifier?.rawValue == "header-guard-info-label" }?.stringValue, "first visit")
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-banner" }?.isHidden, true)
        let initialHeight = window.contentLayoutRect.height

        controller.appendGuardSignals([
            PhishingSignal(kind: .newlyRegisteredDomain, severity: .warn, reason: "Domain registered 4 days ago")
        ])
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-accent" }?.isHidden, false)
        XCTAssertEqual(views.first { $0.identifier?.rawValue == "header-guard-banner" }?.isHidden, false)
        XCTAssertTrue(labels.first { $0.identifier?.rawValue == "header-guard-reason" }?.stringValue.contains("Domain registered 4 days ago") == true)
        XCTAssertGreaterThan(window.contentLayoutRect.height, initialHeight)
    }

    // MARK: - Settings Toggles & Auto-Route Pause on Danger

    @MainActor
    func testSettingsWindowPhishingGuardTogglesPersistToDefaults() throws {
        let (dir, defaults, suite, guardSettings, _) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let ruleStore = RoutingRuleStore(defaults: defaults)
        let settings = SettingsWindowController(
            store: ruleStore,
            profiles: [BrowserProfile(browser: .safari, directory: nil, name: "Safari")],
            guardSettings: guardSettings,
            closed: {}
        )
        let views = allSubviews(of: try XCTUnwrap(settings.window?.contentView))
        let enabledCheckbox = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings-phishing-guard-enabled" })
        let rdapCheckbox = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings-phishing-guard-rdap" })

        XCTAssertEqual(enabledCheckbox.state, .on)
        XCTAssertEqual(rdapCheckbox.state, .off)
        XCTAssertTrue(rdapCheckbox.isEnabled)

        // Toggle RDAP on
        rdapCheckbox.performClick(nil)
        XCTAssertTrue(guardSettings.checkDomainAgeOnline)

        // Toggle phishing guard off -> disables RDAP checkbox and persists false
        enabledCheckbox.performClick(nil)
        XCTAssertFalse(guardSettings.isEnabled)
        XCTAssertFalse(rdapCheckbox.isEnabled)

        // Re-enable
        enabledCheckbox.performClick(nil)
        XCTAssertTrue(guardSettings.isEnabled)
        XCTAssertTrue(rdapCheckbox.isEnabled)
    }

    @MainActor
    func testDangerAssessmentPausesAutomaticRoutingRule() throws {
        let (dir, defaults, suite, guardSettings, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let ruleStore = RoutingRuleStore(defaults: defaults)
        try ruleStore.save([
            RoutingRule(host: "joejuice", profileID: "safari:safari", matchKind: .urlText)
        ])

        var opened: [URL] = []
        var chooserFallbacks: [(URL, [String])] = []
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: store,
            profileProvider: { ([safari], []) },
            browserOpener: { url, _, done in
                opened.append(url)
                done(.success(()))
            },
            fallbackObserver: { url, issues in
                chooserFallbacks.append((url, issues))
            }
        )

        let phishURL = URL(string: "https://evil-portal.xyz/joejuice/login")!
        app.application(NSApplication.shared, open: [phishURL])

        XCTAssertTrue(opened.isEmpty, "Automatic routing must pause when phishing guard detects danger")
        XCTAssertEqual(chooserFallbacks.count, 1)
        XCTAssertEqual(chooserFallbacks[0].0, phishURL)
        XCTAssertFalse(store.contains(registrableDomain: "evil-portal.xyz"), "Showing chooser must not mark domain as seen")
    }

    @MainActor
    func testMailtoDangerModeDisablesReturnAndRequiresDoublePressConfirm() throws {
        let mailto = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:ceo@1vc.dk")!))
        let assessment = PhishingGuard().evaluate(mailto: mailto)
        XCTAssertEqual(assessment.level, .danger)

        var chosen: [MailtoDestination] = []
        var closedCount = 0
        let controller = ChooserWindowController(
            mailto: mailto,
            destinations: [.copyAddress, .gmailInEdge],
            guardAssessment: assessment,
            choose: { _, dest in chosen.append(dest) },
            closed: { _ in closedCount += 1 }
        )
        let window = try XCTUnwrap(controller.window)
        let chooserView = try XCTUnwrap(window.contentViewController as? ChooserView)

        // Return does nothing on danger mailto
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 36, characters: "\r"))
        XCTAssertTrue(chosen.isEmpty)

        // First press of '1' arms confirmation
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1"))
        XCTAssertTrue(chosen.isEmpty)

        // Second press of '1' confirms and triggers action
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1"))
        XCTAssertEqual(chosen, [.copyAddress])

        // Escape cancels
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 53, characters: "\u{1b}"))
        XCTAssertEqual(closedCount, 1)
    }

    func testGuardDisabledReturnsCleanForURLAndMailto() throws {
        let guardEngine = PhishingGuard()
        let phish = URL(string: "https://micros0ft-security.com/account/verify?id=abc")!
        XCTAssertEqual(guardEngine.evaluate(url: phish, isEnabled: false), .clean)

        let mailto = try XCTUnwrap(MailtoLink.parse(URL(string: "mailto:ceo@1vc.dk")!))
        XCTAssertEqual(guardEngine.evaluate(mailto: mailto, isEnabled: false), .clean)
    }

    // MARK: - Review Findings Regression Suite (Bypasses, False Positives, UI, SEB Kort)

    func testSafeLinksInspectionUnwrapsMaliciousAndFlagsUnreadable() {
        let guardEngine = PhishingGuard()

        let nested = "https://eur01.safelinks.protection.outlook.com/?url="
            + "https%3A%2F%2Feur02.safelinks.protection.outlook.com%2F%3Furl%3Dhttps%253A%252F%252Fmicros0ft.com%252Flogin"

        let dangerCases = [
            "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fuser%40micros0ft.com%2Flogin",
            "https://eur01.safelinks.protection.outlook.com/?URL=https%3A%2F%2Fmicros0ft.com%2Flogin",
            nested,
            "https://eur01.safelinks.protection.outlook.com/?url=javascript:alert(1)",
            "https://eur01.safelinks.protection.outlook.com/ap/w-59584e83/?url=https%3A%2F%2Fpaypa1.com%2Flogin&data=y",
            "https://statics.teams.cdn.office.net/evergreen-assets/safelinks/2/atp-safelinks.html?url=https%3A%2F%2Fuser%40micros0ft.com%2Flogin"
        ]
        for raw in dangerCases {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .danger, "Expected danger for Safe Link \(raw), got \(result.signals)")
        }

        // Unreadable genuine Safe Links wrapper emits warn instead of appearing clean as outlook.com
        let unreadable = guardEngine.evaluate(url: URL(string: "https://eur01.safelinks.protection.outlook.com/?data=only")!)
        XCTAssertEqual(unreadable.level, .warn)
        XCTAssertTrue(unreadable.signals.contains { $0.reason == "Safe Links destination could not be read" })
    }

    func testIDNDiacriticsConfusablesAndMixedScripts() {
        let guardEngine = PhishingGuard()

        let dangerCases = [
            "https://googl\u{00E9}.com/",   // googlé.com
            "https://g\u{00F3}ogle.com/",   // góogle.com
            "https://g\u{00ED}thub.com/",   // gíthub.com
            "https://\u{00E0}pple.com/",    // àpple.com
            "https://p\u{00E0}ypal.com/",   // pàypal.com
            "https://m\u{00ED}tid.dk/",     // mítid.dk
            "https://b\u{00F3}rger.dk/",    // bórger.dk
            "https://\u{0262}oogle.com/",   // ɢoogle.com
            "https://git\u{04BB}ub.com/",   // Cyrillic һ
            "https://micr\u{043E}soft.com/", // Cyrillic о
            "https://sl\u{0430}ck.com/"     // Mixed Latin + Cyrillic а
        ]
        for raw in dangerCases {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .danger, "Expected danger for IDN \(raw), got \(result.signals)")
        }

        // Legitimate Danish IDN stays info (not danger)
        let kbh = guardEngine.evaluate(url: URL(string: "https://xn--kbenhavn-54a.dk/")!)
        XCTAssertEqual(kbh.level, .info, "Expected info for københavn.dk, got \(kbh.signals)")
    }

    func testHomoglyphBrandInSubdomainsSLDAndHostDomainToken() {
        let guardEngine = PhishingGuard()
        for raw in [
            "https://micros0ft.evil.com/",
            "https://paypa1.com.evil-site.net/",
            "https://g00gle.evil-site.net/",
            "https://micros0ftportal.com/",
            "https://paypa1center.com/",
            "https://lvc.dk-mail.com/",
            "https://office.com-docs.net/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .danger, "Expected danger for \(raw), got \(result.signals)")
        }
    }

    func testMultiTenantPublicHostingAndTrustedTenantBoundaries() {
        let guardEngine = PhishingGuard()

        // Public hosting roots run subdomain/path brand + lure checks
        for raw in [
            "https://microsoft-login.z13.web.core.windows.net/",
            "https://storage.googleapis.com/paypal-secure/login.html",
            "https://sites.google.com/view/microsoft-login-verify",
            "https://danskebank-login.blob.core.windows.net/verify"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertGreaterThanOrEqual(result.level, .warn, "Expected >= warn for \(raw), got \(result.signals)")
        }
        XCTAssertEqual(guardEngine.evaluate(url: URL(string: "https://micros0ft.github.io/")!).level, .danger)

        // Common targets on trusted-tenant SaaS hosts are NOT exempt
        for raw in [
            "https://mitid.zendesk.com/hc/login",
            "https://paypal.sharepoint.com/sites/login",
            "https://nordea-dk.myshopify.com/account/login"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertGreaterThanOrEqual(result.level, .warn, "Expected >= warn for \(raw), got \(result.signals)")
        }

        // Brand subdomains on shared platforms owned by that brand => warn at most
        for raw in [
            "https://microsoft.github.io/",
            "https://shopify.github.io/",
            "https://apple.stackexchange.com/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertLessThanOrEqual(result.level, .warn, "Expected <= warn for \(raw), got \(result.signals)")
        }

        // Owner personal/client tenants on SaaS hosts => no danger
        for raw in [
            "https://joejuice.okta.com/",
            "https://joejuice.notion.site/",
            "https://heatharmony.yogo.dk/",
            "https://lumifone.sentry.io/",
            "https://heatharmony.pages.dev/",
            "https://lumifone-staging.vercel.app/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertLessThan(result.level, .danger, "Expected < danger for owner tenant \(raw), got \(result.signals)")
        }

        // Enabled exact-host routing rule suppresses brand checks for that host
        let exactRule = RoutingRule(host: "apple.stackexchange.com", profileID: "safari:safari")
        let suppressed = guardEngine.evaluate(url: URL(string: "https://apple.stackexchange.com/")!, rules: [exactRule])
        XCTAssertEqual(suppressed.level, .none, "Exact-host rule should suppress brand checks, got \(suppressed.signals)")
    }

    func testUserinfoDotPublicSuffixesAndObfuscatedIPs() {
        let guardEngine = PhishingGuard()

        // Userinfo with a dot -> danger
        for raw in [
            "https://microsoft.com@evil-site.dk/login",
            "https://lvc.dk@evil.example/login"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .danger, raw)
            XCTAssertTrue(result.signals.contains { $0.kind == .urlUserinfo && $0.severity == .danger }, raw)
        }

        // Public suffix rule catches lookalikes on ccTLD second-level suffixes
        for raw in [
            "https://micros0ft.org.nz/",
            "https://micros0ft.com.pt/",
            "https://paypa1.com.ru/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .danger, "Expected danger for \(raw), got \(result.signals)")
        }
        XCTAssertLessThan(guardEngine.evaluate(url: URL(string: "https://www.google.co.uk/")!).level, .danger)

        // Octal, shorthand, and hex IPv4 literals are detected as raw IP hosts
        for raw in [
            "http://0177.0.0.1/",
            "https://198.51.100/",
            "http://127.1/",
            "http://0x7f.0.0.1/"
        ] {
            let url = URL(string: raw)!
            XCTAssertTrue(PhishingGuard.isIPAddress(url.host ?? ""), raw)
            let result = guardEngine.evaluate(url: url)
            XCTAssertEqual(result.level, .warn, "Expected warn for \(raw), got \(result.signals)")
            XCTAssertTrue(result.signals.contains { $0.kind == .rawIPHost }, raw)
        }
    }

    func testRedirectTargetImpersonationAndOAuthNoiseReduction() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore(knownDomains: ["slack.com", "slack-redir.net", "twitter.com"])
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        // Lookalike redirect target => danger even on Google/Microsoft hosts & OAuth params
        for raw in [
            "https://www.google.com/url?q=https://paypa1.com/login",
            "https://login.microsoftonline.com/common/oauth2/authorize?redirect_uri=https%3A%2F%2Fmicros0ft-login.com",
            "https://unseen-site.example/go?next=%2F%2Fpaypa1.com%2Flogin",
            "https://unseen-site.example/go?goto=paypa1.com/login"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!, seenStore: store)
            XCTAssertEqual(result.level, .danger, "Expected danger for redirect \(raw), got \(result.signals)")
        }

        // Normal OAuth flows, share links, and known slack-redir.net stay clean (no amber)
        for raw in [
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb",
            "https://github.com/login/oauth/authorize?redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb",
            "https://broker.mitid.dk/auth?RelayState=https%3A%2F%2Fbank.example.dk",
            "https://login.nemlog-in.dk/logout?post_logout_redirect_uri=https%3A%2F%2Fapp.example.dk",
            "https://slack.com/oauth/v2/authorize?redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb",
            "https://www.linkedin.com/sharing/share-offsite/?url=https%3A%2F%2Fexample.com%2Fpost",
            "https://twitter.com/intent/tweet?url=https%3A%2F%2Fexample.com%2Fpost",
            "https://slack-redir.net/link?url=https%3A%2F%2Fexample.com%2Fdocs"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!, seenStore: store)
            XCTAssertEqual(result.level, .none, "Expected clean for \(raw), got \(result.signals)")
        }
    }

    func testFalsePositiveFixesForTLDsSubstringsEditDistancePathsLocalHostsAndLures() throws {
        let (dir, defaults, suite, _, store) = try makeIsolatedStore(knownDomains: ["trustpilot.com"])
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let guardEngine = PhishingGuard()

        // Item 11: Same brand on non-risky TLD without homoglyph => warn at most; official siblings clean
        for raw in [
            "https://github.blog/",
            "https://shopify.dev/",
            "https://apple.news/",
            "https://apple.co/",
            "https://www.google.de/",
            "https://www.google.co.uk/",
            "https://www.visa.co.uk/",
            "https://www.microsoft.dk/",
            "https://www.flysas.dk/",
            "https://www.eboks.com/",
            "https://www.nets.dk/",
            "https://microsoft365.com/",
            "https://mitid-erhverv.dk/",
            "https://githubstatus.com/",
            "https://protonvpn.com/",
            "https://cloudflareaccess.com/",
            "https://googletagmanager.com/",
            "https://googleadservices.com/",
            "https://withgoogle.com/",
            "https://google.dev/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertLessThan(result.level, .danger, "Expected < danger for \(raw), got \(result.signals)")
        }

        // Item 12: Danish dictionary words and substring-brand severity rules
        for raw in ["https://sundhedsstyrelsen.dk/", "https://minlaegeapp.dk/"] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertLessThanOrEqual(result.level, .info, "Expected <= info for \(raw), got \(result.signals)")
        }
        XCTAssertEqual(guardEngine.evaluate(url: URL(string: "https://paypalcenter.com/")!).level, .warn)
        XCTAssertEqual(guardEngine.evaluate(url: URL(string: "https://paypal-secure.com/")!).level, .danger)
        XCTAssertEqual(guardEngine.evaluate(url: URL(string: "https://paypalcenter.com/login")!).level, .danger)
        XCTAssertEqual(guardEngine.evaluate(url: URL(string: "https://paypalcenter.xyz/")!).level, .danger)

        // Item 13: Tightened edit distance eliminates false positives while keeping lookalikes danger
        for raw in [
            "https://burger.com/",
            "https://burger.dk/",
            "https://border.com/",
            "https://nordex.com/",
            "https://norden.org/",
            "https://flysaa.com/",
            "https://lumiform.com/",
            "https://photon.com/",
            "https://paypay.ne.jp/",
            "https://officer.com/",
            "https://pcloud.com/",
            "https://cloud.io/",
            "https://www.ebooks.com/",
            "https://linkin.bio/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertLessThanOrEqual(result.level, .info, "Expected <= info for \(raw), got \(result.signals)")
        }
        for raw in [
            "https://paypa1.com/",
            "https://g00gle.com/",
            "https://micros0ft.com/",
            "https://b0rger.dk/",
            "https://1vc.dk/",
            "https://joejucie.com/",
            "https://danskebnk.dk/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertEqual(result.level, .danger, "Expected danger for \(raw), got \(result.signals)")
        }

        // Item 14: Path-only brands <= warn, skipped on seen domains, and skip 4-letter brands (visa, nets)
        for raw in [
            "https://trustpilot.com/review/paypal.com",
            "https://web.archive.org/web/2024/https://github.com/",
            "https://stackoverflow.com/questions/123/google-login-not-working",
            "https://notion.so/joejuice/Payroll-process-abc123",
            "https://theverge.com/2026/1/1/microsoft-account-security-breach",
            "https://um.dk/en/travel-and-residence/visa",
            "https://nba.com/nets/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertLessThanOrEqual(result.level, .warn, "Expected <= warn for \(raw), got \(result.signals)")
        }
        // Seen domain skips path-only brand completely
        XCTAssertEqual(guardEngine.evaluate(url: URL(string: "https://trustpilot.com/review/paypal.com")!, seenStore: store).level, .none)
        // 4-letter brands visa/nets do not emit brandInOtherDomain in path
        XCTAssertFalse(guardEngine.evaluate(url: URL(string: "https://um.dk/en/travel-and-residence/visa")!).signals.contains { $0.kind == .brandInOtherDomain })
        XCTAssertFalse(guardEngine.evaluate(url: URL(string: "https://nba.com/nets/")!).signals.contains { $0.kind == .brandInOtherDomain })

        // Item 16: Local and private hosts return clean
        for raw in [
            "http://127.0.0.1:8080/",
            "http://127.42.0.1/login",
            "http://0.0.0.0:3000/",
            "http://10.0.0.5/account",
            "http://172.16.0.1/",
            "http://172.31.255.10/",
            "http://192.168.1.1/login",
            "http://printer.local/admin",
            "http://router.lan/",
            "http://wiki.internal/login",
            "http://nas.home.arpa/"
        ] {
            XCTAssertEqual(guardEngine.evaluate(url: URL(string: raw)!).level, .none, raw)
        }

        // Item 17: Whole-token lure matching without bare "lon"
        for raw in [
            "https://accounting.example.org/",
            "https://blog.example.org/cybersecurity",
            "https://api-lon.example.org/"
        ] {
            let result = guardEngine.evaluate(url: URL(string: raw)!)
            XCTAssertFalse(result.signals.contains { $0.kind == .credentialLureOnNewDomain }, "Unexpected lure on \(raw): \(result.signals)")
        }

        // Added protected domain: sebkort.com + aliases
        for raw in ["https://sebkort.com/", "https://sebkort.dk/", "https://sebkort.se/", "https://eurocard.dk/"] {
            XCTAssertEqual(guardEngine.evaluate(url: URL(string: raw)!).level, .none, raw)
        }
        for raw in ["https://sebk0rt.dk/", "https://sebkort-login.xyz/", "https://eur0card.dk/"] {
            XCTAssertEqual(guardEngine.evaluate(url: URL(string: raw)!).level, .danger, raw)
        }
    }

    @MainActor
    func testNonExactHostRulesPauseOnWarnWhileExactHostRulesAutoRouteOnWarn() throws {
        let (dir, defaults, suite, guardSettings, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let ruleStore = RoutingRuleStore(defaults: defaults)
        try ruleStore.save([
            RoutingRule(host: "exact-warn.example", profileID: "safari:safari"),
            RoutingRule(host: "broad-warn.example", profileID: "safari:safari", matchKind: .urlDomain)
        ])

        var opened: [URL] = []
        var chooserFallbacks: [(URL, [String])] = []
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: store,
            profileProvider: { ([safari], []) },
            browserOpener: { url, _, done in
                opened.append(url)
                done(.success(()))
            },
            fallbackObserver: { url, issues in
                chooserFallbacks.append((url, issues))
            }
        )

        // Plain HTTP is .warn -> exact-host rule still auto-routes
        let exactHTTP = URL(string: "http://exact-warn.example/page")!
        app.application(NSApplication.shared, open: [exactHTTP])
        XCTAssertEqual(opened, [exactHTTP])
        XCTAssertTrue(chooserFallbacks.isEmpty)

        // Plain HTTP is .warn -> urlDomain rule pauses auto-routing
        let broadHTTP = URL(string: "http://other.example/ref?d=broad-warn.example")!
        app.application(NSApplication.shared, open: [broadHTTP])
        XCTAssertEqual(opened, [exactHTTP])
        XCTAssertEqual(chooserFallbacks.count, 1)
        XCTAssertEqual(chooserFallbacks[0].0, broadHTTP)
    }

    @MainActor
    func testDangerUIRegressionsRepeatClickFailedLaunchSuggestionClampAndSettingsReeval() throws {
        let destinations: [ChooserDestination] = [
            .browser(BrowserProfile(browser: .edge, directory: "Default", name: "Personal")),
            .browser(BrowserProfile(browser: .chrome, directory: "Default", name: "Work"))
        ]
        let dangerURL = URL(string: "https://micros0ft-security.com/account/verify?id=abc")!
        let assessment = PhishingGuard().evaluate(url: dangerURL)
        XCTAssertEqual(assessment.level, .danger)

        var chosen: [ChooserDestination] = []
        let controller = ChooserWindowController(
            url: dangerURL,
            destinations: destinations,
            issues: [],
            suggestedProfileID: "chrome:Default",
            guardAssessment: assessment,
            choose: { _, dest in chosen.append(dest) },
            closed: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        let chooserView = try XCTUnwrap(window.contentViewController as? ChooserView)
        window.contentView?.layoutSubtreeIfNeeded()
        let views = allSubviews(of: try XCTUnwrap(window.contentView))
        let labels = views.compactMap { $0 as? NSTextField }
        let confirmLabel = try XCTUnwrap(labels.first { $0.identifier?.rawValue == "header-guard-confirm" })

        // Item 22: No "suggested" badge shown in danger mode
        XCTAssertNil(labels.first { $0.identifier?.rawValue == "suggested" }, "Suggested badge must not appear in danger mode")

        // Item 20: Key repeat does NOT arm or confirm in danger mode
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1", isARepeat: true))
        XCTAssertTrue(chosen.isEmpty)
        XCTAssertTrue(confirmLabel.isHidden)

        // First non-repeat press arms; repeat press does NOT confirm
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1", isARepeat: false))
        XCTAssertFalse(confirmLabel.isHidden)
        XCTAssertTrue(chooserView.handleKeyDown(keyCode: 18, characters: "1", isARepeat: true))
        XCTAssertTrue(chosen.isEmpty, "Key repeat must never confirm danger launch")

        // Item 24: Late RDAP warn signal while already danger preserves armed confirm
        controller.appendGuardSignals([
            PhishingSignal(kind: .newlyRegisteredDomain, severity: .warn, reason: "Domain registered 2 days ago")
        ])
        XCTAssertFalse(confirmLabel.isHidden, "Late signal on already-danger chooser must preserve armed confirm")

        // Item 21: finishLaunch / present clears armed confirm and hides confirm label
        controller.finishLaunch()
        XCTAssertTrue(confirmLabel.isHidden)

        // Item 20: Mouse click arms on first click, opens on second click on same row
        chooserView.handleRowClick(at: 1)
        XCTAssertTrue(chosen.isEmpty)
        XCTAssertFalse(confirmLabel.isHidden)
        XCTAssertEqual(confirmLabel.stringValue, "click again to open anyway")

        chooserView.handleRowClick(at: 0)
        XCTAssertTrue(chosen.isEmpty, "Clicking a different row must switch arm target, not open")

        chooserView.handleRowClick(at: 0)
        XCTAssertEqual(chosen, [destinations[0]])
        XCTAssertTrue(confirmLabel.isHidden)

        // Item 23: Growing header near bottom of screen clamps frame within visibleFrame
        let visible = NSRect(x: 0, y: 40, width: 1440, height: 860)
        let nearBottom = NSRect(x: 100, y: 52, width: 380, height: 220)
        let grown = ChooserPlacement.resizedFrame(from: nearBottom, to: NSSize(width: 380, height: 280), in: visible)
        XCTAssertGreaterThanOrEqual(grown.minY, visible.minY + 12)
        XCTAssertLessThanOrEqual(grown.maxY, visible.maxY - 12)

        // Item 24: Re-evaluating active chooser after disabling phishing guard in Settings clears danger UI
        let (dir, defaults, suite, guardSettings, store) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let ruleStore = RoutingRuleStore(defaults: defaults)
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        let app = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: store,
            profileProvider: { ([safari], []) },
            browserOpener: { _, _, done in done(.success(())) }
        )
        app.application(NSApplication.shared, open: [dangerURL])
        let activeChooser = try XCTUnwrap(app.chooserController)
        let activeViews = allSubviews(of: try XCTUnwrap(activeChooser.window?.contentView))
        XCTAssertEqual(activeViews.first { $0.identifier?.rawValue == "header-guard-banner" }?.isHidden, false)

        guardSettings.isEnabled = false
        app.reevaluateActiveChooserAfterSettings()
        let updatedViews = allSubviews(of: try XCTUnwrap(activeChooser.window?.contentView))
        XCTAssertEqual(updatedViews.first { $0.identifier?.rawValue == "header-guard-banner" }?.isHidden, true)
        activeChooser.dismiss()
    }

    // MARK: - Opt-in Offscreen PNG Renderer for Visual Verification

    @MainActor
    func testRenderGuardVerificationPNGsIfRequested() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BROWSER_CHOOSER_RENDER_GUARD_PNGS"] == "1",
            "Set BROWSER_CHOOSER_RENDER_GUARD_PNGS=1 to render guard verification PNGs"
        )

        let (dir, defaults, suite, _, emptyStore) = try makeIsolatedStore()
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        let destinations: [ChooserDestination] = [
            .browser(BrowserProfile(browser: .edge, directory: "Default", name: "Personal")),
            .browser(BrowserProfile(browser: .chrome, directory: "Default", name: "Work")),
            .browser(BrowserProfile(browser: .chrome, directory: "Profile 2", name: "Client")),
            .browser(BrowserProfile(browser: .safari, directory: nil, name: "Safari"))
        ]
        let guardEngine = PhishingGuard()

        let outlookSource = SourceApp(
            name: "Outlook",
            bundleIdentifier: nil,
            bundleURL: FileManager.default.fileExists(atPath: "/Applications/Microsoft Outlook.app")
                ? URL(fileURLWithPath: "/Applications/Microsoft Outlook.app")
                : nil
        )
        let teamsSource = SourceApp(
            name: "Microsoft Teams",
            bundleIdentifier: nil,
            bundleURL: FileManager.default.fileExists(atPath: "/Applications/Microsoft Teams.app")
                ? URL(fileURLWithPath: "/Applications/Microsoft Teams.app")
                : nil
        )

        let scenarios: [(url: URL, source: SourceApp?, outputPath: String)] = [
            (
                URL(string: "https://micros0ft-security.com/account/verify?id=abc")!,
                outlookSource,
                "/private/tmp/browser-chooser-guard-a.png"
            ),
            (
                teamsSafeLink("https://bit.ly/3xYz"),
                teamsSource,
                "/private/tmp/browser-chooser-guard-b.png"
            ),
            (
                URL(string: "https://github.com/flexchar")!,
                nil,
                "/private/tmp/browser-chooser-guard-c.png"
            )
        ]

        for scenario in scenarios {
            let assessment = guardEngine.evaluate(url: scenario.url, seenStore: emptyStore)
            let controller = ChooserWindowController(
                url: scenario.url,
                destinations: destinations,
                issues: [],
                sourceApp: scenario.source,
                guardAssessment: assessment,
                choose: { _, _ in },
                closed: { _ in }
            )
            let window = try XCTUnwrap(controller.window)
            let contentView = try XCTUnwrap(window.contentView)
            contentView.layoutSubtreeIfNeeded()
            let size = contentView.bounds.size
            let scale: CGFloat = 2.0
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(ceil(size.width * scale)),
                pixelsHigh: Int(ceil(size.height * scale)),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            rep.size = size
            contentView.cacheDisplay(in: contentView.bounds, to: rep)
            let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try pngData.write(to: URL(fileURLWithPath: scenario.outputPath), options: .atomic)
            controller.dismiss()
        }

        if let showcaseDir = ProcessInfo.processInfo.environment["BROWSER_CHOOSER_SHOWCASE_DIR"] {
            let showcaseDestinations: [ChooserDestination] = [
                .browser(BrowserProfile(browser: .edge, directory: "Default", name: "Personal")),
                .browser(BrowserProfile(browser: .chrome, directory: "Default", name: "Work")),
                .browser(BrowserProfile(browser: .chrome, directory: "Profile 3", name: "Consulting")),
                .browser(BrowserProfile(browser: .chrome, directory: "Profile 6", name: "Client")),
                .browser(BrowserProfile(browser: .safari, directory: nil, name: "Safari"))
            ]
            let everyday = ChooserWindowController(
                url: URL(string: "https://example.com/docs")!,
                destinations: showcaseDestinations,
                issues: [],
                guardAssessment: .clean,
                choose: { _, _ in },
                closed: { _ in }
            )
            try writeChooserPNG(everyday, to: showcaseDir + "/chooser.png")
            everyday.dismiss()

            let phishURL = URL(string: "https://micros0ft-security.com/account/verify")!
            let phish = ChooserWindowController(
                url: phishURL,
                destinations: showcaseDestinations,
                issues: [],
                sourceApp: outlookSource,
                guardAssessment: guardEngine.evaluate(url: phishURL, seenStore: emptyStore),
                choose: { _, _ in },
                closed: { _ in }
            )
            try writeChooserPNG(phish, to: showcaseDir + "/phishing.png")
            phish.dismiss()
        }
    }

    @MainActor
    private func writeChooserPNG(_ controller: ChooserWindowController, to path: String) throws {
        let window = try XCTUnwrap(controller.window)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()
        let size = contentView.bounds.size
        let scale: CGFloat = 2.0
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(size.width * scale)),
            pixelsHigh: Int(ceil(size.height * scale)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = size
        contentView.cacheDisplay(in: contentView.bounds, to: rep)
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }
}

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ date: Date) {
        self.storage = date
    }

    var value: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
