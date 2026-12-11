import AppKit
import Foundation

@main
struct BrowserChooserMain {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    typealias ProfileSnapshot = (profiles: [BrowserProfile], issues: [String])
    typealias OpenBrowser = @MainActor (URL, BrowserProfile, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    typealias OpenNotion = @MainActor (URL, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    private var pendingURLs = URLQueue()
    private var chooserController: ChooserWindowController?
    private var entryController: URLEntryWindowController?
    private var settingsController: SettingsWindowController?
    private var launchGate = LaunchRequestGate()
    private let ruleStore: RoutingRuleStore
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
    private var automaticURL: URL?
    private var deferredFailure: (url: URL, profiles: [BrowserProfile], issues: [String])?
    private var deferredManualError: Error?
    private var focusHandedToBrowser = false

    init(ruleStore: RoutingRuleStore = RoutingRuleStore(),
         profileProvider: (@MainActor () -> ProfileSnapshot)? = nil,
         browserOpener: @escaping OpenBrowser = BrowserLauncher.open,
         notionOpener: @escaping OpenNotion = NotionLauncher.open,
         notionAvailable: @escaping @MainActor () -> Bool = NotionLauncher.isAvailable,
         fallbackObserver: (@MainActor (URL, [String]) -> Void)? = nil,
         mailtoAvailabilityProvider: @escaping @MainActor () -> MailtoAvailability = { MailtoAvailability.detect() },
         mailtoAppOpener: @escaping MailtoLauncher.OpenWithApp = MailtoLauncher.openWithApp,
         pasteboardWriter: @escaping MailtoLauncher.WritePasteboard = MailtoLauncher.writePasteboard,
         mailtoObserver: (@MainActor (MailtoLink, [MailtoDestination]) -> Void)? = nil,
         copyFeedbackDelay: TimeInterval = 0.25) {
        self.ruleStore = ruleStore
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
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Stay warm between links. Without this, macOS quits a windowless app within seconds.
        ProcessInfo.processInfo.disableAutomaticTermination("Waiting for the next link")
        installMenu()
        let args = CommandLine.arguments
        if args.contains("--settings") { showSettings(); return }
        if let index = args.firstIndex(of: "--add-rule") {
            guard let request = AddRuleArguments.parse(Array(args.dropFirst(index + 1))) else {
                fputs("Usage: --add-rule HOST [--path-prefix /path | --url-domain] --profile browser:directory\n", stderr)
                exit(2)
            }
            let profiles = availableProfiles().profiles
            let requestedRule = RoutingRule(host: request.host, profileID: request.profileID, pathPrefix: request.pathPrefix, matchKind: request.matchKind)
            guard let profile = RuleRouting.availableProfile(for: requestedRule, profiles: profiles) else {
                fputs("Unavailable profile\n", stderr); exit(2)
            }
            var rules = ruleStore.load().filter { $0.id != requestedRule.id }
            rules.append(RoutingRule(host: request.host, profileID: profile.id, pathPrefix: request.pathPrefix, matchKind: request.matchKind))
            do { try ruleStore.save(rules); print("Saved \(request.host)\(request.pathPrefix ?? "") → \(profile.id)") }
            catch { fputs("Cannot save rule: \(error.localizedDescription)\n", stderr); exit(2) }
            NSApp.terminate(nil); return
        }
        if let index = args.firstIndex(of: "--explain-route"), args.count > index + 1 {
            guard let url = URLRouter.validatedIncomingURL(from: ["BrowserChooser", args[index + 1]]) else { fputs("Invalid web URL, mailto link, or local HTML file\n", stderr); exit(2) }
            if MailtoLink.parse(url) != nil {
                print("mailto → mailto chooser")
                NSApp.terminate(nil); return
            }
            let profiles = availableProfiles().profiles
            let decision = routeDecision(for: url, profiles: profiles)
            let destination = SafeLinkRouting.destination(for: url)
            let label = destination.map { URLRouter.hostLabel(for: $0.url) + ($0.isSafeLink ? " (via Safe Link)" : "") } ?? URLRouter.hostLabel(for: url)
            if let profile = decision.profile {
                print("\(label) → \(profile.id)")
            } else if let issue = decision.issue {
                print("\(label) → chooser (\(issue))")
            } else if !decision.matchedRule, let hint = ProfileHints.suggestedProfileID(for: url, profiles: profiles) {
                print("\(label) → chooser (suggested: \(hint))")
            } else {
                print("\(label) → chooser")
            }
            NSApp.terminate(nil); return
        }
        if let url = URLRouter.validatedIncomingURL(from: CommandLine.arguments) {
            enqueue(url)
        } else if !args.contains("--background") {  // The login agent starts it quietly to keep it warm.
            DispatchQueue.main.async { [weak self] in self?.presentEntryIfNeeded() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let validated = URLRouter.validatedIncomingURL(url) { enqueue(validated) }
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        for filename in filenames {
            if let url = URLRouter.validatedIncomingURL(from: ["BrowserChooser", filename]) { enqueue(url) }
        }
        sender.reply(toOpenOrPrint: .success)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { presentEntryIfNeeded() }
        return false
    }

    private func enqueue(_ url: URL?) {
        guard let url else { return }
        pendingURLs.enqueue(url)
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
        guard chooserController == nil, automaticURL == nil, settingsController == nil, let url = pendingURLs.dequeue() else { return }
        if let mailto = MailtoLink.parse(url) {
            presentMailtoChooser(mailto)
            return
        }
        let available = availableProfiles()
        let decision = routeDecision(for: url, profiles: available.profiles)
        if let profile = decision.profile {
            automaticURL = url
            let id = UUID()
            guard launchGate.begin(id) else { automaticURL = nil; pendingURLs.enqueue(url); return }
            browserOpener(url, profile) { [weak self] result in
                guard let self, self.launchGate.isActive(id), self.automaticURL == url else { return }
                _ = self.launchGate.finish(id)
                self.automaticURL = nil
                switch result {
                case .success: self.focusHandedToBrowser = true; self.presentNextIfNeeded(); self.hideIfIdle()
                case .failure(let error):
                    let issues = available.issues + [error.localizedDescription]
                    if self.settingsController != nil { self.deferredFailure = (url, available.profiles, issues) }
                    else { self.presentChooser(url, profiles: available.profiles, issues: issues, suggestedProfileID: nil) }
                }
            }
            return
        }
        let suggestedProfileID = decision.matchedRule ? nil : ProfileHints.suggestedProfileID(for: url, profiles: available.profiles)
        presentChooser(url, profiles: available.profiles, issues: available.issues + (decision.issue.map { [$0] } ?? []), suggestedProfileID: suggestedProfileID)
    }

    private func presentMailtoChooser(_ mailto: MailtoLink) {
        let destinations = MailtoPresentation.destinations(for: mailto, availability: mailtoAvailabilityProvider())
        if let mailtoObserver { mailtoObserver(mailto, destinations); return }
        guard !destinations.isEmpty else { showNoMailAppError(); return }
        let controller = ChooserWindowController(
            mailto: mailto,
            destinations: destinations,
            choose: { [weak self] controller, destination in self?.launchMailto(mailto, in: destination, from: controller) },
            closed: { [weak self] controller in self?.chooserDidClose(controller) }
        )
        chooserController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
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
                guard let self, let controller, self.chooserController === controller, self.launchGate.isActive(requestID) else { return }
                if self.copyFeedbackDelay > 0 {
                    controller.showCopiedFeedback(at: 0)
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.copyFeedbackDelay) { [weak self, weak controller] in
                        guard let self, let controller, self.chooserController === controller else { return }
                        controller.close()
                    }
                } else {
                    controller.close()
                }
            }
            return
        }

        controller.window?.orderOut(nil)
        MailtoLauncher.open(mailto, in: destination, browserOpener: browserOpener,
                            appOpener: mailtoAppOpener, pasteboardWriter: pasteboardWriter) { [weak self] result in
            guard let self,
                  self.chooserController === controller,
                  self.launchGate.isActive(requestID) else { return }
            switch result {
            case .success:
                self.focusHandedToBrowser = true
                controller.close()
            case .failure(let error):
                _ = self.launchGate.finish(requestID)
                controller.finishLaunch()
                controller.showWindow(nil)
                self.showLaunchError(error, for: controller)
            }
        }
    }

    private func presentChooser(_ url: URL, profiles: [BrowserProfile], issues: [String], suggestedProfileID: String? = nil) {
        if let fallbackObserver { fallbackObserver(url, issues); return }
        let destinations = DestinationPresentation.destinations(for: url, profiles: profiles, notionInstalled: notionAvailable(), suggestedProfileID: suggestedProfileID)
        guard !destinations.isEmpty else { showNoBrowserError(); return }
        let effectiveSuggestion: String? = {
            guard let suggestedProfileID,
                  case .browser(let first) = destinations.first,
                  first.id == suggestedProfileID else { return nil }
            return suggestedProfileID
        }()
        let controller = ChooserWindowController(
            url: url, destinations: destinations, issues: issues,
            suggestedProfileID: effectiveSuggestion,
            settings: { [weak self] in self?.showSettings() },
            choose: { [weak self] controller, destination in self?.launch(url, in: destination, from: controller) },
            closed: { [weak self] controller in self?.chooserDidClose(controller) }
        )
        chooserController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func launch(_ url: URL, in destination: ChooserDestination, from controller: ChooserWindowController) {
        guard chooserController === controller, controller.beginLaunch() else { return }
        guard launchGate.begin(controller.requestID) else {
            controller.finishLaunch()
            return
        }
        let requestID = controller.requestID
        controller.window?.orderOut(nil)  // Feels instant; the window comes back only if the launch fails.
        let completion: @MainActor (Result<Void, Error>) -> Void = { [weak self] result in
            guard let self,
                  self.chooserController === controller,
                  self.launchGate.isActive(requestID) else { return }
            switch result {
            case .success: self.focusHandedToBrowser = true; controller.close()
            case .failure(let error):
                _ = self.launchGate.finish(requestID)
                controller.finishLaunch()
                controller.showWindow(nil)
                if self.settingsController != nil { self.deferredManualError = error }
                else { self.showLaunchError(error, for: controller) }
            }
        }
        DestinationLauncher.open(url, in: destination, browserOpener: browserOpener, notionOpener: notionOpener, completion: completion)
    }

    private func chooserDidClose(_ controller: ChooserWindowController) {
        _ = launchGate.finish(controller.requestID)
        guard chooserController === controller else { return }
        chooserController = nil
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

    private func availableProfiles() -> (profiles: [BrowserProfile], issues: [String]) {
        if let profileProvider { return profileProvider() }
        let discovery = ProfileDiscovery()
        var profiles: [BrowserProfile] = []
        var issues: [String] = []
        for browser in [BrowserKind.chrome, .edge] {
            let result = discovery.inspect(browser)
            if let issue = result.issue { issues.append(issue) }
            if BrowserLauncher.isAvailable(BrowserProfile(browser: browser, directory: nil, name: browser.displayName)) { profiles += result.profiles }
            else { issues.append("\(browser.displayName): app was not found by macOS") }
        }
        let safari = BrowserProfile(browser: .safari, directory: nil, name: "Safari")
        if BrowserLauncher.isAvailable(safari) { profiles.append(safari) }
        return (ProfilePresentation.ordered(profiles), issues)
    }

    private func routeDecision(for url: URL, profiles: [BrowserProfile]) -> (profile: BrowserProfile?, issue: String?, matchedRule: Bool) {
        if url.isFileURL || MailtoLink.parse(url) != nil { return (nil, nil, false) }
        // Notion page links need an account choice. A saved browser route would hide that choice.
        if let destination = SafeLinkRouting.destination(for: url), DestinationPresentation.isNotionPage(destination.url) {
            let hasSavedRoute = RuleRouting.matchingRule(for: destination.url, in: ruleStore.load()) != nil
            return (nil, hasSavedRoute ? "Choose Notion or a browser for this page. Its saved route is paused." : nil, hasSavedRoute)
        }
        guard let destination = SafeLinkRouting.destination(for: url),
              let rule = RuleRouting.matchingRule(for: destination.url, in: ruleStore.load()) else { return (nil, nil, false) }
        guard let profile = RuleRouting.availableProfile(for: rule, profiles: profiles) else {
            return (nil, "Saved route unavailable for \(rule.host). Choose a browser or update Settings.", true)
        }
        return (profile, nil, true)
    }

    @objc private func showSettings() {
        if let settingsController { settingsController.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return }
        chooserController?.hideForSettings()
        let controller = SettingsWindowController(store: ruleStore, profiles: availableProfiles().profiles) { [weak self] in
            guard let self else { return }
            self.settingsController = nil
            if let chooser = self.chooserController {
                chooser.resumeAfterSettings()
                NSApp.activate(ignoringOtherApps: true)
                if let error = self.deferredManualError { self.deferredManualError = nil; self.showLaunchError(error, for: chooser) }
            }
            else if let failure = self.deferredFailure {
                self.deferredFailure = nil
                self.presentChooser(failure.url, profiles: failure.profiles, issues: failure.issues)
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
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: profile.browser.bundleIdentifier) != nil
    }

    @MainActor static func open(_ url: URL, in profile: BrowserProfile, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        let bundleID = profile.browser.bundleIdentifier
        let running = profile.browser == .safari ? nil : NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let request = BrowserLaunchRequest(url: url, profile: profile, runningExecutable: running?.executableURL?.path)
        if #available(macOS 14.0, *) { NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID) }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: request.executablePath)
        task.arguments = request.arguments
        task.terminationHandler = { process in
            DispatchQueue.main.async {
                if process.terminationStatus == 0 { running?.activate(); completion(.success(())) }
                else { completion(.failure(BrowserLaunchError.exited(process.terminationStatus))) }
            }
        }
        do { try task.run() }
        catch { completion(.failure(BrowserLaunchError.couldNotStart(error.localizedDescription))) }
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
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    @MainActor static func open(_ url: URL, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        guard let request = NotionLaunchRequest(url: url),
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            completion(.failure(BrowserLaunchError.couldNotStart("Notion is unavailable for this link")))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([request.url], withApplicationAt: appURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error { completion(.failure(error)) }
                else { completion(.success(())) }
            }
        }
    }
}
