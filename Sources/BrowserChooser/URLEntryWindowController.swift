import AppKit
import Foundation

/// How the open window turns Browser Chooser on for web links. Tests pass a fake.
struct WebLinkSetup: Sendable {
    var handlesWebLinks: @MainActor () -> Bool
    var useForWebLinks: @MainActor (@escaping @MainActor (String?) -> Void) -> Void

    static let live = WebLinkSetup(
        handlesWebLinks: {
            guard let current = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com/")!) else {
                return false
            }
            return current.standardizedFileURL.path == Bundle.main.bundleURL.standardizedFileURL.path
        },
        useForWebLinks: { done in
            let app = Bundle.main.bundleURL
            NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { error in
                if let error {
                    DispatchQueue.main.async { MainActor.assumeIsolated { done(error.localizedDescription) } }
                    return
                }
                NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https") { error in
                    DispatchQueue.main.async { MainActor.assumeIsolated { done(error?.localizedDescription) } }
                }
            }
        }
    )
}

@MainActor
final class URLEntryWindowController: NSWindowController, NSWindowDelegate {
    private let submit: @MainActor (URL) -> Void
    private let closed: @MainActor (URLEntryWindowController) -> Void
    private let settings: @MainActor () -> Void
    private let setup: WebLinkSetup
    private let urlField = NSTextField()
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let setupError = NSTextField(wrappingLabelWithString: "")
    private let urlError = NSTextField(labelWithString: "Enter an http or https URL with a host.")
    private let useButton = NSButton(title: "Use this for web links", target: nil, action: nil)

    init(submit: @escaping @MainActor (URL) -> Void, settings: @escaping @MainActor () -> Void = {},
         closed: @escaping @MainActor (URLEntryWindowController) -> Void, setup: WebLinkSetup = .live) {
        self.submit = submit
        self.settings = settings
        self.closed = closed
        self.setup = setup
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 280),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Browser Chooser"
        window.center()
        super.init(window: window)
        window.delegate = self

        let content = NSView()
        // First-run setup. One button turns on web links. Trying a URL stays underneath.
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false

        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        heading.identifier = NSUserInterfaceItemIdentifier("setup-heading")
        heading.maximumNumberOfLines = 2
        heading.preferredMaxLayoutWidth = 440

        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        detail.identifier = NSUserInterfaceItemIdentifier("setup-detail")
        detail.maximumNumberOfLines = 3
        detail.preferredMaxLayoutWidth = 440

        useButton.bezelStyle = .rounded
        useButton.controlSize = .large
        useButton.font = .systemFont(ofSize: 13, weight: .semibold)
        useButton.target = self
        useButton.action = #selector(useForWebLinks)
        useButton.identifier = NSUserInterfaceItemIdentifier("setup-use-web-links")
        useButton.setAccessibilityLabel("Use this for web links")

        setupError.font = .systemFont(ofSize: 12)
        setupError.textColor = .systemRed
        setupError.identifier = NSUserInterfaceItemIdentifier("setup-error")
        setupError.maximumNumberOfLines = 3
        setupError.preferredMaxLayoutWidth = 440
        setupError.isHidden = true

        let tryLabel = NSTextField(labelWithString: "Try a link")
        tryLabel.font = .systemFont(ofSize: 13, weight: .medium)

        urlField.placeholderString = "https://example.com"
        urlField.target = self
        urlField.action = #selector(openURL)
        urlField.identifier = NSUserInterfaceItemIdentifier("setup-url-field")
        urlField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let openButton = NSButton(title: "Open chooser", target: self, action: #selector(openURL))
        openButton.bezelStyle = .rounded
        openButton.setContentHuggingPriority(.required, for: .horizontal)

        let tryRow = NSStackView(views: [urlField, openButton])
        tryRow.orientation = .horizontal
        tryRow.alignment = .centerY
        tryRow.spacing = 8

        urlError.textColor = .systemRed
        urlError.font = .systemFont(ofSize: 12)
        urlError.identifier = NSUserInterfaceItemIdentifier("setup-url-error")
        urlError.isHidden = true

        let settingsButton = NSButton(title: "Settings…", target: self, action: #selector(openSettings))
        settingsButton.bezelStyle = .rounded
        settingsButton.identifier = NSUserInterfaceItemIdentifier("setup-settings")

        for view in [heading, detail, useButton, setupError, tryLabel, tryRow, urlError, settingsButton] {
            stack.addArrangedSubview(view)
        }
        stack.setCustomSpacing(4, after: heading)
        stack.setCustomSpacing(14, after: setupError)
        stack.setCustomSpacing(6, after: tryLabel)
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            tryRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            setupError.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        window.contentView = content
        window.initialFirstResponder = urlField
        refreshSetup(error: nil)
        let height = max(220, content.fittingSize.height)
        window.setContentSize(NSSize(width: 480, height: height))
    }

    required init?(coder: NSCoder) { nil }

    @objc private func useForWebLinks() {
        useButton.isEnabled = false
        setup.useForWebLinks { [weak self] error in
            let apply = {
                self?.useButton.isEnabled = true
                self?.refreshSetup(error: error)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(apply)
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated(apply) }
            }
        }
    }

    private func refreshSetup(error: String?) {
        if setup.handlesWebLinks() {
            heading.stringValue = "You're set"
            detail.stringValue = "Click any link. Press a number to pick the browser."
            useButton.isHidden = true
        } else {
            heading.stringValue = "Links still open in your old browser"
            detail.stringValue = "One click. After that, every link asks which browser."
            useButton.isHidden = false
        }
        if let error, !error.isEmpty {
            setupError.stringValue = error
            setupError.isHidden = false
        } else {
            setupError.stringValue = ""
            setupError.isHidden = true
        }
    }

    @objc private func openURL() {
        guard let url = URLRouter.validatedWebURL(from: ["BrowserChooser", urlField.stringValue]) else {
            urlError.isHidden = false
            return
        }
        urlError.isHidden = true
        submit(url)
    }

    func windowWillClose(_ notification: Notification) { closed(self) }
    @objc private func openSettings() { settings() }
}
