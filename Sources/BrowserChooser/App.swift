import AppKit
import CoreServices
import Foundation

@main
struct BrowserChooserMain {
    @MainActor static func main() {
        let guardSettings = PhishingGuardSettings()
        let historySettings = HistorySettings()
        let ruleStore = RoutingRuleStore()
        let seenDomainStore = SeenDomainStore(settings: guardSettings)
        let smartPicksStore = SmartPicksStore(
            defaults: .standard,
            guardSettings: guardSettings,
            historySettings: historySettings
        )
        let linkHistoryStore = LinkHistoryStore(settings: historySettings)
        let profileCache = ProfileCache()

        if let exitCode = CLIHandler.runIfCLI(
            arguments: CommandLine.arguments,
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenDomainStore,
            smartPicksStore: smartPicksStore,
            linkHistoryStore: linkHistoryStore,
            profileCache: profileCache,
            timer: .shared
        ) {
            exit(exitCode)
        }
        let application = NSApplication.shared
        let delegate = AppDelegate(
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenDomainStore,
            historySettings: historySettings,
            smartPicksStore: smartPicksStore,
            linkHistoryStore: linkHistoryStore
        )
        application.delegate = delegate
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
enum CLIHandler {
    static func explainRouteSummary(for plan: RoutePlan) -> String {
        let label = plan.destination.map { URLRouter.hostLabel(for: $0.url) + ($0.isSafeLink ? " (via Safe Link)" : "") } ?? URLRouter.hostLabel(for: plan.url)
        if let profile = plan.autoRouteProfile, plan.canAutoRoute {
            if let rule = plan.matchedRule, rule.kind != .host {
                return "\(label) → \(profile.id) (rule: \(rule.kind.rawValue))"
            }
            return "\(label) → \(profile.id)"
        }
        if plan.pausedByGuard {
            let reason: String
            if plan.matchedRule?.kind == .urlAccount,
               let dest = plan.destination,
               !URLAccountExtractor.isTrustedAutoRouteHost(dest.url) {
                reason = "Untrusted host for account auto-route"
            } else {
                reason = plan.guardAssessment.bannerReasons.first
                    ?? (plan.guardAssessment.hasFirstVisit ? "First visit to this domain" : "Phishing guard check")
            }
            return "\(label) → chooser (paused by phishing guard: \(reason))"
        }
        if let issue = plan.issue {
            return "\(label) → chooser (\(issue))"
        }
        if !plan.promotedProfiles.isEmpty {
            if plan.promotionSource == .smart {
                let summary = plan.promotedProfiles.map { "\($0.profileID) [\($0.badge.rawValue)]" }.joined(separator: ", ")
                let labelSuffix: String
                switch plan.smartMatchKind {
                case .hostApp: labelSuffix = "smart/host+app"
                case .account: labelSuffix = "smart/account"
                case .host, .none: labelSuffix = "smart"
                }
                return "\(label) → chooser (\(labelSuffix): \(summary))"
            }
            return "\(label) → chooser (suggested: \(plan.promotedProfiles[0].profileID))"
        }
        return "\(label) → chooser"
    }

    static func runIfCLI(
        arguments: [String],
        ruleStore: RoutingRuleStore,
        guardSettings: PhishingGuardSettings = PhishingGuardSettings(),
        seenDomainStore: SeenDomainStore? = nil,
        phishingGuard: PhishingGuard = .shared,
        smartPicksStore: SmartPicksStore = .disabled,
        linkHistoryStore: LinkHistoryStore = .disabled,
        profileCache: ProfileCache,
        timer: PerfTimer
    ) -> Int32? {
        let filteredArgs = arguments.filter { $0 != "--timing" }
        let cliCommands = ["--history-report", "--add-rule", "--explain-route"].filter { filteredArgs.contains($0) }
        if cliCommands.count > 1 {
            fputs("Conflicting CLI commands: \(cliCommands.joined(separator: ", "))\n", stderr)
            return 2
        }
        if let index = filteredArgs.firstIndex(of: "--history-report") {
            var days = LinkHistoryStore.retentionDays
            var asJSON = false
            var argIndex = index + 1
            while argIndex < filteredArgs.count {
                switch filteredArgs[argIndex] {
                case "--json":
                    asJSON = true
                    argIndex += 1
                case "--days":
                    guard argIndex + 1 < filteredArgs.count,
                          let parsed = Int(filteredArgs[argIndex + 1]),
                          (1...LinkHistoryStore.retentionDays).contains(parsed) else {
                        fputs("Usage: --history-report [--days 1..\(LinkHistoryStore.retentionDays)] [--json]\n", stderr)
                        return 2
                    }
                    days = parsed
                    argIndex += 2
                default:
                    fputs("Usage: --history-report [--days 1..\(LinkHistoryStore.retentionDays)] [--json]\n", stderr)
                    return 2
                }
            }
            let profiles = ProfileCatalog.availableProfiles(using: profileCache).snapshot.profiles
            let entries = linkHistoryStore.loadEntries(withinDays: days)
            let report = LinkHistoryReport.generate(
                entries: entries,
                rules: ruleStore.load(),
                profiles: profiles,
                days: days
            )
            if asJSON {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                    print(text)
                }
            } else {
                print(report.formattedText())
            }
            return 0
        }
        if let index = filteredArgs.firstIndex(of: "--add-rule") {
            let tStart = timer.now()
            guard let request = AddRuleArguments.parse(Array(filteredArgs.dropFirst(index + 1))) else {
                fputs("Usage: --add-rule HOST_OR_ACCOUNT [--path-prefix /path | --url-domain | --url-text | --url-account] --profile browser:directory\n", stderr)
                return 2
            }
            let profiles = ProfileCatalog.availableProfiles(using: profileCache).snapshot.profiles
            let tProfiles = timer.now()
            let requestedRule = RoutingRule(host: request.host, profileID: request.profileID, pathPrefix: request.pathPrefix, matchKind: request.matchKind)
            guard let profile = RuleRouting.availableProfile(for: requestedRule, profiles: profiles) else {
                fputs("Unavailable profile\n", stderr)
                return 2
            }
            var rules = ruleStore.load().filter { $0.id != requestedRule.id }
            rules.append(RoutingRule(host: request.host, profileID: profile.id, pathPrefix: request.pathPrefix, matchKind: request.matchKind))
            do {
                try ruleStore.save(rules)
                let tEnd = timer.now()
                timer.recordCLI(
                    command: .addRule,
                    profilesMs: PerfTimer.ms(from: tStart, to: tProfiles),
                    rulesMs: PerfTimer.ms(from: tProfiles, to: tEnd),
                    totalMs: PerfTimer.ms(from: tStart, to: tEnd)
                )
                if request.matchKind == .urlAccount {
                    print("Saved account rule → \(profile.id)")
                } else {
                    print("Saved \(request.host)\(request.pathPrefix ?? "") → \(profile.id)")
                }
                return 0
            } catch {
                fputs("Cannot save rule: \(error.localizedDescription)\n", stderr)
                return 2
            }
        }
        if let index = filteredArgs.firstIndex(of: "--explain-route") {
            let tStart = timer.now()
            let usage = "Usage: --explain-route <url> [--source-app-bundle <bundle-id>]\n"
            guard let parsed = parseExplainRouteArgs(Array(filteredArgs.dropFirst(index + 1))) else {
                fputs(usage, stderr)
                return 2
            }
            guard let url = URLRouter.validatedIncomingURL(from: ["BrowserChooser", parsed.rawURL]) else {
                fputs("Invalid web URL, mailto link, or local HTML file\n", stderr)
                return 2
            }
            if MailtoLink.parse(url) != nil {
                print("mailto → mailto chooser")
                let tEnd = timer.now()
                timer.recordCLI(
                    command: .explainRoute,
                    profilesMs: 0,
                    rulesMs: 0,
                    totalMs: PerfTimer.ms(from: tStart, to: tEnd)
                )
                return 0
            }
            let explainSourceApp = parsed.sourceAppBundle.map {
                SourceApp(name: $0, bundleIdentifier: $0, bundleURL: nil, resolution: .eventSender)
            }
            let profiles = ProfileCatalog.availableProfiles(using: profileCache).snapshot.profiles
            let tProfiles = timer.now()
            let plan = RoutePlanner.evaluate(
                for: url,
                profiles: profiles,
                ruleStore: ruleStore,
                guardSettings: guardSettings,
                seenDomainStore: seenDomainStore,
                phishingGuard: phishingGuard,
                smartPicksStore: smartPicksStore,
                sourceApp: explainSourceApp
            )
            let tRules = timer.now()
            print(explainRouteSummary(for: plan))
            let tEnd = timer.now()
            timer.recordCLI(
                command: .explainRoute,
                profilesMs: PerfTimer.ms(from: tStart, to: tProfiles),
                rulesMs: PerfTimer.ms(from: tProfiles, to: tRules),
                totalMs: PerfTimer.ms(from: tStart, to: tEnd)
            )
            return 0
        }
        return nil
    }

    static func parseExplainRouteArgs(_ args: [String]) -> (rawURL: String, sourceAppBundle: String?)? {
        var rawURLArg: String?
        var sourceAppBundle: String?
        var argIndex = 0
        while argIndex < args.count {
            let arg = args[argIndex]
            if arg == "--source-app-bundle" {
                guard sourceAppBundle == nil,
                      argIndex + 1 < args.count,
                      let normalized = SourceAppKey.rawBundleID(args[argIndex + 1]) else {
                    return nil
                }
                sourceAppBundle = normalized
                argIndex += 2
            } else if rawURLArg == nil {
                rawURLArg = arg
                argIndex += 1
            } else {
                return nil
            }
        }
        guard let rawURLArg else { return nil }
        return (rawURLArg, sourceAppBundle)
    }
}

@MainActor
enum ProfileCatalog {
    static func availableProfiles(using profileCache: ProfileCache) -> (snapshot: AppDelegate.ProfileSnapshot, allCacheHits: Bool) {
        var profiles: [BrowserProfile] = []
        var issues: [String] = []
        var allHits = true
        for browser in [BrowserKind.chrome, .edge] {
            let inspected = profileCache.inspect(browser)
            allHits = allHits && inspected.cacheHit
            if let issue = inspected.result.issue { issues.append(issue) }
            if BrowserLauncher.isAvailable(BrowserProfile(browser: browser, directory: nil, name: browser.displayName)) {
                profiles += inspected.result.profiles
            } else {
                issues.append("\(browser.displayName): app was not found by macOS")
            }
        }
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        if BrowserLauncher.isAvailable(safari) { profiles.append(safari) }
        return ((ProfilePresentation.ordered(profiles), issues), allHits)
    }
}

enum RouteEvaluator {
    static func decide(
        for url: URL,
        destination: RoutingDestination?,
        profiles: [BrowserProfile],
        ruleStore: RoutingRuleStore
    ) -> (profile: BrowserProfile?, issue: String?, matchedRule: Bool, matchedRuleKind: RoutingMatchKind?) {
        decide(for: url, destination: destination, profiles: profiles, rules: ruleStore.load())
    }

    static func decide(
        for url: URL,
        destination: RoutingDestination?,
        profiles: [BrowserProfile],
        rules: [RoutingRule]
    ) -> (profile: BrowserProfile?, issue: String?, matchedRule: Bool, matchedRuleKind: RoutingMatchKind?) {
        if url.isFileURL || MailtoLink.parse(url) != nil { return (nil, nil, false, nil) }
        guard let destination else { return (nil, nil, false, nil) }
        // Notion page links need an account choice. A saved browser route would hide that choice.
        if DestinationPresentation.isNotionPage(destination.url) {
            let matched = RuleRouting.matchingRule(for: destination.url, in: rules)
            return (nil, matched != nil ? "Choose Notion or a browser for this page. Its saved route is paused." : nil, matched != nil, matched?.kind)
        }
        guard let rule = RuleRouting.matchingRule(for: destination.url, in: rules) else { return (nil, nil, false, nil) }
        guard let profile = RuleRouting.availableProfile(for: rule, profiles: profiles) else {
            let issue = rule.kind == .urlAccount
                ? "Saved account route unavailable. Choose a browser or update Settings."
                : "Saved route unavailable for \(rule.host). Choose a browser or update Settings."
            return (nil, issue, true, rule.kind)
        }
        return (profile, nil, true, rule.kind)
    }
}

struct RoutePlan {
    let url: URL
    let destination: RoutingDestination?
    let matchedRule: RoutingRule?
    let autoRouteProfile: BrowserProfile?
    let issue: String?
    let guardAssessment: PhishingAssessment
    let pausedByGuard: Bool
    let promotedProfiles: [PromotedProfile]
    let promotionSource: PromotionSource?
    let smartMatchKind: SmartPicksStore.SmartMatchKind?
    let isNotionPage: Bool
    let rulesMs: Double
    let guardMs: Double

    var canAutoRoute: Bool { autoRouteProfile != nil && !pausedByGuard }
}

enum RoutePlanner {
    static func evaluate(
        for url: URL,
        profiles: [BrowserProfile],
        ruleStore: RoutingRuleStore,
        guardSettings: PhishingGuardSettings,
        seenDomainStore: SeenDomainStore?,
        phishingGuard: PhishingGuard,
        smartPicksStore: SmartPicksStore,
        sourceApp: SourceApp?,
        timer: PerfTimer = .disabled
    ) -> RoutePlan {
        let tRulesStart = timer.now()
        let rules = ruleStore.load()
        if url.isFileURL || MailtoLink.parse(url) != nil {
            let tEnd = timer.now()
            return RoutePlan(
                url: url,
                destination: nil,
                matchedRule: nil,
                autoRouteProfile: nil,
                issue: nil,
                guardAssessment: .clean,
                pausedByGuard: false,
                promotedProfiles: [],
                promotionSource: nil,
                smartMatchKind: nil,
                isNotionPage: false,
                rulesMs: PerfTimer.ms(from: tRulesStart, to: tEnd),
                guardMs: 0
            )
        }

        let destination = SafeLinkRouting.destination(for: url)
        let tRulesLoaded = timer.now()
        let assessment = phishingGuard.evaluate(
            url: url,
            resolvedDestination: destination,
            rules: rules,
            seenStore: seenDomainStore,
            isEnabled: guardSettings.isEnabled
        )
        let tGuardEnd = timer.now()
        let guardMs = PerfTimer.ms(from: tRulesLoaded, to: tGuardEnd)

        guard let destination else {
            return RoutePlan(
                url: url,
                destination: nil,
                matchedRule: nil,
                autoRouteProfile: nil,
                issue: nil,
                guardAssessment: assessment,
                pausedByGuard: false,
                promotedProfiles: [],
                promotionSource: nil,
                smartMatchKind: nil,
                isNotionPage: false,
                rulesMs: PerfTimer.ms(from: tRulesStart, to: tRulesLoaded),
                guardMs: guardMs
            )
        }

        let isNotionPage = DestinationPresentation.isNotionPage(destination.url)
        let matchedRule = RuleRouting.matchingRule(for: destination.url, in: rules)
        let allowAccountKey = !assessment.hasFirstVisit && URLAccountExtractor.isTrustedAutoRouteHost(destination.url)
        let tRouteEnd = timer.now()
        let rulesMs = PerfTimer.ms(from: tRulesStart, to: tRulesLoaded) + PerfTimer.ms(from: tGuardEnd, to: tRouteEnd)

        if isNotionPage {
            let issue = matchedRule != nil ? "Choose Notion or a browser for this page. Its saved route is paused." : nil
            return RoutePlan(
                url: url,
                destination: destination,
                matchedRule: matchedRule,
                autoRouteProfile: nil,
                issue: issue,
                guardAssessment: assessment,
                pausedByGuard: false,
                promotedProfiles: [],
                promotionSource: nil,
                smartMatchKind: nil,
                isNotionPage: true,
                rulesMs: rulesMs,
                guardMs: guardMs
            )
        }

        if let rule = matchedRule {
            let profile = RuleRouting.availableProfile(for: rule, profiles: profiles)
            let paused = profile != nil && Self.shouldPauseAutoRoute(
                assessment: assessment,
                matchedRuleKind: rule.kind,
                destination: destination
            )
            let issue: String?
            if profile == nil {
                issue = rule.kind == .urlAccount
                    ? "Saved account route unavailable. Choose a browser or update Settings."
                    : "Saved route unavailable for \(rule.host). Choose a browser or update Settings."
            } else {
                issue = nil
            }
            return RoutePlan(
                url: url,
                destination: destination,
                matchedRule: rule,
                autoRouteProfile: profile,
                issue: issue,
                guardAssessment: assessment,
                pausedByGuard: paused,
                promotedProfiles: [],
                promotionSource: nil,
                smartMatchKind: nil,
                isNotionPage: false,
                rulesMs: rulesMs,
                guardMs: guardMs
            )
        }

        var promotedProfiles: [PromotedProfile] = []
        var promotionSource: PromotionSource? = nil
        var smartMatchKind: SmartPicksStore.SmartMatchKind? = nil
        if assessment.level <= .info {
            let smart = smartPicksStore.promotedResult(
                for: destination.url,
                profiles: profiles,
                sourceApp: sourceApp,
                allowAccountKey: allowAccountKey
            )
            if !smart.profiles.isEmpty {
                promotedProfiles = smart.profiles
                promotionSource = .smart
                smartMatchKind = smart.matchKind
            } else if let hint = ProfileHints.suggestedProfileID(for: url, profiles: profiles, resolvedDestination: destination) {
                promotedProfiles = [PromotedProfile(profileID: hint, badge: .suggested)]
                promotionSource = .hint
            }
        } else if assessment.level < .danger,
                  let hint = ProfileHints.suggestedProfileID(for: url, profiles: profiles, resolvedDestination: destination) {
            promotedProfiles = [PromotedProfile(profileID: hint, badge: .suggested)]
            promotionSource = .hint
        }

        return RoutePlan(
            url: url,
            destination: destination,
            matchedRule: nil,
            autoRouteProfile: nil,
            issue: nil,
            guardAssessment: assessment,
            pausedByGuard: false,
            promotedProfiles: promotedProfiles,
            promotionSource: promotionSource,
            smartMatchKind: smartMatchKind,
            isNotionPage: false,
            rulesMs: rulesMs,
            guardMs: guardMs
        )
    }

    static func shouldPauseAutoRoute(
        assessment: PhishingAssessment,
        matchedRuleKind: RoutingMatchKind?,
        destination: RoutingDestination?
    ) -> Bool {
        if assessment.level == .danger { return true }
        if assessment.level >= .warn, let kind = matchedRuleKind, kind != .host {
            return true
        }
        if matchedRuleKind == .urlAccount {
            guard let destURL = destination?.url,
                  URLAccountExtractor.extractTrustedAccount(from: destURL) != nil,
                  !assessment.hasFirstVisit else {
                return true
            }
        }
        return false
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    typealias ProfileSnapshot = (profiles: [BrowserProfile], issues: [String])
    typealias OpenBrowser = @MainActor (URL, BrowserProfile, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    typealias OpenNotion = @MainActor (URL, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    private var pendingURLs = URLQueue()
    private(set) var chooserController: ChooserWindowController?
    private var reusableChooserController: ChooserWindowController?
    private var entryController: URLEntryWindowController?
    private var settingsController: SettingsWindowController?
    private var launchGate = LaunchRequestGate()
    private let ruleStore: RoutingRuleStore
    private let guardSettings: PhishingGuardSettings
    private let seenDomainStore: SeenDomainStore
    private let phishingGuard: PhishingGuard
    private let domainAgeChecker: DomainAgeChecker
    private let historySettings: HistorySettings
    private let smartPicksStore: SmartPicksStore
    private let linkHistoryStore: LinkHistoryStore
    private let profileCache = ProfileCache()
    private let profileProvider: (@MainActor () -> ProfileSnapshot)?
    private let browserOpener: OpenBrowser
    private let notionOpener: OpenNotion
    private let notionAvailable: @MainActor () -> Bool
    private let fallbackObserver: (@MainActor (URL, [String]) -> Void)?
    private let mailtoAvailabilityProvider: @MainActor () -> MailtoAvailability
    private let mailtoAppOpener: MailtoLauncher.OpenWithApp
    private let pasteboardWriter: MailtoLauncher.WritePasteboard
    private let mailtoObserver: (@MainActor (MailtoLink, [MailtoDestination]) -> Void)?
    private let copyFeedbackDelay: TimeInterval
    private let sourceAppResolver: SourceAppResolver
    private let timer: PerfTimer
    private struct ActiveChooserContext {
        let url: URL
        let profiles: [BrowserProfile]
        let profileIssues: [String]
        let sourceApp: SourceApp?
        let alreadyOrdered: Bool
        let isFailedAutoRoute: Bool
    }

    private struct ActiveMailtoContext {
        let mailto: MailtoLink
        let destinations: [MailtoDestination]
        let sourceApp: SourceApp?
    }

    private var automaticURL: URL?
    private var activeGuardTask: Task<Void, Never>?
    private var activeChooserContext: ActiveChooserContext?
    private var activeMailtoContext: ActiveMailtoContext?
    private var deferredFailure: (url: URL, sourceApp: SourceApp?, profiles: [BrowserProfile], issues: [String], plan: RoutePlan)?
    private var deferredManualError: Error?
    private var focusHandedToBrowser = false

    init(ruleStore: RoutingRuleStore = RoutingRuleStore(),
         guardSettings: PhishingGuardSettings = PhishingGuardSettings(),
         seenDomainStore: SeenDomainStore? = nil,
         phishingGuard: PhishingGuard = .shared,
         domainAgeChecker: DomainAgeChecker? = nil,
         historySettings: HistorySettings = .disabled,
         smartPicksStore: SmartPicksStore = .disabled,
         linkHistoryStore: LinkHistoryStore = .disabled,
         profileProvider: (@MainActor () -> ProfileSnapshot)? = nil,
         browserOpener: @escaping OpenBrowser = BrowserLauncher.open,
         notionOpener: @escaping OpenNotion = NotionLauncher.open,
         notionAvailable: @escaping @MainActor () -> Bool = NotionLauncher.isAvailable,
         fallbackObserver: (@MainActor (URL, [String]) -> Void)? = nil,
         mailtoAvailabilityProvider: @escaping @MainActor () -> MailtoAvailability = { MailtoAvailability.detect() },
         mailtoAppOpener: @escaping MailtoLauncher.OpenWithApp = MailtoLauncher.openWithApp,
         pasteboardWriter: @escaping MailtoLauncher.WritePasteboard = MailtoLauncher.writePasteboard,
         mailtoObserver: (@MainActor (MailtoLink, [MailtoDestination]) -> Void)? = nil,
         copyFeedbackDelay: TimeInterval = 0.25,
         sourceAppResolver: SourceAppResolver = .live,
         timer: PerfTimer = .shared) {
        self.ruleStore = ruleStore
        self.guardSettings = guardSettings
        self.seenDomainStore = seenDomainStore ?? SeenDomainStore(settings: guardSettings)
        self.phishingGuard = phishingGuard
        self.domainAgeChecker = domainAgeChecker ?? DomainAgeChecker(settings: guardSettings)
        self.historySettings = historySettings
        self.smartPicksStore = smartPicksStore
        self.linkHistoryStore = linkHistoryStore
        self.profileProvider = profileProvider
        self.browserOpener = browserOpener
        self.notionOpener = notionOpener
        self.notionAvailable = notionAvailable
        self.fallbackObserver = fallbackObserver
        self.mailtoAvailabilityProvider = mailtoAvailabilityProvider
        self.mailtoAppOpener = mailtoAppOpener
        self.pasteboardWriter = pasteboardWriter
        self.mailtoObserver = mailtoObserver
        self.copyFeedbackDelay = copyFeedbackDelay
        self.sourceAppResolver = sourceAppResolver
        self.timer = timer
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Stay warm between links. Without this, macOS quits a windowless app within seconds.
        ProcessInfo.processInfo.disableAutomaticTermination("Waiting for the next link")
        installMenu()
        linkHistoryStore.pruneExpired()
        let args = CommandLine.arguments
        if args.contains("--settings") { showSettings(); return }
        if let url = URLRouter.validatedIncomingURL(from: args) {
            enqueue(url, sourceApp: nil)
        } else if args.contains("--background") {
            // The login agent starts it quietly to keep it warm; pre-warm caches and reusable panel offscreen.
            DispatchQueue.main.async { [weak self] in self?.warmUp() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.presentEntryIfNeeded() }
        }
    }

    @objc func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard let rawURL = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: rawURL),
              let validated = URLRouter.validatedIncomingURL(url) else {
            return
        }
        let sourceApp = sourceAppResolver.resolve(from: event)
        enqueue(validated, sourceApp: sourceApp)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let sourceApp = NSAppleEventManager.shared().currentAppleEvent.flatMap { sourceAppResolver.resolve(from: $0) }
        for url in urls {
            if let validated = URLRouter.validatedIncomingURL(url) { enqueue(validated, sourceApp: sourceApp) }
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let sourceApp = NSAppleEventManager.shared().currentAppleEvent.flatMap { sourceAppResolver.resolve(from: $0) }
        for filename in filenames {
            if let url = URLRouter.validatedIncomingURL(from: ["BrowserChooser", filename]) { enqueue(url, sourceApp: sourceApp) }
        }
        sender.reply(toOpenOrPrint: .success)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { presentEntryIfNeeded() }
        return false
    }

    private func warmUp() {
        guard fallbackObserver == nil,
              mailtoObserver == nil,
              chooserController == nil,
              entryController == nil,
              settingsController == nil,
              automaticURL == nil,
              pendingURLs.isEmpty else { return }

        let tStart = timer.now()
        _ = ruleStore.load()
        seenDomainStore.warmUp()
        smartPicksStore.warmUp()
        let tRules = timer.now()
        let available = availableProfilesWithMetrics()
        let tProfiles = timer.now()
        AppAssetCache.shared.warmUp(
            bundleIdentifiers: BrowserKind.allCases.map(\.bundleIdentifier) + [
                NotionLauncher.bundleIdentifier,
                MailtoConfiguration.appleMailBundleID
            ],
            appPaths: [
                MailtoConfiguration.protonMailPath,
                MailtoConfiguration.outlookPath
            ]
        )
        _ = mailtoAvailabilityProvider()
        if reusableChooserController == nil && !available.snapshot.profiles.isEmpty {
            reusableChooserController = ChooserWindowController(
                prewarmedDestinations: available.snapshot.profiles.map(ChooserDestination.browser)
            )
        }
        let tEnd = timer.now()
        timer.recordWarmup(
            profilesMs: PerfTimer.ms(from: tRules, to: tProfiles),
            rulesMs: PerfTimer.ms(from: tStart, to: tRules),
            uiMs: PerfTimer.ms(from: tProfiles, to: tEnd),
            totalMs: PerfTimer.ms(from: tStart, to: tEnd),
            rows: available.snapshot.profiles.count
        )
    }

    private func enqueue(_ url: URL?, sourceApp: SourceApp? = nil) {
        guard let url else { return }
        pendingURLs.enqueue(url, sourceApp: sourceApp)
        if let entryController { entryController.close() }
        else { presentNextIfNeeded() }
    }

    private func presentEntryIfNeeded() {
        guard canPresentEntry else { return }
        let controller = URLEntryWindowController(
            submit: { [weak self] url in self?.enqueue(url) },
            settings: { [weak self] in self?.showSettings() },
            closed: { [weak self] controller in self?.entryDidClose(controller) }
        )
        entryController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    var canPresentEntry: Bool {
        entryController == nil && chooserController == nil && settingsController == nil &&
        automaticURL == nil && deferredFailure == nil && pendingURLs.isEmpty
    }

    private func entryDidClose(_ controller: URLEntryWindowController) {
        guard entryController === controller else { return }
        entryController = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.presentNextIfNeeded()
            self.hideIfIdle()
        }
    }

    private func presentNextIfNeeded() {
        guard chooserController == nil, automaticURL == nil, settingsController == nil, let incoming = pendingURLs.dequeueLink() else { return }
        let url = incoming.url
        let sourceApp = incoming.sourceApp
        let tStart = timer.now()
        if let mailto = MailtoLink.parse(url) {
            presentMailtoChooser(mailto, sourceApp: sourceApp, tStart: tStart)
            return
        }
        let available = availableProfilesWithMetrics()
        let tProfiles = timer.now()
        let plan = RoutePlanner.evaluate(
            for: url,
            profiles: available.snapshot.profiles,
            ruleStore: ruleStore,
            guardSettings: guardSettings,
            seenDomainStore: seenDomainStore,
            phishingGuard: phishingGuard,
            smartPicksStore: smartPicksStore,
            sourceApp: sourceApp,
            timer: timer
        )
        let tGuard = timer.now()
        let profilesMs = PerfTimer.ms(from: tStart, to: tProfiles)
        let rulesMs = plan.rulesMs
        let guardMs = plan.guardMs
        let cacheState: PerfTimer.CacheState = available.allCacheHits ? .hit : .miss

        if let profile = plan.autoRouteProfile, plan.canAutoRoute {
            automaticURL = url
            let id = UUID()
            guard launchGate.begin(id) else { automaticURL = nil; pendingURLs.enqueue(incoming); return }
            timer.recordOpen(
                mode: .auto,
                profilesMs: profilesMs,
                rulesMs: rulesMs,
                guardMs: guardMs,
                guardSignals: plan.guardAssessment.signals.count,
                destMs: 0,
                uiMs: 0,
                showMs: 0,
                totalMs: PerfTimer.ms(from: tStart, to: tGuard),
                rows: 0,
                profileCache: cacheState,
                panelReuse: .miss,
                sourceApp: sourceApp?.name
            )
            browserOpener(url, profile) { [weak self] result in
                guard let self, self.launchGate.isActive(id), self.automaticURL == url else { return }
                _ = self.launchGate.finish(id)
                self.automaticURL = nil
                switch result {
                case .success:
                    if let resolved = plan.destination {
                        self.linkHistoryStore.recordOpen(
                            url: resolved.url,
                            mode: "auto",
                            sourceApp: sourceApp?.name,
                            sourceAppBundleID: sourceApp?.isSenderResolved == true ? sourceApp?.bundleIdentifier : nil,
                            sourceAppResolvedBySender: sourceApp?.isSenderResolved,
                            chosenProfileID: profile.id,
                            promotedProfileIDs: [],
                            promotionSource: nil,
                            smartMatchKind: nil,
                            chosenRow: nil,
                            matchedRuleKind: plan.matchedRule?.kind,
                            guardPaused: false
                        )
                    }
                    self.focusHandedToBrowser = true
                    self.presentNextIfNeeded()
                    self.hideIfIdle()
                case .failure(let error):
                    let issues = available.snapshot.issues + [error.localizedDescription]
                    if self.settingsController != nil {
                        self.deferredFailure = (url, sourceApp, available.snapshot.profiles, issues, plan)
                    } else {
                        let fallbackPlan = RoutePlan(
                            url: url,
                            destination: plan.destination,
                            matchedRule: plan.matchedRule,
                            autoRouteProfile: nil,
                            issue: plan.issue,
                            guardAssessment: plan.guardAssessment,
                            pausedByGuard: plan.pausedByGuard,
                            promotedProfiles: [],
                            promotionSource: nil,
                            smartMatchKind: nil,
                            isNotionPage: plan.isNotionPage,
                            rulesMs: plan.rulesMs,
                            guardMs: plan.guardMs
                        )
                        self.presentChooser(
                            url,
                            profiles: available.snapshot.profiles,
                            issues: issues,
                            profileIssues: issues,
                            plan: fallbackPlan,
                            sourceApp: sourceApp,
                            alreadyOrdered: self.profileProvider == nil,
                            isFailedAutoRoute: true
                        )
                    }
                }
            }
            return
        }
        let issues = Self.chooserIssues(profileIssues: available.snapshot.issues, plan: plan)
        presentChooser(
            url,
            profiles: available.snapshot.profiles,
            issues: issues,
            profileIssues: available.snapshot.issues,
            plan: plan,
            sourceApp: sourceApp,
            alreadyOrdered: profileProvider == nil,
            isFailedAutoRoute: false,
            tStart: tStart,
            profilesMs: profilesMs,
            rulesMs: rulesMs,
            guardMs: guardMs,
            profileCache: cacheState
        )
    }

    private func presentMailtoChooser(_ mailto: MailtoLink, sourceApp: SourceApp? = nil, tStart: UInt64 = 0) {
        let tBegin = tStart == 0 ? timer.now() : tStart
        let tGuardStart = timer.now()
        let guardAssessment = phishingGuard.evaluate(mailto: mailto, isEnabled: guardSettings.isEnabled)
        let tDestStart = timer.now()
        let guardMs = PerfTimer.ms(from: tGuardStart, to: tDestStart)
        let destinations = MailtoPresentation.destinations(for: mailto, availability: mailtoAvailabilityProvider())
        let tDestEnd = timer.now()
        if let mailtoObserver {
            mailtoObserver(mailto, destinations)
            let tNow = timer.now()
            timer.recordOpen(
                mode: .fallback,
                profilesMs: 0,
                rulesMs: 0,
                guardMs: guardMs,
                guardSignals: guardAssessment.signals.count,
                destMs: PerfTimer.ms(from: tDestStart, to: tDestEnd),
                uiMs: 0,
                showMs: 0,
                totalMs: PerfTimer.ms(from: tBegin, to: tNow),
                rows: destinations.count,
                profileCache: .hit,
                panelReuse: .miss,
                sourceApp: sourceApp?.name
            )
            return
        }
        guard !destinations.isEmpty else {
            timer.recordOpen(
                mode: .noBrowser,
                profilesMs: 0,
                rulesMs: 0,
                guardMs: guardMs,
                guardSignals: guardAssessment.signals.count,
                destMs: PerfTimer.ms(from: tDestStart, to: tDestEnd),
                uiMs: 0,
                showMs: 0,
                totalMs: PerfTimer.ms(from: tBegin, to: tDestEnd),
                rows: 0,
                profileCache: .hit,
                panelReuse: .miss,
                sourceApp: sourceApp?.name
            )
            showNoMailAppError()
            return
        }

        let onChoose: @MainActor (ChooserWindowController, MailtoDestination) -> Void = { [weak self] controller, dest in
            self?.launchMailto(mailto, in: dest, from: controller)
        }
        let onClosed: @MainActor (ChooserWindowController) -> Void = { [weak self] controller in
            self?.chooserDidClose(controller)
        }

        let panelReuse: PerfTimer.CacheState
        let controller: ChooserWindowController
        if let reusable = reusableChooserController {
            panelReuse = .hit
            controller = reusable
            controller.configure(mailto: mailto, destinations: destinations, sourceApp: sourceApp, guardAssessment: guardAssessment, choose: onChoose, closed: onClosed)
        } else {
            panelReuse = .miss
            controller = ChooserWindowController(mailto: mailto, destinations: destinations, sourceApp: sourceApp, guardAssessment: guardAssessment, choose: onChoose, closed: onClosed)
            reusableChooserController = controller
        }
        let tUIEnd = timer.now()

        chooserController = controller
        activeChooserContext = nil
        activeMailtoContext = ActiveMailtoContext(mailto: mailto, destinations: destinations, sourceApp: sourceApp)
        NSApp.activate(ignoringOtherApps: true)
        controller.present()
        let tShowEnd = timer.now()

        timer.recordOpen(
            mode: .chooser,
            profilesMs: 0,
            rulesMs: 0,
            guardMs: guardMs,
            guardSignals: guardAssessment.signals.count,
            destMs: PerfTimer.ms(from: tDestStart, to: tDestEnd),
            uiMs: PerfTimer.ms(from: tDestEnd, to: tUIEnd),
            showMs: PerfTimer.ms(from: tUIEnd, to: tShowEnd),
            totalMs: PerfTimer.ms(from: tBegin, to: tShowEnd),
            rows: destinations.count,
            profileCache: .hit,
            panelReuse: panelReuse,
            sourceApp: sourceApp?.name
        )
    }

    private func launchMailto(_ mailto: MailtoLink, in destination: MailtoDestination, from controller: ChooserWindowController) {
        guard chooserController === controller, controller.beginLaunch() else { return }
        guard launchGate.begin(controller.requestID) else {
            controller.finishLaunch()
            return
        }
        let requestID = controller.requestID
        if case .copyAddress = destination {
            MailtoLauncher.open(mailto, in: destination, browserOpener: browserOpener,
                                appOpener: mailtoAppOpener, pasteboardWriter: pasteboardWriter) { [weak self, weak controller] _ in
                guard let self, let controller,
                      self.chooserController === controller,
                      controller.requestID == requestID,
                      self.launchGate.isActive(requestID) else { return }
                if self.copyFeedbackDelay > 0 {
                    controller.showCopiedFeedback(at: 0)
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.copyFeedbackDelay) { [weak self, weak controller] in
                        guard let self, let controller,
                              self.chooserController === controller,
                              controller.requestID == requestID else { return }
                        controller.dismiss()
                    }
                } else {
                    controller.dismiss()
                }
            }
            return
        }

        let tOrderOutStart = timer.now()
        controller.window?.orderOut(nil)
        LaunchMetrics.pendingOrderOutMs = PerfTimer.ms(from: tOrderOutStart, to: timer.now())
        defer { LaunchMetrics.pendingOrderOutMs = 0 }

        MailtoLauncher.open(mailto, in: destination, browserOpener: browserOpener,
                            appOpener: mailtoAppOpener, pasteboardWriter: pasteboardWriter) { [weak self] result in
            guard let self,
                  self.chooserController === controller,
                  controller.requestID == requestID,
                  self.launchGate.isActive(requestID) else { return }
            switch result {
            case .success:
                self.focusHandedToBrowser = true
                controller.dismiss()
            case .failure(let error):
                _ = self.launchGate.finish(requestID)
                controller.finishLaunch()
                if self.settingsController != nil {
                    self.deferredManualError = error
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    controller.present()
                    self.showLaunchError(error, for: controller)
                }
            }
        }
    }

    private static func chooserIssues(profileIssues: [String], plan: RoutePlan) -> [String] {
        var issues = profileIssues
        if let planIssue = plan.issue {
            issues.append(planIssue)
        }
        if plan.pausedByGuard {
            if plan.matchedRule?.kind == .urlAccount,
               let dest = plan.destination,
               !URLAccountExtractor.isTrustedAutoRouteHost(dest.url),
               plan.guardAssessment.level < .warn,
               !plan.guardAssessment.hasFirstVisit {
                issues.append("Account auto-route paused on untrusted host.")
            } else {
                issues.append("Saved route paused by phishing guard.")
            }
        }
        return issues
    }

    private func presentChooser(
        _ url: URL,
        profiles: [BrowserProfile],
        issues: [String],
        profileIssues: [String]? = nil,
        plan: RoutePlan,
        sourceApp: SourceApp? = nil,
        alreadyOrdered: Bool = false,
        isFailedAutoRoute: Bool = false,
        tStart: UInt64 = 0,
        profilesMs: Double = 0,
        rulesMs: Double = 0,
        guardMs: Double = 0,
        profileCache: PerfTimer.CacheState = .miss
    ) {
        let tBegin = tStart == 0 ? timer.now() : tStart
        let resolved = plan.destination
        let assessment = plan.guardAssessment
        let tDestStart = timer.now()
        if let fallbackObserver {
            fallbackObserver(url, issues)
            let tNow = timer.now()
            timer.recordOpen(
                mode: .fallback,
                profilesMs: profilesMs,
                rulesMs: rulesMs,
                guardMs: guardMs,
                guardSignals: assessment.signals.count,
                destMs: PerfTimer.ms(from: tDestStart, to: tNow),
                uiMs: 0,
                showMs: 0,
                totalMs: PerfTimer.ms(from: tBegin, to: tNow),
                rows: profiles.count,
                profileCache: profileCache,
                panelReuse: .miss,
                sourceApp: sourceApp?.name
            )
            return
        }
        let promotionsForDisplay: [PromotedProfile] = assessment.level == .danger ? [] : plan.promotedProfiles
        let destinations = DestinationPresentation.destinations(
            for: url,
            profiles: profiles,
            resolvedDestination: resolved,
            alreadyOrdered: alreadyOrdered,
            promotedProfiles: promotionsForDisplay,
            notionInstalled: notionAvailable
        )
        let tDestEnd = timer.now()
        guard !destinations.isEmpty else {
            timer.recordOpen(
                mode: .noBrowser,
                profilesMs: profilesMs,
                rulesMs: rulesMs,
                guardMs: guardMs,
                guardSignals: assessment.signals.count,
                destMs: PerfTimer.ms(from: tDestStart, to: tDestEnd),
                uiMs: 0,
                showMs: 0,
                totalMs: PerfTimer.ms(from: tBegin, to: tDestEnd),
                rows: 0,
                profileCache: profileCache,
                panelReuse: .miss,
                sourceApp: sourceApp?.name
            )
            showNoBrowserError()
            return
        }

        let effectivePromotions = Self.visiblePromotions(promotionsForDisplay, in: destinations)
        let onSettings: @MainActor () -> Void = { [weak self] in self?.showSettings() }
        let onChoose = makeChooseHandler(
            url: url,
            plan: plan,
            displayedDestinations: destinations,
            displayedPromotions: effectivePromotions,
            sourceApp: sourceApp,
            isFailedAutoRoute: isFailedAutoRoute
        )
        let onClosed: @MainActor (ChooserWindowController) -> Void = { [weak self] controller in
            self?.chooserDidClose(controller)
        }

        let panelReuse: PerfTimer.CacheState
        let controller: ChooserWindowController
        if let reusable = reusableChooserController {
            panelReuse = .hit
            controller = reusable
            controller.configure(
                url: url,
                destinations: destinations,
                issues: issues,
                promotedProfiles: effectivePromotions,
                sourceApp: sourceApp,
                guardAssessment: assessment,
                settings: onSettings,
                choose: onChoose,
                closed: onClosed
            )
        } else {
            panelReuse = .miss
            controller = ChooserWindowController(
                url: url,
                destinations: destinations,
                issues: issues,
                promotedProfiles: effectivePromotions,
                sourceApp: sourceApp,
                guardAssessment: assessment,
                settings: onSettings,
                choose: onChoose,
                closed: onClosed
            )
            reusableChooserController = controller
        }
        let tUIEnd = timer.now()

        chooserController = controller
        activeMailtoContext = nil
        activeChooserContext = ActiveChooserContext(
            url: url,
            profiles: profiles,
            profileIssues: profileIssues ?? issues,
            sourceApp: sourceApp,
            alreadyOrdered: alreadyOrdered,
            isFailedAutoRoute: isFailedAutoRoute
        )
        NSApp.activate(ignoringOtherApps: true)
        controller.present()
        let tShowEnd = timer.now()

        startDomainAgeCheckIfNeeded(for: assessment, controller: controller)

        timer.recordOpen(
            mode: .chooser,
            profilesMs: profilesMs,
            rulesMs: rulesMs,
            guardMs: guardMs,
            guardSignals: assessment.signals.count,
            destMs: PerfTimer.ms(from: tDestStart, to: tDestEnd),
            uiMs: PerfTimer.ms(from: tDestEnd, to: tUIEnd),
            showMs: PerfTimer.ms(from: tUIEnd, to: tShowEnd),
            totalMs: PerfTimer.ms(from: tBegin, to: tShowEnd),
            rows: destinations.count,
            profileCache: profileCache,
            panelReuse: panelReuse,
            sourceApp: sourceApp?.name
        )
    }

    private static func visiblePromotions(
        _ candidates: [PromotedProfile],
        in destinations: [ChooserDestination]
    ) -> [PromotedProfile] {
        guard !candidates.isEmpty else { return [] }
        let displayedProfileIDs = Set(destinations.compactMap { dest -> String? in
            if case .browser(let profile) = dest { return profile.id }
            return nil
        })
        return candidates.filter { displayedProfileIDs.contains($0.profileID) }
    }

    private func makeChooseHandler(
        url: URL,
        plan: RoutePlan,
        displayedDestinations: [ChooserDestination],
        displayedPromotions: [PromotedProfile],
        sourceApp: SourceApp?,
        isFailedAutoRoute: Bool
    ) -> @MainActor (ChooserWindowController, ChooserDestination) -> Void {
        { [weak self] controller, dest in
            self?.launch(
                url,
                in: dest,
                from: controller,
                plan: plan,
                displayedDestinations: displayedDestinations,
                displayedPromotions: displayedPromotions,
                sourceApp: sourceApp,
                isFailedAutoRoute: isFailedAutoRoute
            )
        }
    }

    private func launch(
        _ url: URL,
        in destination: ChooserDestination,
        from controller: ChooserWindowController,
        plan: RoutePlan,
        displayedDestinations: [ChooserDestination],
        displayedPromotions: [PromotedProfile],
        sourceApp: SourceApp?,
        isFailedAutoRoute: Bool
    ) {
        guard chooserController === controller, controller.beginLaunch() else { return }
        guard launchGate.begin(controller.requestID) else {
            controller.finishLaunch()
            return
        }
        let requestID = controller.requestID
        let tOrderOutStart = timer.now()
        controller.window?.orderOut(nil)  // Feels instant; the window comes back only if the launch fails.
        LaunchMetrics.pendingOrderOutMs = PerfTimer.ms(from: tOrderOutStart, to: timer.now())
        defer { LaunchMetrics.pendingOrderOutMs = 0 }

        let registrableDomain = plan.guardAssessment.registrableDomain
        let completion: @MainActor (Result<Void, Error>) -> Void = { [weak self] result in
            guard let self,
                  self.chooserController === controller,
                  controller.requestID == requestID,
                  self.launchGate.isActive(requestID) else { return }
            switch result {
            case .success:
                if let registrableDomain, !registrableDomain.isEmpty {
                    self.seenDomainStore.record(registrableDomain: registrableDomain)
                }
                if !url.isFileURL,
                   MailtoLink.parse(url) == nil,
                   let resolved = plan.destination {
                    let effectiveAssessment = controller.currentGuardAssessment
                    let recordAllowAccountKey = !effectiveAssessment.hasFirstVisit && URLAccountExtractor.isTrustedAutoRouteHost(resolved.url)
                    if case .browser(let profile) = destination,
                       !plan.isNotionPage,
                       plan.matchedRule == nil,
                       !isFailedAutoRoute,
                       effectiveAssessment.level <= .info {
                        self.smartPicksStore.recordPick(
                            for: resolved.url,
                            profileID: profile.id,
                            sourceApp: sourceApp,
                            allowAccountKey: recordAllowAccountKey
                        )
                    }
                    let chosenID: String = switch destination {
                    case .notion: "notion"
                    case .browser(let profile): profile.id
                    }
                    let chosenRow = displayedDestinations.firstIndex(of: destination)
                    let displayedMatchKind = displayedPromotions.isEmpty ? nil : plan.smartMatchKind
                    let guardPaused = isFailedAutoRoute || plan.pausedByGuard || (plan.matchedRule != nil && plan.autoRouteProfile == nil) || effectiveAssessment.level >= .warn || plan.isNotionPage
                    self.linkHistoryStore.recordOpen(
                        url: resolved.url,
                        mode: "chooser",
                        sourceApp: sourceApp?.name,
                        sourceAppBundleID: sourceApp?.isSenderResolved == true ? sourceApp?.bundleIdentifier : nil,
                        sourceAppResolvedBySender: sourceApp?.isSenderResolved,
                        chosenProfileID: chosenID,
                        promotedProfileIDs: displayedPromotions.map(\.profileID),
                        promotionSource: plan.promotionSource,
                        smartMatchKind: displayedMatchKind,
                        chosenRow: chosenRow,
                        matchedRuleKind: plan.matchedRule?.kind,
                        guardPaused: guardPaused
                    )
                }
                self.focusHandedToBrowser = true
                controller.dismiss()
            case .failure(let error):
                _ = self.launchGate.finish(requestID)
                controller.finishLaunch()
                if self.settingsController != nil {
                    self.deferredManualError = error
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    controller.present()
                    self.showLaunchError(error, for: controller)
                }
            }
        }
        DestinationLauncher.open(url, in: destination, browserOpener: browserOpener, notionOpener: notionOpener, completion: completion)
    }

    private func startDomainAgeCheckIfNeeded(for assessment: PhishingAssessment, controller: ChooserWindowController) {
        activeGuardTask?.cancel()
        activeGuardTask = nil
        // Optional async RDAP domain age check (OFF by default; unseen domains only; never blocks presentation)
        guard guardSettings.isEnabled && guardSettings.checkDomainAgeOnline,
              assessment.hasFirstVisit,
              let regDomain = assessment.registrableDomain else {
            return
        }
        let expectedRequestID = controller.requestID
        let checker = domainAgeChecker
        activeGuardTask = Task { [weak self, weak controller] in
            guard let signal = await checker.check(registrableDomain: regDomain, isUnseen: true),
                  !Task.isCancelled else { return }
            guard let self, let controller,
                  self.chooserController === controller,
                  controller.requestID == expectedRequestID else { return }
            controller.appendGuardSignals([signal])
        }
    }

    func reevaluateActiveChooserAfterSettings() {
        guard let chooser = chooserController, !chooser.isLaunching else { return }
        if let ctx = activeChooserContext {
            let plan = RoutePlanner.evaluate(
                for: ctx.url,
                profiles: ctx.profiles,
                ruleStore: ruleStore,
                guardSettings: guardSettings,
                seenDomainStore: seenDomainStore,
                phishingGuard: phishingGuard,
                smartPicksStore: smartPicksStore,
                sourceApp: ctx.sourceApp
            )
            let promotionsForDisplay: [PromotedProfile] = (plan.guardAssessment.level == .danger || ctx.isFailedAutoRoute)
                ? []
                : plan.promotedProfiles
            let destinations = DestinationPresentation.destinations(
                for: ctx.url,
                profiles: ctx.profiles,
                resolvedDestination: plan.destination,
                alreadyOrdered: ctx.alreadyOrdered,
                promotedProfiles: promotionsForDisplay,
                notionInstalled: notionAvailable
            )
            let effectivePromotions = Self.visiblePromotions(promotionsForDisplay, in: destinations)
            let issues = Self.chooserIssues(profileIssues: ctx.profileIssues, plan: plan)
            let onSettings: @MainActor () -> Void = { [weak self] in self?.showSettings() }
            let onChoose = makeChooseHandler(
                url: ctx.url,
                plan: plan,
                displayedDestinations: destinations,
                displayedPromotions: effectivePromotions,
                sourceApp: ctx.sourceApp,
                isFailedAutoRoute: ctx.isFailedAutoRoute
            )
            let onClosed: @MainActor (ChooserWindowController) -> Void = { [weak self] controller in
                self?.chooserDidClose(controller)
            }
            chooser.configure(
                url: ctx.url,
                destinations: destinations,
                issues: issues,
                promotedProfiles: effectivePromotions,
                sourceApp: ctx.sourceApp,
                guardAssessment: plan.guardAssessment,
                settings: onSettings,
                choose: onChoose,
                closed: onClosed
            )
            startDomainAgeCheckIfNeeded(for: plan.guardAssessment, controller: chooser)
        } else if let ctx = activeMailtoContext {
            let newAssessment = phishingGuard.evaluate(mailto: ctx.mailto, isEnabled: guardSettings.isEnabled)
            let onChoose: @MainActor (ChooserWindowController, MailtoDestination) -> Void = { [weak self] controller, dest in
                self?.launchMailto(ctx.mailto, in: dest, from: controller)
            }
            let onClosed: @MainActor (ChooserWindowController) -> Void = { [weak self] controller in
                self?.chooserDidClose(controller)
            }
            chooser.configure(
                mailto: ctx.mailto,
                destinations: ctx.destinations,
                sourceApp: ctx.sourceApp,
                guardAssessment: newAssessment,
                choose: onChoose,
                closed: onClosed
            )
        }
    }

    private func chooserDidClose(_ controller: ChooserWindowController) {
        activeGuardTask?.cancel()
        activeGuardTask = nil
        _ = launchGate.finish(controller.requestID)
        guard chooserController === controller else { return }
        chooserController = nil
        activeChooserContext = nil
        activeMailtoContext = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.presentNextIfNeeded()
            self.hideIfIdle()
        }
    }

    private func showLaunchError(_ error: Error, for controller: ChooserWindowController) {
        guard chooserController === controller, let window = controller.window else { return }
        NSAlert(error: error).beginSheetModal(for: window)
    }

    private func showNoBrowserError() {
        let alert = NSAlert()
        alert.messageText = "No supported browser is available"
        alert.informativeText = "Chrome, Edge, or Safari could not be found."
        alert.addButton(withTitle: "Close")
        alert.runModal()
        if pendingURLs.isEmpty { hideIfIdle() } else { presentNextIfNeeded() }
    }

    private func showNoMailAppError() {
        let alert = NSAlert()
        alert.messageText = "No supported email action is available"
        alert.informativeText = "No email address or supported mail app was found for this link."
        alert.addButton(withTitle: "Close")
        alert.runModal()
        if pendingURLs.isEmpty { hideIfIdle() } else { presentNextIfNeeded() }
    }

    private func availableProfilesWithMetrics() -> (snapshot: ProfileSnapshot, allCacheHits: Bool) {
        if let profileProvider { return (profileProvider(), false) }
        return ProfileCatalog.availableProfiles(using: profileCache)
    }

    @objc private func showSettings() {
        if let settingsController { settingsController.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return }
        chooserController?.hideForSettings()
        let controller = SettingsWindowController(
            store: ruleStore,
            profiles: availableProfilesWithMetrics().snapshot.profiles,
            guardSettings: guardSettings,
            historySettings: historySettings,
            smartPicksStore: smartPicksStore,
            linkHistoryStore: linkHistoryStore
        ) { [weak self] in
            guard let self else { return }
            self.settingsController = nil
            if let chooser = self.chooserController {
                self.reevaluateActiveChooserAfterSettings()
                NSApp.activate(ignoringOtherApps: true)
                chooser.resumeAfterSettings()
                if let error = self.deferredManualError { self.deferredManualError = nil; self.showLaunchError(error, for: chooser) }
            }
            else if let failure = self.deferredFailure {
                self.deferredFailure = nil
                let fallbackPlan = RoutePlan(
                    url: failure.url,
                    destination: failure.plan.destination,
                    matchedRule: failure.plan.matchedRule,
                    autoRouteProfile: nil,
                    issue: failure.plan.issue,
                    guardAssessment: failure.plan.guardAssessment,
                    pausedByGuard: failure.plan.pausedByGuard,
                    promotedProfiles: [],
                    promotionSource: nil,
                    smartMatchKind: nil,
                    isNotionPage: failure.plan.isNotionPage,
                    rulesMs: failure.plan.rulesMs,
                    guardMs: failure.plan.guardMs
                )
                self.presentChooser(
                    failure.url,
                    profiles: failure.profiles,
                    issues: failure.issues,
                    profileIssues: failure.issues,
                    plan: fallbackPlan,
                    sourceApp: failure.sourceApp,
                    alreadyOrdered: self.profileProvider == nil,
                    isFailedAutoRoute: true
                )
            } else { self.presentNextIfNeeded(); self.hideIfIdle() }
        }
        settingsController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Stay resident when idle: a cold launch per link costs ~0.5 s. Hiding hands focus back to the previous app.
    private func hideIfIdle() {
        if focusHandedToBrowser { focusHandedToBrowser = false; return }  // The browser takes focus; hiding would hand it elsewhere.
        if fallbackObserver == nil && mailtoObserver == nil && chooserController == nil && entryController == nil && settingsController == nil && automaticURL == nil && pendingURLs.isEmpty { NSApp.hide(nil) }
    }

    private func installMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Browser Chooser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu
    }
}

@MainActor
private enum LaunchMetrics {
    static var pendingOrderOutMs: Double = 0

    static func consumeOrderOutMs() -> Double {
        let value = pendingOrderOutMs
        pendingOrderOutMs = 0
        return value
    }
}

private final class LaunchTimingState: @unchecked Sendable {
    private let lock = NSLock()
    private var afterSpawn: UInt64 = 0
    private var dispatchMs: Double = 0
    private var activateMs: Double = 0

    func record(afterSpawn: UInt64, dispatchMs: Double, activateMs: Double) {
        lock.lock()
        self.afterSpawn = afterSpawn
        self.dispatchMs = dispatchMs
        self.activateMs = activateMs
        lock.unlock()
    }

    func snapshot() -> (afterSpawn: UInt64, dispatchMs: Double, activateMs: Double) {
        lock.lock()
        let result = (afterSpawn, dispatchMs, activateMs)
        lock.unlock()
        return result
    }
}

enum DestinationLauncher {
    @MainActor static func open(_ url: URL, in destination: ChooserDestination,
                                browserOpener: AppDelegate.OpenBrowser, notionOpener: AppDelegate.OpenNotion,
                                completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        switch destination {
        case .notion: notionOpener(url, completion)
        case .browser(let profile): browserOpener(url, profile, completion)
        }
    }
}

enum BrowserLaunchError: LocalizedError {
    case couldNotStart(String)
    case exited(Int32)

    var errorDescription: String? {
        switch self {
        case .couldNotStart(let message): "Could not start the browser: \(message)"
        case .exited(let status): "The browser launcher exited with status \(status). Please choose again."
        }
    }
}

enum BrowserLauncher {
    @MainActor static func isAvailable(_ profile: BrowserProfile) -> Bool {
        AppAssetCache.shared.isAvailable(bundleIdentifier: profile.browser.bundleIdentifier)
    }

    @MainActor static func open(_ url: URL, in profile: BrowserProfile, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        let timer = PerfTimer.shared
        let tStart = timer.now()
        let orderOutMs = LaunchMetrics.consumeOrderOutMs()
        let bundleID = profile.browser.bundleIdentifier

        if profile.browser == .safari, let safariURL = AppAssetCache.shared.appURL(forBundleIdentifier: bundleID) {
            let tActStart = timer.now()
            if #available(macOS 14.0, *) { NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID) }
            let tActEnd = timer.now()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            let tDispatchEnd = timer.now()
            NSWorkspace.shared.open([url], withApplicationAt: safariURL, configuration: configuration) { _, error in
                Task { @MainActor in
                    let tComplete = timer.now()
                    timer.recordLaunch(
                        target: .safariWorkspace,
                        orderOutMs: orderOutMs,
                        dispatchMs: PerfTimer.ms(from: tStart, to: tDispatchEnd),
                        activateMs: PerfTimer.ms(from: tActStart, to: tActEnd),
                        completeMs: PerfTimer.ms(from: tDispatchEnd, to: tComplete),
                        totalMs: PerfTimer.ms(from: tStart, to: tComplete),
                        status: error == nil ? 0 : 1
                    )
                    if let error { completion(.failure(error)) }
                    else { completion(.success(())) }
                }
            }
            return
        }

        let running = profile.browser == .safari ? nil : NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let request = BrowserLaunchRequest(url: url, profile: profile, runningExecutable: running?.executableURL?.path)
        let target: PerfTimer.LaunchTarget = profile.browser == .safari ? .safariProcess : (running != nil ? .chromiumRunning : .chromiumCold)

        let tYieldStart = timer.now()
        if let running {
            if #available(macOS 14.0, *) { NSApp.yieldActivation(to: running) }
        } else {
            if #available(macOS 14.0, *) { NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID) }
        }
        let yieldMs = PerfTimer.ms(from: tYieldStart, to: timer.now())

        let timingState = LaunchTimingState()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: request.executablePath)
        task.arguments = request.arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { process in
            DispatchQueue.main.async {
                let tComplete = timer.now()
                let timings = timingState.snapshot()
                if process.terminationStatus == 0 {
                    if let running {
                        if #available(macOS 14.0, *) { running.activate() }
                        else { running.activate(options: .activateIgnoringOtherApps) }
                    }
                    timer.recordLaunch(
                        target: target,
                        orderOutMs: orderOutMs,
                        dispatchMs: timings.dispatchMs,
                        activateMs: timings.activateMs,
                        completeMs: PerfTimer.ms(from: timings.afterSpawn, to: tComplete),
                        totalMs: PerfTimer.ms(from: tStart, to: tComplete),
                        status: 0
                    )
                    completion(.success(()))
                } else {
                    timer.recordLaunch(
                        target: target,
                        orderOutMs: orderOutMs,
                        dispatchMs: timings.dispatchMs,
                        activateMs: timings.activateMs,
                        completeMs: PerfTimer.ms(from: timings.afterSpawn, to: tComplete),
                        totalMs: PerfTimer.ms(from: tStart, to: tComplete),
                        status: process.terminationStatus
                    )
                    completion(.failure(BrowserLaunchError.exited(process.terminationStatus)))
                }
            }
        }
        do {
            try task.run()
            let tAfterRun = timer.now()
            var activateMs = yieldMs
            if let running {
                let tActStart = timer.now()
                if #available(macOS 14.0, *) { running.activate() }
                else { running.activate(options: .activateIgnoringOtherApps) }
                activateMs += PerfTimer.ms(from: tActStart, to: timer.now())
            }
            timingState.record(
                afterSpawn: tAfterRun,
                dispatchMs: PerfTimer.ms(from: tStart, to: tAfterRun),
                activateMs: activateMs
            )
        } catch {
            completion(.failure(BrowserLaunchError.couldNotStart(error.localizedDescription)))
        }
    }
}

struct NotionLaunchRequest: Equatable {
    let bundleIdentifier = "notion.id"
    let url: URL

    init?(url: URL) {
        guard DestinationPresentation.isNotionPage(url) else { return nil }
        self.url = url
    }
}

enum NotionLauncher {
    static let bundleIdentifier = "notion.id"

    @MainActor static func isAvailable() -> Bool {
        AppAssetCache.shared.isAvailable(bundleIdentifier: bundleIdentifier)
    }

    @MainActor static func open(_ url: URL, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        let timer = PerfTimer.shared
        let tStart = timer.now()
        let orderOutMs = LaunchMetrics.consumeOrderOutMs()
        guard let request = NotionLaunchRequest(url: url),
              let appURL = AppAssetCache.shared.appURL(forBundleIdentifier: bundleIdentifier) else {
            completion(.failure(BrowserLaunchError.couldNotStart("Notion is unavailable for this link")))
            return
        }
        let tActStart = timer.now()
        if #available(macOS 14.0, *) { NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleIdentifier) }
        let tActEnd = timer.now()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let tDispatchEnd = timer.now()
        NSWorkspace.shared.open([request.url], withApplicationAt: appURL, configuration: configuration) { _, error in
            Task { @MainActor in
                let tComplete = timer.now()
                timer.recordLaunch(
                    target: .notionWorkspace,
                    orderOutMs: orderOutMs,
                    dispatchMs: PerfTimer.ms(from: tStart, to: tDispatchEnd),
                    activateMs: PerfTimer.ms(from: tActStart, to: tActEnd),
                    completeMs: PerfTimer.ms(from: tDispatchEnd, to: tComplete),
                    totalMs: PerfTimer.ms(from: tStart, to: tComplete),
                    status: error == nil ? 0 : 1
                )
                if let error { completion(.failure(error)) }
                else { completion(.success(())) }
            }
        }
    }
}
