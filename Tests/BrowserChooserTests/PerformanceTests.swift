import AppKit
import Foundation
import XCTest
@testable import BrowserChooser

final class PerformanceCorrectnessTests: XCTestCase {
    func testProfileCacheHitsOnUnchangedFileAndInvalidatesOnAtomicReplace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stateURL = dir.appendingPathComponent("Local State")
        let cache = ProfileCache()

        // Missing file must not be negatively cached.
        let missing1 = cache.inspect(.chrome, localStateURL: stateURL)
        XCTAssertFalse(missing1.cacheHit)
        XCTAssertNotNil(missing1.result.issue)
        let missing2 = cache.inspect(.chrome, localStateURL: stateURL)
        XCTAssertFalse(missing2.cacheHit)
        XCTAssertNotNil(missing2.result.issue)

        // First read after file creation populates cache; second hits cache.
        let v1 = #"{"profile":{"info_cache":{"Default":{"name":"Profile A"}}}}"#
        try Data(v1.utf8).write(to: stateURL, options: .atomic)
        let hit1 = cache.inspect(.chrome, localStateURL: stateURL)
        XCTAssertFalse(hit1.cacheHit)
        XCTAssertNil(hit1.result.issue)
        XCTAssertEqual(hit1.result.profiles.map(\.name), ["Profile A"])

        let hit2 = cache.inspect(.chrome, localStateURL: stateURL)
        XCTAssertTrue(hit2.cacheHit)
        XCTAssertEqual(hit2.result.profiles.map(\.name), ["Profile A"])

        // Atomic rewrite changes inode/mtime/size and invalidates cache.
        let v2 = #"{"profile":{"info_cache":{"Default":{"name":"Profile B Updated"}}}}"#
        try Data(v2.utf8).write(to: stateURL, options: .atomic)
        let hit3 = cache.inspect(.chrome, localStateURL: stateURL)
        XCTAssertFalse(hit3.cacheHit)
        XCTAssertEqual(hit3.result.profiles.map(\.name), ["Profile B Updated"])

        let hit4 = cache.inspect(.chrome, localStateURL: stateURL)
        XCTAssertTrue(hit4.cacheHit)
    }

    func testRoutingRuleStoreCacheInvalidatesOnExternalDefaultsWrite() throws {
        let suite = "test.browserchooser.perf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = RoutingRuleStore(defaults: defaults)
        let initial = [RoutingRule(host: "first.example.com", profileID: "safari:safari")]
        try store.save(initial)
        XCTAssertEqual(store.load(), initial)
        XCTAssertEqual(store.load(), initial)

        // Simulate external CLI / defaults import mutation.
        let external = [
            RoutingRule(host: "first.example.com", profileID: "safari:safari"),
            RoutingRule(host: "second.example.com", profileID: "chrome:Default", matchKind: .urlDomain)
        ]
        defaults.set(try JSONEncoder().encode(external), forKey: "routingRules.v1")
        XCTAssertEqual(store.load(), external)

        defaults.removeObject(forKey: "routingRules.v1")
        XCTAssertTrue(store.load().isEmpty)
    }

    func testPrecompiledDomainRegexMatchesIdenticallyAndHandlesPercentEncoding() {
        let domainRule = RoutingRule(host: "personal.example.com", profileID: "edge:Default", matchKind: .urlDomain)
        let textRule = RoutingRule(host: "fallbacktoken", profileID: "safari:safari", matchKind: .urlText)
        let rules = [domainRule, textRule]

        for raw in [
            "https://personal.example.com/",
            "https://sub.personal.example.com/path",
            "https://example.org/?user=a%40personal.example.com",
            "https://example.org/?next=https%3A%2F%2FPERSONAL.EXAMPLE.COM%2F"
        ] {
            XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: raw)!, in: rules), domainRule, raw)
            // Repeat call hits cached NSRegularExpression.
            XCTAssertEqual(RuleRouting.matchingRule(for: URL(string: raw)!, in: rules), domainRule, raw)
        }

        for spoof in [
            "https://notpersonal.example.com/",
            "https://personal.example.com.evil.test/",
            "https://personal.example.com-evil.test/",
            "https://example.org/?domain=personal.example.com%C3%A9",
            "https://example.org/?domain=personal.example.com%E3%80%82evil.test",
            "https://example.org/?domain=personal.example.com%EF%BC%8Eevil.test",
            "https://example.org/?domain=personal.example.com%EF%BD%A1evil.test"
        ] {
            XCTAssertNil(RuleRouting.matchingRule(for: URL(string: spoof)!, in: rules), spoof)
        }

        // Invalid UTF-8 percent-encoding skips .urlDomain (removingPercentEncoding == nil) but allows .urlText fallback.
        let invalidPercent = URL(string: "https://example.org/fallbacktoken/%FF?q=personal.example.com")!
        XCTAssertEqual(RuleRouting.matchingRule(for: invalidPercent, in: rules), textRule)
    }

    @MainActor
    func testReusableChooserPanelUpdatesInPlaceResetsSelectionAndScrollAndPreservesLayout() throws {
        let makeDestinations: (Int) -> [ChooserDestination] = { count in
            (1...count).map {
                .browser(BrowserProfile(browser: .chrome, directory: "Profile \($0)", name: "Test \($0)"))
            }
        }

        let controller = ChooserWindowController(prewarmedDestinations: makeDestinations(7))
        XCTAssertFalse(controller.shouldCloseOnResignKey)
        let prewarmID = controller.requestID
        let window = try XCTUnwrap(controller.window)
        let scroll = try XCTUnwrap(window.contentViewController?.view.subviews.compactMap { $0 as? NSScrollView }.first)

        var closedCount = 0
        controller.configure(
            url: URL(string: "https://one.example.com")!,
            destinations: makeDestinations(7),
            issues: [],
            choose: { _, _ in },
            closed: { _ in closedCount += 1 }
        )
        XCTAssertNotEqual(controller.requestID, prewarmID)
        XCTAssertTrue(controller.shouldCloseOnResignKey)
        let sevenRowHeight = window.contentLayoutRect.height
        XCTAssertEqual(window.contentLayoutRect.width, ChooserView.width)
        XCTAssertGreaterThan(sevenRowHeight, 265)
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        let rows7 = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews)
        XCTAssertEqual(rows7.count, 7)

        // Grow to 10 rows and scroll down offscreen.
        controller.configure(
            url: URL(string: "https://two.example.com")!,
            destinations: makeDestinations(10),
            issues: ["Sample warning"],
            choose: { _, _ in },
            closed: { _ in closedCount += 1 }
        )
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(window.contentLayoutRect.height, sevenRowHeight)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 64))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)

        // Reconfigure with same 10 rows -> must reset scroll to top.
        controller.configure(
            url: URL(string: "https://three.example.com")!,
            destinations: makeDestinations(10),
            issues: [],
            choose: { _, _ in },
            closed: { _ in closedCount += 1 }
        )
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 0.5)
        let rows10 = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews)
        XCTAssertEqual(rows10.count, 10)

        // Shrink to 3 rows -> height shrinks by 4 * rowHeight and extra rows return to pool.
        controller.configure(
            url: URL(string: "https://four.example.com")!,
            destinations: makeDestinations(3),
            issues: [],
            choose: { _, _ in },
            closed: { _ in closedCount += 1 }
        )
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentLayoutRect.width, ChooserView.width)
        XCTAssertEqual(window.contentLayoutRect.height, sevenRowHeight - 4 * ChooserView.rowHeight, accuracy: 0.5)
        let rows3 = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(rows3.count, 3)

        // Grow back to 7 rows from pool and verify column alignment stays intact.
        controller.configure(
            url: URL(string: "https://five.example.com")!,
            destinations: makeDestinations(7),
            issues: [],
            choose: { _, _ in },
            closed: { _ in closedCount += 1 }
        )
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.documentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: ChooserView.width, height: sevenRowHeight))
        let grownRows = try XCTUnwrap((scroll.documentView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton })
        XCTAssertEqual(grownRows.count, 7)
        let browsers = try grownRows.map { row in
            try XCTUnwrap(row.subviews.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "browser" })
        }
        XCTAssertEqual(Set(browsers.map { $0.frame.minX }).count, 1)

        // Dismiss is idempotent and notifies closed once.
        controller.dismiss()
        controller.dismiss()
        XCTAssertEqual(closedCount, 1)
        XCTAssertFalse(controller.shouldCloseOnResignKey)
    }

    func testPerfTimerIsSilentWhenDisabledAndNeverLogsURLsOrProfileNames() {
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String] = []
            func append(_ line: String) {
                lock.lock()
                storage.append(line)
                lock.unlock()
            }
            var lines: [String] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let disabledCollector = LineCollector()
        let disabledTimer = PerfTimer(enabled: false, sink: { disabledCollector.append($0) })
        disabledTimer.recordOpen(mode: .chooser, profilesMs: 1, rulesMs: 1, destMs: 1, uiMs: 1, showMs: 1, totalMs: 5, rows: 7, profileCache: .hit, panelReuse: .hit)
        disabledTimer.recordLaunch(target: .chromiumRunning, orderOutMs: 0.1, dispatchMs: 0.2, activateMs: 0.3, completeMs: 10, totalMs: 10.6, status: 0)
        disabledTimer.recordCLI(command: .explainRoute, profilesMs: 1, rulesMs: 0.1, totalMs: 1.1)
        disabledTimer.recordWarmup(profilesMs: 1, rulesMs: 1, uiMs: 5, totalMs: 7, rows: 7)
        XCTAssertTrue(disabledCollector.lines.isEmpty)

        let enabledCollector = LineCollector()
        let enabledTimer = PerfTimer(enabled: true, sink: { enabledCollector.append($0) })
        enabledTimer.recordOpen(mode: .chooser, profilesMs: 0.123, rulesMs: 0.045, destMs: 0.012, uiMs: 0.050, showMs: 0.800, totalMs: 1.030, rows: 11, profileCache: .hit, panelReuse: .hit, sourceApp: "Outlook")
        enabledTimer.recordLaunch(target: .safariWorkspace, orderOutMs: 0.050, dispatchMs: 0.200, activateMs: 0.040, completeMs: 5.000, totalMs: 5.290, status: 0)
        enabledTimer.recordCLI(command: .explainRoute, profilesMs: 0.200, rulesMs: 0.050, totalMs: 0.300)
        enabledTimer.recordWarmup(profilesMs: 0.200, rulesMs: 0.100, uiMs: 12.000, totalMs: 12.300, rows: 11)

        let lines = enabledCollector.lines
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].contains("path=open mode=chooser"))
        XCTAssertTrue(lines[0].contains("source_app=\"Outlook\""))
        XCTAssertTrue(lines[1].contains("path=launch target=safari_workspace"))
        XCTAssertTrue(lines[2].contains("path=cli command=explain_route"))
        XCTAssertTrue(lines[3].contains("path=warmup"))
        for line in lines {
            XCTAssertTrue(line.hasPrefix("[browser-chooser timing] "))
            XCTAssertFalse(line.contains("http"))
            XCTAssertFalse(line.contains("secret.example.com"))
            XCTAssertFalse(line.contains("PrivateProfile"))
        }
    }

    @MainActor
    func testAppAssetCachePrerenders20ptIcon() throws {
        AppAssetCache.shared.reset()
        let first = try XCTUnwrap(AppAssetCache.shared.icon(forBundleIdentifier: "com.apple.Safari"))
        let second = try XCTUnwrap(AppAssetCache.shared.icon(forBundleIdentifier: "com.apple.Safari"))
        XCTAssertEqual(first.size, NSSize(width: 20, height: 20))
        XCTAssertTrue(first.representations.contains { $0 is NSBitmapImageRep })
        XCTAssertTrue(first === second)

        let mailURL = try XCTUnwrap(AppAssetCache.shared.appURL(forBundleIdentifier: MailtoConfiguration.appleMailBundleID))
        let mailByBundle = try XCTUnwrap(AppAssetCache.shared.icon(forBundleIdentifier: MailtoConfiguration.appleMailBundleID))
        let mailByPath = try XCTUnwrap(AppAssetCache.shared.icon(forAppPath: mailURL.path))
        XCTAssertEqual(mailByBundle.size, NSSize(width: 20, height: 20))
        XCTAssertTrue(mailByBundle.representations.contains { $0 is NSBitmapImageRep })
        XCTAssertTrue(mailByBundle === mailByPath)

        let sourceApp = SourceApp(name: "Mail", bundleIdentifier: MailtoConfiguration.appleMailBundleID, bundleURL: mailURL)
        let smallFirst = try XCTUnwrap(AppAssetCache.shared.icon(for: sourceApp, pointSize: 14))
        let smallSecond = try XCTUnwrap(AppAssetCache.shared.icon(for: sourceApp, pointSize: 14))
        XCTAssertEqual(smallFirst.size, NSSize(width: 14, height: 14))
        XCTAssertTrue(smallFirst.representations.contains { $0 is NSBitmapImageRep })
        XCTAssertTrue(smallFirst === smallSecond)
    }
}

final class PerformanceBenchmarks: XCTestCase {
    private struct Stats {
        let cold: Double
        let min: Double
        let median: Double
        let p95: Double
        let max: Double
    }

    private func measureStats(iterations: Int = 30, prepare: () -> Void = {}, _ body: () -> Void) -> Stats {
        prepare()
        let tColdStart = DispatchTime.now().uptimeNanoseconds
        body()
        let cold = Double(DispatchTime.now().uptimeNanoseconds - tColdStart) / 1_000_000.0

        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            prepare()
            let t0 = DispatchTime.now().uptimeNanoseconds
            body()
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            samples.append(elapsed)
        }
        samples.sort()
        let median = samples[samples.count / 2]
        let p95Index = Swift.min(samples.count - 1, Int(Double(samples.count - 1) * 0.95))
        return Stats(cold: cold, min: samples.first ?? 0, median: median, p95: samples[p95Index], max: samples.last ?? 0)
    }

    private func syntheticLocalStateData(approximateBytes: Int) throws -> Data {
        var infoCache: [String: [String: String]] = [:]
        for i in 0..<10 {
            let dir = i == 0 ? "Default" : "Profile \(i)"
            infoCache[dir] = ["name": "Synthetic Profile \(i)"]
        }
        var root: [String: Any] = ["profile": ["info_cache": infoCache]]
        var data = try JSONSerialization.data(withJSONObject: root)
        if data.count < approximateBytes {
            let padCount = approximateBytes - data.count
            root["browser"] = ["synthetic_padding": String(repeating: "x", count: padCount)]
            data = try JSONSerialization.data(withJSONObject: root)
        }
        return data
    }

    @MainActor
    func testHeadlessBenchmarks() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BROWSER_CHOOSER_BENCH"] == "1",
            "Set BROWSER_CHOOSER_BENCH=1 to run headless micro-benchmarks"
        )

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var rows: [(name: String, before: Stats, after: Stats)] = []

        // 1. Local State profile discovery vs stat()-backed ProfileCache (20 KB / 100 KB / 500 KB)
        for kb in [20, 100, 500] {
            let fileURL = tempDir.appendingPathComponent("LocalState-\(kb)k")
            try syntheticLocalStateData(approximateBytes: kb * 1024).write(to: fileURL)
            let discovery = ProfileDiscovery()
            let cache = ProfileCache(discovery: discovery)

            let before = measureStats {
                _ = discovery.inspect(.chrome, localStateURL: fileURL)
            }
            _ = cache.inspect(.chrome, localStateURL: fileURL)
            let after = measureStats {
                _ = cache.inspect(.chrome, localStateURL: fileURL)
            }
            rows.append(("Local State \(kb)KB inspect vs ProfileCache", before, after))
        }

        // 2. RoutingRuleStore.load() + RuleRouting.matchingRule (10 & 50 mixed rules, no-match URL)
        let noMatchURL = URL(string: "https://unmatched.example.org/workspace/items/42?ref=internal")!
        for count in [10, 50] {
            let suite = "bench.browserchooser.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = RoutingRuleStore(defaults: defaults)
            var rules: [RoutingRule] = []
            for i in 0..<count {
                switch i % 3 {
                case 0:
                    rules.append(RoutingRule(host: "host-\(i).example.com", profileID: "chrome:Default"))
                case 1:
                    rules.append(RoutingRule(host: "domain-\(i).example.org", profileID: "edge:Default", matchKind: .urlDomain))
                default:
                    rules.append(RoutingRule(host: "token-\(i)", profileID: "safari:safari", matchKind: .urlText))
                }
            }
            try store.save(rules)

            // Uncached baseline: decode rules on every call + uncompiled domain regexes.
            let domainRules = rules.filter { $0.kind == .urlDomain }
            let before = measureStats(prepare: { store.invalidateCache() }) {
                let loaded = store.load()
                if let hostMatch = loaded.first(where: { $0.kind == .host && $0.host == "unmatched.example.org" }) {
                    _ = hostMatch
                } else {
                    for dr in domainRules {
                        let escaped = NSRegularExpression.escapedPattern(for: dr.host)
                        let pattern = "(?<![\\p{L}\\p{N}\\p{M}_-])" + escaped + "(?![\\p{L}\\p{N}\\p{M}_.。．｡-])"
                        _ = noMatchURL.absoluteString.removingPercentEncoding?.lowercased().range(of: pattern, options: .regularExpression)
                    }
                }
            }

            // Cached store + precompiled regexes.
            _ = store.load()
            _ = RuleRouting.matchingRule(for: noMatchURL, in: rules)
            let after = measureStats {
                let loaded = store.load()
                _ = RuleRouting.matchingRule(for: noMatchURL, in: loaded)
            }
            rows.append(("Rules load+match (\(count) mixed, no-match)", before, after))
        }

        // 3. AppAssetCache icon fetch + 20x20@2x rasterization vs cached pre-rendered icon (11 rows)
        AppAssetCache.shared.reset()
        let beforeIcons = measureStats {
            for _ in 0..<11 {
                if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
                    let img = NSWorkspace.shared.icon(forFile: appURL.path)
                    let rep = NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                    )!
                    rep.size = NSSize(width: 20, height: 20)
                    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    img.draw(in: NSRect(x: 0, y: 0, width: 20, height: 20), from: .zero, operation: .copy, fraction: 1.0)
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
        _ = AppAssetCache.shared.icon(forBundleIdentifier: "com.apple.Safari")
        let afterIcons = measureStats {
            for _ in 0..<11 {
                _ = AppAssetCache.shared.icon(forBundleIdentifier: "com.apple.Safari")
            }
        }
        rows.append(("Icon lookup+prerender x11 vs AppAssetCache", beforeIcons, afterIcons))

        // 4. ChooserWindowController offscreen alloc+layout vs reusable panel configure+layout (11 rows)
        let dest11 = (1...11).map { ChooserDestination.browser(BrowserProfile(browser: .chrome, directory: "Profile \($0)", name: "Synthetic \($0)")) }
        let dest12 = dest11 + [.browser(BrowserProfile(browser: .safari, directory: nil, name: "Safari"))]
        let benchURL1 = URL(string: "https://one.example.com")!
        let benchURL2 = URL(string: "https://two.example.com")!

        let beforeChooser = measureStats {
            let controller = ChooserWindowController(
                url: benchURL1,
                destinations: dest11,
                issues: [],
                choose: { _, _ in },
                closed: { _ in }
            )
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            controller.window?.close()
        }

        let reusableSame = ChooserWindowController(prewarmedDestinations: dest11)
        let afterChooserSame = measureStats {
            reusableSame.configure(
                url: benchURL2,
                destinations: dest11,
                issues: [],
                choose: { _, _ in },
                closed: { _ in }
            )
            reusableSame.window?.contentView?.layoutSubtreeIfNeeded()
            reusableSame.dismiss()
        }
        rows.append(("Chooser offscreen 11 rows (fresh vs reuse)", beforeChooser, afterChooserSame))

        let reusableSwitch = ChooserWindowController(prewarmedDestinations: dest11)
        var toggle = false
        let afterChooserSwitch = measureStats {
            toggle.toggle()
            reusableSwitch.configure(
                url: toggle ? benchURL1 : benchURL2,
                destinations: toggle ? dest12 : dest11,
                issues: [],
                choose: { _, _ in },
                closed: { _ in }
            )
            reusableSwitch.window?.contentView?.layoutSubtreeIfNeeded()
            reusableSwitch.dismiss()
        }
        rows.append(("Chooser offscreen 11<->12 resize (fresh vs reuse)", beforeChooser, afterChooserSwitch))

        // 5. PhishingGuard evaluation (fresh init+eval vs pre-warmed guard + salted SeenDomainStore)
        let guardSuite = "bench.browserchooser.guard.\(UUID().uuidString)"
        let guardDefaults = UserDefaults(suiteName: guardSuite)!
        defer { guardDefaults.removePersistentDomain(forName: guardSuite) }
        let guardSettings = PhishingGuardSettings(defaults: guardDefaults)
        let guardStore = SeenDomainStore(
            fileURL: tempDir.appendingPathComponent("bench-seen.json"),
            settings: guardSettings
        )
        guardStore.record(registrableDomain: "example.org")
        guardStore.warmUp()

        let typicalURL = URL(string: "https://docs.example.org/workspace/items/42?ref=internal")!
        let phishURL = URL(string: "https://micros0ft-security.com/account/verify?id=abc")!
        let prewarmedGuard = PhishingGuard()
        prewarmedGuard.warmUp()

        let beforeGuardTypical = measureStats {
            let fresh = PhishingGuard()
            _ = fresh.evaluate(url: typicalURL, seenStore: guardStore)
        }
        let afterGuardTypical = measureStats {
            _ = prewarmedGuard.evaluate(url: typicalURL, seenStore: guardStore)
        }
        rows.append(("PhishingGuard typical URL (fresh vs prewarmed)", beforeGuardTypical, afterGuardTypical))

        let beforeGuardPhish = measureStats {
            let fresh = PhishingGuard()
            _ = fresh.evaluate(url: phishURL, seenStore: guardStore)
        }
        let afterGuardPhish = measureStats {
            _ = prewarmedGuard.evaluate(url: phishURL, seenStore: guardStore)
        }
        rows.append(("PhishingGuard lookalike URL (fresh vs prewarmed)", beforeGuardPhish, afterGuardPhish))

        XCTAssertLessThan(afterGuardTypical.median, 0.3, "Prewarmed PhishingGuard median must be under 0.3 ms")

        print("\n=== Browser Chooser Headless Benchmarks (ms, N=30) ===")
        print("| Benchmark | Before Cold | Before Med | Before p95 | After Cold | After Med | After p95 | Speedup (Med) |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|")
        for row in rows {
            let speedup = row.after.median > 0 ? row.before.median / row.after.median : 0
            print(String(
                format: "| %@ | %.3f | %.3f | %.3f | %.3f | %.3f | %.3f | %.1fx |",
                row.name,
                row.before.cold, row.before.median, row.before.p95,
                row.after.cold, row.after.median, row.after.p95,
                speedup
            ))
        }
        print("")
    }
}
