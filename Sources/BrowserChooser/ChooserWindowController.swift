import AppKit
import Foundation

@MainActor
final class ChooserWindowController: NSWindowController {
    private(set) var requestID = UUID()
    private var choose: @MainActor (ChooserWindowController, ChooserDestination) -> Void
    private var closed: @MainActor (ChooserWindowController) -> Void
    private var settings: @MainActor () -> Void
    private let chooserView: ChooserView
    private var lastContentSize: NSSize
    private var isLaunching = false
    private var isShowingSettings = false
    private var isPresented: Bool

    convenience init(
        url: URL,
        destinations: [ChooserDestination],
        issues: [String],
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        self.init(
            initialURL: url,
            initialDestinations: destinations,
            issues: issues,
            isPresented: true,
            settings: settings,
            choose: choose,
            closed: closed
        )
    }

    convenience init(prewarmedDestinations destinations: [ChooserDestination]) {
        self.init(
            initialURL: URL(string: "https://example.com")!,
            initialDestinations: destinations,
            issues: [],
            isPresented: false,
            settings: {},
            choose: { _, _ in },
            closed: { _ in }
        )
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    private init(
        initialURL: URL,
        initialDestinations: [ChooserDestination],
        issues: [String],
        isPresented: Bool,
        settings: @escaping @MainActor () -> Void,
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        self.choose = choose
        self.closed = closed
        self.settings = settings
        self.isPresented = isPresented
        self.lastContentSize = ChooserView.contentSize(for: initialDestinations.count)

        let window = ChooserPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.title = "Choose a browser"

        var onSettings: (@MainActor () -> Void)?
        var onChoose: (@MainActor (ChooserDestination) -> Void)?
        let viewController = ChooserView(
            url: initialURL,
            destinations: initialDestinations,
            issues: issues,
            settings: { onSettings?() },
            choose: { destination in onChoose?(destination) }
        )
        self.chooserView = viewController

        super.init(window: window)

        onSettings = { [weak self] in self?.openSettings() }
        onChoose = { [weak self] destination in
            guard let self else { return }
            self.choose(self, destination)
        }
        viewController.dismissWindow = { [weak self] in self?.dismiss() }

        window.delegate = self
        window.contentViewController = viewController
        window.setContentSize(lastContentSize)
        if isPresented {
            updateFrameNearPointer(sizeChanged: false)
        }
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        url: URL,
        destinations: [ChooserDestination],
        issues: [String],
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        requestID = UUID()
        isLaunching = false
        isShowingSettings = false
        isPresented = true
        self.settings = settings
        self.choose = choose
        self.closed = closed

        chooserView.configure(url: url, destinations: destinations, issues: issues)

        let newSize = ChooserView.contentSize(for: destinations.count)
        let sizeChanged = newSize != lastContentSize
        if sizeChanged {
            window?.setContentSize(newSize)
            lastContentSize = newSize
        }
        updateFrameNearPointer(sizeChanged: sizeChanged)
    }

    func present() {
        chooserView.activateKeyMonitor()
        window?.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard isPresented else { return }
        isPresented = false
        isLaunching = false
        isShowingSettings = false
        chooserView.deactivateKeyMonitor()
        window?.orderOut(nil)
        closed(self)
    }

    func beginLaunch() -> Bool {
        guard !isLaunching else { return false }
        isLaunching = true
        chooserView.deactivateKeyMonitor()
        return true
    }

    func finishLaunch() { isLaunching = false }
    private func openSettings() { settings() }

    func hideForSettings() {
        isShowingSettings = true
        chooserView.deactivateKeyMonitor()
        window?.orderOut(nil)
    }

    func resumeAfterSettings() {
        isShowingSettings = false
        present()
    }

    var shouldCloseOnResignKey: Bool {
        isPresented && !isLaunching && !isShowingSettings && window?.attachedSheet == nil
    }

    private func updateFrameNearPointer(sizeChanged: Bool) {
        guard let window else { return }
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main ?? NSScreen.screens.first {
            window.setFrame(ChooserPlacement.frame(for: window.frame.size, near: pointer, in: screen.visibleFrame), display: false)
        }
        if sizeChanged {
            window.invalidateShadow()
        }
    }
}

private final class ChooserPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing bufferingType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: bufferingType, defer: flag)
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }
}

enum ChooserPlacement {
    static func frame(for size: NSSize, near pointer: NSPoint, in visibleFrame: NSRect) -> NSRect {
        let margin: CGFloat = 12
        let width = min(size.width, max(0, visibleFrame.width - 2 * margin))
        let height = min(size.height, max(0, visibleFrame.height - 2 * margin))
        let right = pointer.x + margin
        let left = pointer.x - margin - width
        let below = pointer.y - margin - height
        let above = pointer.y + margin
        let x = right + width <= visibleFrame.maxX - margin ? right : left
        let y = below >= visibleFrame.minY + margin ? below : above
        return NSRect(
            x: min(max(x, visibleFrame.minX + margin), visibleFrame.maxX - margin - width),
            y: min(max(y, visibleFrame.minY + margin), visibleFrame.maxY - margin - height),
            width: width, height: height
        )
    }
}

extension ChooserWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) { dismiss() }

    func windowDidResignKey(_ notification: Notification) {
        if shouldCloseOnResignKey { dismiss() }
    }
}

@MainActor
final class ChooserView: NSViewController {
    static let width: CGFloat = 296
    static let rowHeight: CGFloat = 32
    static let footerHeight: CGFloat = 29
    static let listPadding: CGFloat = 12

    static func contentSize(for profileCount: Int) -> NSSize {
        NSSize(width: width, height: CGFloat(min(profileCount, 7)) * rowHeight + listPadding + footerHeight)
    }

    private var destinations: [ChooserDestination] = []
    private let choose: @MainActor (ChooserDestination) -> Void
    private let settings: @MainActor () -> Void
    var dismissWindow: (@MainActor () -> Void)?
    private var keyMonitor: Any?
    private var rowPool: [ChooserRowButton] = []
    private var activeRows: [ChooserRowButton] = []
    private var activeWidthConstraints: [ObjectIdentifier: NSLayoutConstraint] = [:]

    private let list = FlippedStackView()
    private let scroll = NSScrollView()
    private let host = NSTextField(labelWithString: "")
    private let warning = NSTextField(labelWithString: "⚠")

    init(
        url: URL,
        destinations: [ChooserDestination],
        issues: [String],
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserDestination) -> Void
    ) {
        self.choose = choose
        self.settings = settings
        super.init(nibName: nil, bundle: nil)

        let background = NSView()
        background.wantsLayer = true
        background.layer?.cornerRadius = 13
        background.layer?.masksToBounds = true
        background.layer?.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 0.98).cgColor
        view = background

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.edgeInsets = NSEdgeInsets(top: 6, left: 7, bottom: 6, right: 7)
        list.translatesAutoresizingMaskIntoConstraints = false

        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = list
        background.addSubview(scroll)

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(divider)

        host.font = .systemFont(ofSize: 11, weight: .medium)
        host.textColor = NSColor(calibratedWhite: 0.66, alpha: 1)
        host.alignment = .center
        host.lineBreakMode = .byTruncatingMiddle
        host.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(host)

        let settingsButton = NSButton(title: "⚙", target: self, action: #selector(openSettings))
        settingsButton.isBordered = false
        settingsButton.font = .systemFont(ofSize: 15)
        settingsButton.toolTip = "Routing settings"
        settingsButton.setAccessibilityLabel("Routing settings")
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(settingsButton)

        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemYellow
        warning.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(warning)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: background.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            divider.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 7),
            divider.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -7),
            divider.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -Self.footerHeight),
            divider.heightAnchor.constraint(equalToConstant: 1),
            warning.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            warning.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            host.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 30),
            host.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -30),
            host.centerYAnchor.constraint(equalTo: background.bottomAnchor, constant: -Self.footerHeight / 2),
            settingsButton.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -8),
            settingsButton.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 24)
        ])

        configure(url: url, destinations: destinations, issues: issues)
    }

    required init?(coder: NSCoder) { nil }

    func configure(url: URL, destinations: [ChooserDestination], issues: [String]) {
        host.stringValue = URLRouter.hostLabel(for: url)
        host.toolTip = ([url.absoluteString] + issues).joined(separator: "\n")
        warning.isHidden = issues.isEmpty
        warning.toolTip = issues.isEmpty ? nil : issues.joined(separator: "\n")
        scroll.hasVerticalScroller = destinations.count > 7

        if destinations == self.destinations && activeRows.count == destinations.count {
            for (index, row) in activeRows.enumerated() {
                row.isSelectedRow = index == 0
            }
            resetScrollToTop()
            return
        }

        self.destinations = destinations
        while activeRows.count > destinations.count {
            let row = activeRows.removeLast()
            if let constraint = activeWidthConstraints.removeValue(forKey: ObjectIdentifier(row)) {
                constraint.isActive = false
            }
            list.removeArrangedSubview(row)
            row.removeFromSuperview()
            rowPool.append(row)
        }

        while activeRows.count < destinations.count {
            let row = rowPool.popLast() ?? makeRowButton()
            list.addArrangedSubview(row)
            let widthConstraint = row.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -14)
            widthConstraint.isActive = true
            activeWidthConstraints[ObjectIdentifier(row)] = widthConstraint
            activeRows.append(row)
        }

        for (index, destination) in destinations.enumerated() {
            let row = activeRows[index]
            row.tag = index
            row.configure(destination: destination, shortcut: index < 9 ? index + 1 : nil)
            row.isSelectedRow = index == 0
        }
        resetScrollToTop()
    }

    func activateKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.view.window === NSApp.keyWindow, self.view.window?.attachedSheet == nil else { return event }
            if event.keyCode == 53 {
                if let dismissWindow = self.dismissWindow {
                    dismissWindow()
                } else {
                    self.view.window?.close()
                }
                return nil
            }
            if let text = event.characters, let number = Int(text), (1...min(9, self.destinations.count)).contains(number) {
                self.choose(self.destinations[number - 1])
                return nil
            }
            return event
        }
    }

    func deactivateKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        activateKeyMonitor()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        deactivateKeyMonitor()
    }

    private func makeRowButton() -> ChooserRowButton {
        let row = ChooserRowButton()
        row.target = self
        row.action = #selector(selectProfile(_:))
        row.onHover = { [weak self, weak row] in
            guard let self, let row else { return }
            for item in self.activeRows { item.isSelectedRow = item === row }
        }
        return row
    }

    private func resetScrollToTop() {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func selectProfile(_ sender: NSButton) { choose(destinations[sender.tag]) }
    @objc private func openSettings() { settings() }
}

private final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class ChooserRowButton: NSButton {
    var isSelectedRow = false { didSet { updateBackground() } }
    var onHover: (() -> Void)?

    private let number = NSTextField(labelWithString: "")
    private let browser = NSTextField(labelWithString: "")
    private let profileName = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var currentDestination: ChooserDestination?
    private var currentShortcut: Int?

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8
        translatesAutoresizingMaskIntoConstraints = false

        number.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        number.textColor = NSColor(calibratedWhite: 0.78, alpha: 1)
        number.alignment = .left
        number.identifier = NSUserInterfaceItemIdentifier("shortcut")
        number.translatesAutoresizingMaskIntoConstraints = false
        addSubview(number)

        browser.font = .systemFont(ofSize: 13, weight: .medium)
        browser.textColor = .white
        browser.alignment = .left
        browser.identifier = NSUserInterfaceItemIdentifier("browser")
        browser.translatesAutoresizingMaskIntoConstraints = false
        addSubview(browser)

        profileName.font = .systemFont(ofSize: 13, weight: .medium)
        profileName.textColor = .white
        profileName.alignment = .left
        profileName.lineBreakMode = .byTruncatingTail
        profileName.identifier = NSUserInterfaceItemIdentifier("profile")
        profileName.translatesAutoresizingMaskIntoConstraints = false
        addSubview(profileName)

        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ChooserView.rowHeight),
            number.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            number.centerYAnchor.constraint(equalTo: centerYAnchor),
            number.widthAnchor.constraint(equalToConstant: 20),
            browser.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 3),
            browser.centerYAnchor.constraint(equalTo: centerYAnchor),
            browser.widthAnchor.constraint(equalToConstant: 59),
            profileName.leadingAnchor.constraint(equalTo: browser.trailingAnchor, constant: 9),
            profileName.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -7),
            profileName.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20)
        ])
        updateBackground()
    }

    required init?(coder: NSCoder) { nil }

    func configure(destination: ChooserDestination, shortcut: Int?) {
        if currentDestination == destination && currentShortcut == shortcut && icon.image != nil {
            return
        }
        currentDestination = destination
        currentShortcut = shortcut
        toolTip = destination == .notion ? "Opens with accounts signed into Notion" : destination.displayName
        setAccessibilityLabel(destination.displayName)
        number.stringValue = shortcut.map { "\($0)." } ?? ""

        switch destination {
        case .notion:
            browser.stringValue = "Notion"
            profileName.stringValue = "App"
        case .browser(let profile):
            browser.stringValue = profile.browser.displayName
            profileName.stringValue = profile.browser == .safari ? "" : profile.menuName
        }

        let bundleID: String = switch destination {
        case .notion: "notion.id"
        case .browser(let profile): profile.browser.bundleIdentifier
        }
        icon.image = AppAssetCache.shared.icon(forBundleIdentifier: bundleID)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover?() }

    private func updateBackground() {
        layer?.backgroundColor = isSelectedRow ? NSColor(calibratedRed: 0.12, green: 0.35, blue: 0.83, alpha: 1).cgColor : NSColor.clear.cgColor
    }
}
