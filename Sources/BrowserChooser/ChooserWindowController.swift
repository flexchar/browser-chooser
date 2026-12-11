import AppKit
import Foundation

@MainActor
final class ChooserWindowController: NSWindowController {
    let requestID = UUID()
    private let closed: @MainActor (ChooserWindowController) -> Void
    private let settings: @MainActor () -> Void
    private var chooserView: ChooserView?
    private var isLaunching = false
    private var isShowingSettings = false

    init(url: URL,
         destinations: [ChooserDestination],
         issues: [String],
         suggestedProfileID: String? = nil,
         settings: @escaping @MainActor () -> Void = {},
         choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
         closed: @escaping @MainActor (ChooserWindowController) -> Void) {
        self.closed = closed
        self.settings = settings
        let window = ChooserPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.title = "Choose a browser"
        super.init(window: window)
        window.delegate = self

        let footer = URLDisplayFormatter.footer(for: url, issues: issues)
        let rows: [ChooserRowItem] = destinations.map { destination in
            let isSuggested: Bool
            if case .browser(let profile) = destination, let suggestedProfileID {
                isSuggested = profile.id == suggestedProfileID
            } else {
                isSuggested = false
            }
            return .browser(destination, isSuggested: isSuggested)
        }
        let contentController = ChooserView(
            rows: rows,
            footer: footer,
            issues: issues,
            showSettingsButton: true,
            settings: { [weak self] in self?.openSettings() },
            selectIndex: { [weak self] index in
                guard let self, destinations.indices.contains(index) else { return }
                choose(self, destinations[index])
            }
        )
        self.chooserView = contentController
        window.contentViewController = contentController
        window.setContentSize(ChooserView.contentSize(for: destinations.count, hasDetailFooter: footer.hasDetailLine))
        positionWindowNearPointer(window)
    }

    init(mailto: MailtoLink,
         destinations: [MailtoDestination],
         choose: @escaping @MainActor (ChooserWindowController, MailtoDestination) -> Void,
         closed: @escaping @MainActor (ChooserWindowController) -> Void) {
        self.closed = closed
        self.settings = {}
        let window = ChooserPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.title = "Choose an email action"
        super.init(window: window)
        window.delegate = self

        let footer = URLDisplayFormatter.footer(for: mailto)
        let rows = destinations.map(ChooserRowItem.mailto)
        let contentController = ChooserView(
            rows: rows,
            footer: footer,
            issues: [],
            showSettingsButton: false,
            settings: {},
            selectIndex: { [weak self] index in
                guard let self, destinations.indices.contains(index) else { return }
                choose(self, destinations[index])
            }
        )
        self.chooserView = contentController
        window.contentViewController = contentController
        window.setContentSize(ChooserView.contentSize(for: destinations.count, hasDetailFooter: footer.hasDetailLine))
        positionWindowNearPointer(window)
    }

    required init?(coder: NSCoder) { nil }

    private func positionWindowNearPointer(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main ?? NSScreen.screens.first {
            window.setFrame(ChooserPlacement.frame(for: window.frame.size, near: pointer, in: screen.visibleFrame), display: false)
        }
    }

    func beginLaunch() -> Bool {
        guard !isLaunching else { return false }
        isLaunching = true
        return true
    }

    func finishLaunch() { isLaunching = false }
    func showCopiedFeedback(at index: Int = 0) { chooserView?.showCopiedFeedback(at: index) }
    func activateSelectedRow() { chooserView?.activateSelectedRow() }
    func activateRow(at index: Int) { chooserView?.activateRow(at: index) }
    private func openSettings() { settings() }
    func hideForSettings() { isShowingSettings = true; window?.orderOut(nil) }
    func resumeAfterSettings() { isShowingSettings = false; showWindow(nil) }
    var shouldCloseOnResignKey: Bool { !isLaunching && !isShowingSettings && window?.attachedSheet == nil }
}

private enum ChooserRowItem {
    case browser(ChooserDestination, isSuggested: Bool)
    case mailto(MailtoDestination)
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
        animationBehavior = .utilityWindow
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
    func windowWillClose(_ notification: Notification) { closed(self) }

    func windowDidResignKey(_ notification: Notification) {
        if shouldCloseOnResignKey { close() }
    }
}

@MainActor
final class ChooserView: NSViewController {
    static let width: CGFloat = 296
    static let rowHeight: CGFloat = 32
    static let footerHeight: CGFloat = 29
    static let twoLineFooterHeight: CGFloat = 44
    static let listPadding: CGFloat = 12

    static func contentSize(for profileCount: Int, hasDetailFooter: Bool = false) -> NSSize {
        let footer = hasDetailFooter ? twoLineFooterHeight : footerHeight
        return NSSize(width: width, height: CGFloat(min(profileCount, 7)) * rowHeight + listPadding + footer)
    }

    private let rowCount: Int
    private let selectIndex: @MainActor (Int) -> Void
    private let settings: @MainActor () -> Void
    private var keyMonitor: Any?
    private var rows: [ChooserRowButton] = []
    private var selectedIndex = 0

    fileprivate init(rows rowItems: [ChooserRowItem],
                     footer: FooterDisplay,
                     issues: [String],
                     showSettingsButton: Bool,
                     settings: @escaping @MainActor () -> Void,
                     selectIndex: @escaping @MainActor (Int) -> Void) {
        self.rowCount = rowItems.count
        self.selectIndex = selectIndex
        self.settings = settings
        super.init(nibName: nil, bundle: nil)

        let actualFooterHeight = footer.hasDetailLine ? Self.twoLineFooterHeight : Self.footerHeight

        let background = NSView()
        background.wantsLayer = true
        background.layer?.cornerRadius = 13
        background.layer?.masksToBounds = true
        background.layer?.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 0.98).cgColor
        view = background

        let list = FlippedStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.edgeInsets = NSEdgeInsets(top: 6, left: 7, bottom: 6, right: 7)
        list.translatesAutoresizingMaskIntoConstraints = false
        for (index, item) in rowItems.enumerated() {
            let row = ChooserRowButton(item: item, shortcut: index < 9 ? index + 1 : nil)
            row.tag = index
            row.target = self
            row.action = #selector(selectRow(_:))
            row.isSelectedRow = index == 0
            row.onHover = { [weak self] in
                self?.updateSelection(to: index)
            }
            list.addArrangedSubview(row)
            row.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            row.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -14).isActive = true
            rows.append(row)
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = rowItems.count > 7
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

        let footerContainer = NSView()
        footerContainer.toolTip = footer.tooltip
        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(footerContainer)

        let primaryLabel = Self.makePrimaryFooterLabel(for: footer)
        primaryLabel.identifier = NSUserInterfaceItemIdentifier("footer-primary")
        primaryLabel.toolTip = footer.tooltip
        primaryLabel.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(primaryLabel)

        let horizontalInset: CGFloat = (showSettingsButton || !issues.isEmpty) ? 30 : 12

        var constraints: [NSLayoutConstraint] = [
            scroll.topAnchor.constraint(equalTo: background.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            divider.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 7),
            divider.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -7),
            divider.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            footerContainer.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            footerContainer.heightAnchor.constraint(equalToConstant: actualFooterHeight),
            primaryLabel.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: horizontalInset),
            primaryLabel.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -horizontalInset)
        ]

        if let detail = footer.detail {
            let detailLabel = NSTextField(labelWithString: detail)
            detailLabel.font = .systemFont(ofSize: 10, weight: .regular)
            detailLabel.textColor = NSColor(calibratedWhite: 0.56, alpha: 1)
            detailLabel.alignment = .center
            detailLabel.lineBreakMode = .byTruncatingMiddle
            detailLabel.maximumNumberOfLines = 1
            detailLabel.identifier = NSUserInterfaceItemIdentifier("footer-detail")
            detailLabel.toolTip = footer.tooltip
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            footerContainer.addSubview(detailLabel)

            constraints += [
                primaryLabel.topAnchor.constraint(equalTo: footerContainer.topAnchor, constant: 6),
                detailLabel.topAnchor.constraint(equalTo: primaryLabel.bottomAnchor, constant: 2),
                detailLabel.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: horizontalInset),
                detailLabel.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -horizontalInset)
            ]
        } else {
            constraints.append(primaryLabel.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor))
        }

        if showSettingsButton {
            let settingsButton = NSButton(title: "⚙", target: self, action: #selector(openSettings))
            settingsButton.isBordered = false
            settingsButton.font = .systemFont(ofSize: 15)
            settingsButton.toolTip = "Routing settings"
            settingsButton.setAccessibilityLabel("Routing settings")
            settingsButton.translatesAutoresizingMaskIntoConstraints = false
            footerContainer.addSubview(settingsButton)
            constraints += [
                settingsButton.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -8),
                settingsButton.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
                settingsButton.widthAnchor.constraint(equalToConstant: 24)
            ]
        }

        if !issues.isEmpty {
            let warning = NSTextField(labelWithString: "⚠")
            warning.font = .systemFont(ofSize: 11)
            warning.textColor = .systemYellow
            warning.toolTip = issues.joined(separator: "\n")
            warning.translatesAutoresizingMaskIntoConstraints = false
            footerContainer.addSubview(warning)
            constraints += [
                warning.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 12),
                warning.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor)
            ]
        }

        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { nil }

    private static func makePrimaryFooterLabel(for footer: FooterDisplay) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.alignment = .center
        label.maximumNumberOfLines = 1
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        switch footer.primary {
        case .host(let parts):
            paragraph.lineBreakMode = .byTruncatingHead
            let attributed = NSMutableAttributedString()
            let dimAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor(calibratedWhite: 0.66, alpha: 1),
                .paragraphStyle: paragraph
            ]
            let boldAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .bold),
                .foregroundColor: NSColor(calibratedWhite: 0.92, alpha: 1),
                .paragraphStyle: paragraph
            ]
            if !parts.prefix.isEmpty {
                attributed.append(NSAttributedString(string: parts.prefix, attributes: dimAttributes))
            }
            attributed.append(NSAttributedString(string: parts.registrableDomain, attributes: boldAttributes))
            if !parts.suffix.isEmpty {
                attributed.append(NSAttributedString(string: parts.suffix, attributes: dimAttributes))
            }
            label.attributedStringValue = attributed
            label.lineBreakMode = .byTruncatingHead
        case .plain(let text):
            label.stringValue = text
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = NSColor(calibratedWhite: 0.90, alpha: 1)
            label.lineBreakMode = .byTruncatingMiddle
        }
        return label
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.view.window === NSApp.keyWindow, self.view.window?.attachedSheet == nil else { return event }
            return self.handleKeyDown(keyCode: event.keyCode, characters: event.characters) ? nil : event
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func handleKeyDown(keyCode: UInt16, characters: String?) -> Bool {
        switch keyCode {
        case 53: // Escape
            view.window?.close()
            return true
        case 36, 76: // Return, Keypad Enter
            activateSelectedRow()
            return true
        case 125: // Down arrow
            if rowCount > 0 { updateSelection(to: (selectedIndex + 1) % rowCount) }
            return true
        case 126: // Up arrow
            if rowCount > 0 { updateSelection(to: (selectedIndex - 1 + rowCount) % rowCount) }
            return true
        default:
            if let text = characters, let number = Int(text), (1...min(9, rowCount)).contains(number) {
                activateRow(at: number - 1)
                return true
            }
            return false
        }
    }

    func activateSelectedRow() {
        activateRow(at: selectedIndex)
    }

    func activateRow(at index: Int) {
        guard (0..<rowCount).contains(index) else { return }
        selectIndex(index)
    }

    func showCopiedFeedback(at index: Int) {
        guard rows.indices.contains(index) else { return }
        rows[index].showCopiedFeedback()
    }

    private func updateSelection(to index: Int) {
        guard rows.indices.contains(index) else { return }
        selectedIndex = index
        for (i, item) in rows.enumerated() {
            item.isSelectedRow = i == index
        }
    }

    @objc private func selectRow(_ sender: NSButton) { activateRow(at: sender.tag) }
    @objc private func openSettings() { settings() }
}

private final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class ChooserRowButton: NSButton {
    var isSelectedRow = false { didSet { updateBackground() } }
    var onHover: (() -> Void)?
    private let isSuggested: Bool
    private var mailtoTitleField: NSTextField?
    private var mailtoSubtitleField: NSTextField?

    fileprivate init(item: ChooserRowItem, shortcut: Int?) {
        switch item {
        case .browser(_, let isSuggested): self.isSuggested = isSuggested
        case .mailto: self.isSuggested = false
        }
        super.init(frame: .zero)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8
        translatesAutoresizingMaskIntoConstraints = false

        let number = NSTextField(labelWithString: shortcut.map { "\($0)." } ?? "")
        number.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        number.textColor = NSColor(calibratedWhite: 0.78, alpha: 1)
        number.alignment = .left
        number.identifier = NSUserInterfaceItemIdentifier("shortcut")
        number.translatesAutoresizingMaskIntoConstraints = false
        addSubview(number)

        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        switch item {
        case .browser(let destination, let isSuggested):
            toolTip = destination == .notion ? "Opens with accounts signed into Notion" : destination.displayName
            setAccessibilityLabel(isSuggested ? "\(destination.displayName), suggested" : destination.displayName)
            configureBrowserRow(destination: destination, isSuggested: isSuggested, number: number, icon: icon)
        case .mailto(let destination):
            toolTip = destination.displayName
            setAccessibilityLabel(destination.displayName)
            configureMailtoRow(destination: destination, number: number, icon: icon)
        }

        updateBackground()
    }

    required init?(coder: NSCoder) { nil }

    private func configureBrowserRow(destination: ChooserDestination, isSuggested: Bool, number: NSTextField, icon: NSImageView) {
        let browser = NSTextField(labelWithString: {
            switch destination {
            case .notion: "Notion"
            case .browser(let profile): profile.browser.displayName
            }
        }())
        browser.font = .systemFont(ofSize: 13, weight: .medium)
        browser.textColor = .white
        browser.alignment = .left
        browser.identifier = NSUserInterfaceItemIdentifier("browser")
        browser.translatesAutoresizingMaskIntoConstraints = false
        addSubview(browser)

        let profileName = NSTextField(labelWithString: {
            switch destination {
            case .notion: "App"
            case .browser(let profile): profile.browser == .safari ? "" : profile.menuName
            }
        }())
        profileName.font = .systemFont(ofSize: 13, weight: .medium)
        profileName.textColor = .white
        profileName.alignment = .left
        profileName.lineBreakMode = .byTruncatingTail
        profileName.identifier = NSUserInterfaceItemIdentifier("profile")
        profileName.translatesAutoresizingMaskIntoConstraints = false
        addSubview(profileName)

        let bundleID: String = {
            switch destination {
            case .notion: "notion.id"
            case .browser(let profile): profile.browser.bundleIdentifier
            }
        }()
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            icon.image = NSWorkspace.shared.icon(forFile: appURL.path)
        }

        var constraints: [NSLayoutConstraint] = [
            number.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            number.centerYAnchor.constraint(equalTo: centerYAnchor),
            number.widthAnchor.constraint(equalToConstant: 20),
            browser.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 3),
            browser.centerYAnchor.constraint(equalTo: centerYAnchor),
            browser.widthAnchor.constraint(equalToConstant: 59),
            profileName.leadingAnchor.constraint(equalTo: browser.trailingAnchor, constant: 9),
            profileName.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20)
        ]

        if isSuggested {
            let badgeContainer = NSView()
            badgeContainer.wantsLayer = true
            badgeContainer.layer?.cornerRadius = 4
            badgeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.16).cgColor
            badgeContainer.translatesAutoresizingMaskIntoConstraints = false
            addSubview(badgeContainer)

            let badge = NSTextField(labelWithString: "suggested")
            badge.font = .systemFont(ofSize: 9, weight: .semibold)
            badge.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)
            badge.alignment = .center
            badge.identifier = NSUserInterfaceItemIdentifier("suggested")
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            badge.translatesAutoresizingMaskIntoConstraints = false
            badgeContainer.addSubview(badge)

            profileName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            constraints += [
                badge.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 4),
                badge.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -4),
                badge.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 1),
                badge.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -1),
                badgeContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
                badgeContainer.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -6),
                profileName.trailingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: -5)
            ]
        } else {
            constraints.append(profileName.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -7))
        }

        NSLayoutConstraint.activate(constraints)
    }

    private func configureMailtoRow(destination: MailtoDestination, number: NSTextField, icon: NSImageView) {
        let titleField = NSTextField(labelWithString: destination.title)
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .white
        titleField.alignment = .left
        titleField.lineBreakMode = .byTruncatingTail
        titleField.identifier = NSUserInterfaceItemIdentifier("mailto-title")
        titleField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleField)
        self.mailtoTitleField = titleField

        switch destination {
        case .copyAddress:
            if let symbol = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy address") {
                let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
                icon.image = symbol.withSymbolConfiguration(config)
                icon.contentTintColor = NSColor(calibratedWhite: 0.86, alpha: 1)
            }
        case .protonMail(let appURL), .appleMail(let appURL), .outlook(let appURL):
            icon.image = NSWorkspace.shared.icon(forFile: appURL.path)
        case .gmailInEdge:
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BrowserKind.edge.bundleIdentifier) {
                icon.image = NSWorkspace.shared.icon(forFile: appURL.path)
            }
        }

        var constraints: [NSLayoutConstraint] = [
            number.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            number.centerYAnchor.constraint(equalTo: centerYAnchor),
            number.widthAnchor.constraint(equalToConstant: 20),
            titleField.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 3),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20)
        ]

        if let subtitle = destination.subtitle {
            let subtitleField = NSTextField(labelWithString: subtitle)
            subtitleField.font = .systemFont(ofSize: 11, weight: .regular)
            subtitleField.textColor = NSColor(calibratedWhite: 0.72, alpha: 1)
            subtitleField.alignment = .right
            subtitleField.identifier = NSUserInterfaceItemIdentifier("mailto-subtitle")
            subtitleField.setContentHuggingPriority(.required, for: .horizontal)
            subtitleField.setContentCompressionResistancePriority(.required, for: .horizontal)
            subtitleField.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subtitleField)
            self.mailtoSubtitleField = subtitleField

            constraints += [
                subtitleField.centerYAnchor.constraint(equalTo: centerYAnchor),
                subtitleField.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -8),
                titleField.trailingAnchor.constraint(lessThanOrEqualTo: subtitleField.leadingAnchor, constant: -8)
            ]
        } else {
            constraints.append(titleField.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -7))
        }

        NSLayoutConstraint.activate(constraints)
    }

    func showCopiedFeedback() {
        mailtoTitleField?.stringValue = "Copied"
        mailtoSubtitleField?.stringValue = "✓"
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
        if isSelectedRow {
            layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.35, blue: 0.83, alpha: 1).cgColor
        } else if isSuggested {
            layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.35, blue: 0.83, alpha: 0.28).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}
