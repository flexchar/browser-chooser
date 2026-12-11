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
            "https://evil.example/paypal/login",
            "https://evil.example/microsoft.com/verify",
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

        let userinfo = guardEngine.evaluate(url: URL(string: "https://microsoft.com@example.com/page")!, seenStore: store)
        XCTAssertEqual(userinfo.level, .warn)
        XCTAssertTrue(userinfo.signals.contains { $0.kind == .urlUserinfo })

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

        // Open redirect on non-Microsoft host -> warn
        let openRedirect = guardEngine.evaluate(
            url: URL(string: "https://example.com/click?next=https%3A%2F%2Fother.example.org%2Flanding")!,
            seenStore: store
        )
        XCTAssertEqual(openRedirect.level, .warn)
        XCTAssertTrue(openRedirect.signals.contains { $0.kind == .openRedirect })

        // Same-domain redirect on non-Microsoft host -> clean
        let sameDomainRedirect = guardEngine.evaluate(
            url: URL(string: "https://example.com/auth?next=https%3A%2F%2Fapp.example.com%2Fhome")!,
            seenStore: store
        )
        XCTAssertEqual(sameDomainRedirect.level, .none)

        // Microsoft host with external redirect_uri -> clean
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
            "https://unseen-dk.example/lon/januar",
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

        // First visit to github.com/flexchar -> info ("first visit")
        let firstVisit = guardEngine.evaluate(url: URL(string: "https://github.com/flexchar")!, seenStore: store)
        XCTAssertEqual(firstVisit.level, .info)
        XCTAssertEqual(firstVisit.infoChipText, "first visit")
        XCTAssertTrue(firstVisit.signals.contains { $0.kind == .firstVisit })

        // Routing rule treats domain as known
        let rule = RoutingRule(host: "docs.ruled.example", profileID: "safari:safari")
        let withRule = guardEngine.evaluate(url: URL(string: "https://app.ruled.example/page")!, rules: [rule], seenStore: store)
        XCTAssertEqual(withRule.level, .none)

        // Profile hint host (hover.com) or active hint treats domain as known
        let withHintHost = guardEngine.evaluate(url: URL(string: "https://www.hover.com/control_panel")!, seenStore: store)
        XCTAssertEqual(withHintHost.level, .none)

        let withActiveHint = guardEngine.evaluate(url: URL(string: "https://hinted.example/page")!, hasProfileHint: true, seenStore: store)
        XCTAssertEqual(withActiveHint.level, .none)

        // After recording github.com as seen -> clean
        store.record(registrableDomain: "github.com")
        let secondVisit = guardEngine.evaluate(url: URL(string: "https://github.com/flexchar")!, seenStore: store)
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
        let offResult = await checker.check(registrableDomain: "fresh-phish.example")
        XCTAssertNil(offResult)
        XCTAssertEqual(recorder.recordedURLs.count, 0, "RDAP must never be called when toggle is off")

        // 2. Toggle ON -> young domain (< 30 days) flagged, called with ONLY registrable domain
        settings.checkDomainAgeOnline = true
        recorder.responseJSON = #"{"events":[{"eventAction":"registration","eventDate":"2026-12-06T10:00:00Z"}]}"#
        let youngSignal = await checker.check(registrableDomain: "fresh-phish.example")
        XCTAssertEqual(recorder.recordedURLs.map(\.absoluteString), ["https://rdap.org/domain/fresh-phish.example"])
        XCTAssertEqual(youngSignal?.kind, .newlyRegisteredDomain)
        XCTAssertEqual(youngSignal?.severity, .warn)
        XCTAssertEqual(youngSignal?.reason, "Domain registered 5 days ago")

        // 3. Second call within 7 days hits disk cache (no second network call) and stores NO plaintext domain on disk
        let cachedSignal = await checker.check(registrableDomain: "fresh-phish.example")
        XCTAssertEqual(recorder.recordedURLs.count, 1, "Second lookup must hit 7-day cache")
        XCTAssertEqual(cachedSignal, youngSignal)

        let cacheContents = try String(contentsOf: cacheURL, encoding: .utf8)
        XCTAssertFalse(cacheContents.contains("fresh-phish"), "RDAP cache must not store plaintext domains on disk")

        // 4. Reloaded checker hits persisted disk cache
        let reloadedChecker = DomainAgeChecker(
            settings: settings,
            cacheURL: cacheURL,
            nowProvider: { fixedNow },
            fetcher: { url, _ in recorder.record(url) }
        )
        let persistedSignal = await reloadedChecker.check(registrableDomain: "fresh-phish.example")
        XCTAssertEqual(recorder.recordedURLs.count, 1)
        XCTAssertEqual(persistedSignal, youngSignal)

        // 5. Domain older than 30 days returns nil
        recorder.responseJSON = #"{"events":[{"eventAction":"registration","eventDate":"2020-01-15T08:00:00Z"}]}"#
        let oldSignal = await checker.check(registrableDomain: "established.example")
        XCTAssertNil(oldSignal)
        XCTAssertEqual(recorder.recordedURLs.count, 2)
        XCTAssertEqual(recorder.recordedURLs.last?.absoluteString, "https://rdap.org/domain/established.example")

        // 6. Rejects paths/queries/IPs — only accepts clean registrable domain
        XCTAssertNil(DomainAgeChecker.rdapURL(forRegistrableDomain: "example.com/secret?token=1"))
        XCTAssertNil(DomainAgeChecker.rdapURL(forRegistrableDomain: "203.0.113.10"))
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
        let url = URL(string: "https://github.com/flexchar")!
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
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }
}
