import AppKit
import Foundation

@MainActor
final class ChooserWindowController: NSWindowController {
    private(set) var requestID = UUID()
    private var selectIndex: @MainActor (ChooserWindowController, Int) -> Void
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
        suggestedProfileID: String? = nil,
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let rows = Self.browserRowItems(for: destinations, suggestedProfileID: suggestedProfileID)
        let footer = URLDisplayFormatter.footer(for: url, issues: issues)
        self.init(
            title: "Choose a browser",
            rows: rows,
            footer: footer,
            issues: issues,
            showSettingsButton: true,
            isPresented: true,
            settings: settings,
            selectIndex: { controller, index in
                guard destinations.indices.contains(index) else { return }
                choose(controller, destinations[index])
            },
            closed: closed
        )
    }

    convenience init(
        mailto: MailtoLink,
        destinations: [MailtoDestination],
        choose: @escaping @MainActor (ChooserWindowController, MailtoDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let rows = destinations.map(ChooserRowItem.mailto)
        let footer = URLDisplayFormatter.footer(for: mailto)
        self.init(
            title: "Choose an email action",
            rows: rows,
            footer: footer,
            issues: [],
            showSettingsButton: false,
            isPresented: true,
            settings: {},
            selectIndex: { controller, index in
                guard destinations.indices.contains(index) else { return }
                choose(controller, destinations[index])
            },
            closed: closed
        )
    }

    convenience init(prewarmedDestinations destinations: [ChooserDestination]) {
        let placeholderURL = URL(string: "https://example.com")!
        let rows = Self.browserRowItems(for: destinations, suggestedProfileID: nil)
        let footer = URLDisplayFormatter.footer(for: placeholderURL, issues: [])
        self.init(
            title: "Choose a browser",
            rows: rows,
            footer: footer,
            issues: [],
            showSettingsButton: true,
            isPresented: false,
            settings: {},
            selectIndex: { _, _ in },
            closed: { _ in }
        )
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    private init(
        title: String,
        rows: [ChooserRowItem],
        footer: FooterDisplay,
        issues: [String],
        showSettingsButton: Bool,
        isPresented: Bool,
        settings: @escaping @MainActor () -> Void,
        selectIndex: @escaping @MainActor (ChooserWindowController, Int) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        self.selectIndex = selectIndex
        self.closed = closed
        self.settings = settings
        self.isPresented = isPresented
        self.lastContentSize = ChooserView.contentSize(for: rows.count, hasDetailFooter: footer.hasDetailLine)

        let window = ChooserPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.title = title

        var onSettings: (@MainActor () -> Void)?
        var onSelectIndex: (@MainActor (Int) -> Void)?
        let viewController = ChooserView(
            rows: rows,
            footer: footer,
            issues: issues,
            showSettingsButton: showSettingsButton,
            settings: { onSettings?() },
            selectIndex: { index in onSelectIndex?(index) }
        )
        self.chooserView = viewController

        super.init(window: window)

        onSettings = { [weak self] in self?.openSettings() }
        onSelectIndex = { [weak self] index in
            guard let self else { return }
            self.selectIndex(self, index)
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
        suggestedProfileID: String? = nil,
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let rows = Self.browserRowItems(for: destinations, suggestedProfileID: suggestedProfileID)
        let footer = URLDisplayFormatter.footer(for: url, issues: issues)
        configure(
            title: "Choose a browser",
            rows: rows,
            footer: footer,
            issues: issues,
            showSettingsButton: true,
            settings: settings,
            selectIndex: { controller, index in
                guard destinations.indices.contains(index) else { return }
                choose(controller, destinations[index])
            },
            closed: closed
        )
    }

    func configure(
        mailto: MailtoLink,
        destinations: [MailtoDestination],
        choose: @escaping @MainActor (ChooserWindowController, MailtoDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let rows = destinations.map(ChooserRowItem.mailto)
        let footer = URLDisplayFormatter.footer(for: mailto)
        configure(
            title: "Choose an email action",
            rows: rows,
            footer: footer,
            issues: [],
            showSettingsButton: false,
            settings: {},
            selectIndex: { controller, index in
                guard destinations.indices.contains(index) else { return }
                choose(controller, destinations[index])
            },
            closed: closed
        )
    }

    private func configure(
        title: String,
        rows: [ChooserRowItem],
        footer: FooterDisplay,
        issues: [String],
        showSettingsButton: Bool,
        settings: @escaping @MainActor () -> Void,
        selectIndex: @escaping @MainActor (ChooserWindowController, Int) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        requestID = UUID()
        isLaunching = false
        isShowingSettings = false
        isPresented = true
        self.settings = settings
        self.selectIndex = selectIndex
        self.closed = closed
        window?.title = title

        chooserView.configure(rows: rows, footer: footer, issues: issues, showSettingsButton: showSettingsButton)

        let newSize = ChooserView.contentSize(for: rows.count, hasDetailFooter: footer.hasDetailLine)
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
    func showCopiedFeedback(at index: Int = 0) { chooserView.showCopiedFeedback(at: index) }
    func activateSelectedRow() { chooserView.activateSelectedRow() }
    func activateRow(at index: Int) { chooserView.activateRow(at: index) }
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

    private static func browserRowItems(for destinations: [ChooserDestination], suggestedProfileID: String?) -> [ChooserRowItem] {
        destinations.map { destination in
            let isSuggested: Bool
            if case .browser(let profile) = destination, let suggestedProfileID {
                isSuggested = profile.id == suggestedProfileID
            } else {
                isSuggested = false
            }
            return .browser(destination, isSuggested: isSuggested)
        }
    }
}

private enum ChooserRowItem: Equatable {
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
    static let twoLineFooterHeight: CGFloat = 44
    static let listPadding: CGFloat = 12

    static func contentSize(for profileCount: Int, hasDetailFooter: Bool = false) -> NSSize {
        let footer = hasDetailFooter ? twoLineFooterHeight : footerHeight
        return NSSize(width: width, height: CGFloat(min(profileCount, 7)) * rowHeight + listPadding + footer)
    }

    private var rowItems: [ChooserRowItem] = []
    private var rowCount: Int { rowItems.count }
    private let selectIndex: @MainActor (Int) -> Void
    private let settings: @MainActor () -> Void
    var dismissWindow: (@MainActor () -> Void)?
    private var keyMonitor: Any?
    private var rowPool: [ChooserRowButton] = []
    private var activeRows: [ChooserRowButton] = []
    private var activeWidthConstraints: [ObjectIdentifier: NSLayoutConstraint] = [:]
    private var selectedIndex = 0
    private var hasCopiedFeedback = false
    private var lastFooter: FooterDisplay?
    private var isShowingDetail = false

    private let list = FlippedStackView()
    private let scroll = NSScrollView()
    private let footerContainer = NSView()
    private let primaryLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let warning = NSTextField(labelWithString: "⚠")
    private lazy var settingsButton: NSButton = {
        let button = NSButton(title: "⚙", target: self, action: #selector(openSettings))
        button.isBordered = false
        button.font = .systemFont(ofSize: 15)
        button.toolTip = "Routing settings"
        button.setAccessibilityLabel("Routing settings")
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    private var footerHeightConstraint: NSLayoutConstraint!
    private var primaryLeadingConstraint: NSLayoutConstraint!
    private var primaryTrailingConstraint: NSLayoutConstraint!
    private var primaryCenterYConstraint: NSLayoutConstraint!
    private var primaryTopConstraint: NSLayoutConstraint!
    private var detailTopConstraint: NSLayoutConstraint!
    private var detailLeadingConstraint: NSLayoutConstraint!
    private var detailTrailingConstraint: NSLayoutConstraint!

    fileprivate init(
        rows: [ChooserRowItem],
        footer: FooterDisplay,
        issues: [String],
        showSettingsButton: Bool,
        settings: @escaping @MainActor () -> Void,
        selectIndex: @escaping @MainActor (Int) -> Void
    ) {
        self.selectIndex = selectIndex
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

        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(footerContainer)

        primaryLabel.alignment = .center
        primaryLabel.maximumNumberOfLines = 1
        primaryLabel.identifier = NSUserInterfaceItemIdentifier("footer-primary")
        primaryLabel.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(primaryLabel)

        detailLabel.font = .systemFont(ofSize: 10, weight: .regular)
        detailLabel.textColor = NSColor(calibratedWhite: 0.56, alpha: 1)
        detailLabel.alignment = .center
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.maximumNumberOfLines = 1
        detailLabel.identifier = NSUserInterfaceItemIdentifier("footer-detail")
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemYellow
        warning.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(warning)

        footerContainer.addSubview(settingsButton)

        let initialInset: CGFloat = (showSettingsButton || !issues.isEmpty) ? 30 : 12
        footerHeightConstraint = footerContainer.heightAnchor.constraint(
            equalToConstant: footer.hasDetailLine ? Self.twoLineFooterHeight : Self.footerHeight
        )
        primaryLeadingConstraint = primaryLabel.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: initialInset)
        primaryTrailingConstraint = primaryLabel.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -initialInset)
        primaryCenterYConstraint = primaryLabel.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor)
        primaryTopConstraint = primaryLabel.topAnchor.constraint(equalTo: footerContainer.topAnchor, constant: 6)
        detailTopConstraint = detailLabel.topAnchor.constraint(equalTo: primaryLabel.bottomAnchor, constant: 2)
        detailLeadingConstraint = detailLabel.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: initialInset)
        detailTrailingConstraint = detailLabel.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -initialInset)

        NSLayoutConstraint.activate([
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
            footerHeightConstraint,
            primaryLeadingConstraint,
            primaryTrailingConstraint,
            primaryCenterYConstraint,
            warning.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 12),
            warning.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            settingsButton.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -8),
            settingsButton.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 24)
        ])

        configure(rows: rows, footer: footer, issues: issues, showSettingsButton: showSettingsButton)
    }

    required init?(coder: NSCoder) { nil }

    fileprivate func configure(rows: [ChooserRowItem], footer: FooterDisplay, issues: [String], showSettingsButton: Bool) {
        updateFooter(footer, issues: issues, showSettingsButton: showSettingsButton)
        scroll.hasVerticalScroller = rows.count > 7
        selectedIndex = 0

        if !hasCopiedFeedback && rows == rowItems && activeRows.count == rows.count {
            for (index, row) in activeRows.enumerated() {
                row.isSelectedRow = index == 0
            }
            resetScrollToTop()
            return
        }

        hasCopiedFeedback = false
        rowItems = rows

        while activeRows.count > rows.count {
            let row = activeRows.removeLast()
            if let constraint = activeWidthConstraints.removeValue(forKey: ObjectIdentifier(row)) {
                constraint.isActive = false
            }
            list.removeArrangedSubview(row)
            row.removeFromSuperview()
            rowPool.append(row)
        }

        while activeRows.count < rows.count {
            let row = rowPool.popLast() ?? makeRowButton()
            list.addArrangedSubview(row)
            let widthConstraint = row.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -14)
            widthConstraint.isActive = true
            activeWidthConstraints[ObjectIdentifier(row)] = widthConstraint
            activeRows.append(row)
        }

        for (index, item) in rows.enumerated() {
            let row = activeRows[index]
            row.tag = index
            row.configure(item: item, shortcut: index < 9 ? index + 1 : nil)
            row.isSelectedRow = index == 0
        }
        resetScrollToTop()
    }

    private func updateFooter(_ footer: FooterDisplay, issues: [String], showSettingsButton: Bool) {
        settingsButton.isHidden = !showSettingsButton
        warning.isHidden = issues.isEmpty
        warning.toolTip = issues.isEmpty ? nil : issues.joined(separator: "\n")

        let horizontalInset: CGFloat = (showSettingsButton || !issues.isEmpty) ? 30 : 12
        primaryLeadingConstraint.constant = horizontalInset
        primaryTrailingConstraint.constant = -horizontalInset
        detailLeadingConstraint.constant = horizontalInset
        detailTrailingConstraint.constant = -horizontalInset

        if footer == lastFooter {
            return
        }
        lastFooter = footer

        footerContainer.toolTip = footer.tooltip
        primaryLabel.toolTip = footer.tooltip
        detailLabel.toolTip = footer.tooltip
        Self.applyPrimaryFooter(footer.primary, to: primaryLabel)

        let targetFooterHeight = footer.hasDetailLine ? Self.twoLineFooterHeight : Self.footerHeight
        if footerHeightConstraint.constant != targetFooterHeight {
            footerHeightConstraint.constant = targetFooterHeight
        }

        if let detail = footer.detail {
            detailLabel.stringValue = detail
            if !isShowingDetail {
                primaryCenterYConstraint.isActive = false
                if detailLabel.superview !== footerContainer {
                    footerContainer.addSubview(detailLabel)
                }
                NSLayoutConstraint.activate([
                    primaryTopConstraint,
                    detailTopConstraint,
                    detailLeadingConstraint,
                    detailTrailingConstraint
                ])
                isShowingDetail = true
            }
        } else if isShowingDetail {
            NSLayoutConstraint.deactivate([
                primaryTopConstraint,
                detailTopConstraint,
                detailLeadingConstraint,
                detailTrailingConstraint
            ])
            detailLabel.removeFromSuperview()
            primaryCenterYConstraint.isActive = true
            isShowingDetail = false
        }
    }

    private static func applyPrimaryFooter(_ primary: FooterDisplay.Primary, to label: NSTextField) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        switch primary {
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
            paragraph.lineBreakMode = .byTruncatingMiddle
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 0.90, alpha: 1),
                .paragraphStyle: paragraph
            ]
            label.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
            label.lineBreakMode = .byTruncatingMiddle
        }
    }

    func activateKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.view.window === NSApp.keyWindow, self.view.window?.attachedSheet == nil else { return event }
            return self.handleKeyDown(keyCode: event.keyCode, characters: event.characters) ? nil : event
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
        row.action = #selector(selectRow(_:))
        row.onHover = { [weak self, weak row] in
            guard let self, let row, let index = self.activeRows.firstIndex(where: { $0 === row }) else { return }
            self.updateSelection(to: index)
        }
        return row
    }

    private func resetScrollToTop() {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func handleKeyDown(keyCode: UInt16, characters: String?) -> Bool {
        switch keyCode {
        case 53: // Escape
            if let dismissWindow {
                dismissWindow()
            } else {
                view.window?.close()
            }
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
        guard activeRows.indices.contains(index) else { return }
        hasCopiedFeedback = true
        activeRows[index].showCopiedFeedback()
    }

    private func updateSelection(to index: Int) {
        guard activeRows.indices.contains(index) else { return }
        selectedIndex = index
        for (i, item) in activeRows.enumerated() {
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
    private enum Mode {
        case none
        case browser
        case mailto
    }

    var isSelectedRow = false { didSet { updateBackground() } }
    var onHover: (() -> Void)?

    private var mode: Mode = .none
    private var isSuggested = false
    private var showingSuggestedBadge = false
    private var hasMailtoSubtitle = false
    private var showingCopiedFeedback = false
    private var currentItem: ChooserRowItem?
    private var currentShortcut: Int?

    private let number = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    // Browser mode views
    private let browser = NSTextField(labelWithString: "")
    private let profileName = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badge = NSTextField(labelWithString: "suggested")

    // Mailto mode views
    private let mailtoTitleField = NSTextField(labelWithString: "")
    private let mailtoSubtitleField = NSTextField(labelWithString: "")

    // Cached mode constraints
    private var browserBaseConstraints: [NSLayoutConstraint] = []
    private var profileTrailingToIconConstraint: NSLayoutConstraint!
    private var suggestedBadgeConstraints: [NSLayoutConstraint] = []

    private var mailtoTitleBaseConstraints: [NSLayoutConstraint] = []
    private var mailtoTitleTrailingToIconConstraint: NSLayoutConstraint!
    private var mailtoSubtitleConstraints: [NSLayoutConstraint] = []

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

        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        browser.font = .systemFont(ofSize: 13, weight: .medium)
        browser.textColor = .white
        browser.alignment = .left
        browser.identifier = NSUserInterfaceItemIdentifier("browser")
        browser.translatesAutoresizingMaskIntoConstraints = false

        profileName.font = .systemFont(ofSize: 13, weight: .medium)
        profileName.textColor = .white
        profileName.alignment = .left
        profileName.lineBreakMode = .byTruncatingTail
        profileName.identifier = NSUserInterfaceItemIdentifier("profile")
        profileName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        profileName.translatesAutoresizingMaskIntoConstraints = false

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 4
        badgeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.16).cgColor
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false

        badge.font = .systemFont(ofSize: 9, weight: .semibold)
        badge.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)
        badge.alignment = .center
        badge.identifier = NSUserInterfaceItemIdentifier("suggested")
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badge)

        mailtoTitleField.font = .systemFont(ofSize: 13, weight: .medium)
        mailtoTitleField.textColor = .white
        mailtoTitleField.alignment = .left
        mailtoTitleField.lineBreakMode = .byTruncatingTail
        mailtoTitleField.identifier = NSUserInterfaceItemIdentifier("mailto-title")
        mailtoTitleField.translatesAutoresizingMaskIntoConstraints = false

        mailtoSubtitleField.font = .systemFont(ofSize: 11, weight: .regular)
        mailtoSubtitleField.textColor = NSColor(calibratedWhite: 0.72, alpha: 1)
        mailtoSubtitleField.alignment = .right
        mailtoSubtitleField.identifier = NSUserInterfaceItemIdentifier("mailto-subtitle")
        mailtoSubtitleField.setContentHuggingPriority(.required, for: .horizontal)
        mailtoSubtitleField.setContentCompressionResistancePriority(.required, for: .horizontal)
        mailtoSubtitleField.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ChooserView.rowHeight),
            number.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            number.centerYAnchor.constraint(equalTo: centerYAnchor),
            number.widthAnchor.constraint(equalToConstant: 20),
            icon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            badge.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 4),
            badge.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -4),
            badge.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 1),
            badge.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -1)
        ])

        browserBaseConstraints = [
            browser.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 3),
            browser.centerYAnchor.constraint(equalTo: centerYAnchor),
            browser.widthAnchor.constraint(equalToConstant: 59),
            profileName.leadingAnchor.constraint(equalTo: browser.trailingAnchor, constant: 9),
            profileName.centerYAnchor.constraint(equalTo: centerYAnchor)
        ]
        profileTrailingToIconConstraint = profileName.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -7)
        suggestedBadgeConstraints = [
            badgeContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeContainer.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -6),
            profileName.trailingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: -5)
        ]

        mailtoTitleBaseConstraints = [
            mailtoTitleField.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 3),
            mailtoTitleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ]
        mailtoTitleTrailingToIconConstraint = mailtoTitleField.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -7)
        mailtoSubtitleConstraints = [
            mailtoSubtitleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            mailtoSubtitleField.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -8),
            mailtoTitleField.trailingAnchor.constraint(lessThanOrEqualTo: mailtoSubtitleField.leadingAnchor, constant: -8)
        ]

        updateBackground()
    }

    required init?(coder: NSCoder) { nil }

    fileprivate func configure(item: ChooserRowItem, shortcut: Int?) {
        if !showingCopiedFeedback && currentItem == item && currentShortcut == shortcut && icon.image != nil {
            return
        }
        showingCopiedFeedback = false
        currentItem = item
        currentShortcut = shortcut
        number.stringValue = shortcut.map { "\($0)." } ?? ""

        switch item {
        case .browser(let destination, let suggested):
            ensureBrowserMode()
            isSuggested = suggested
            updateSuggestedBadge(suggested)
            toolTip = destination == .notion ? "Opens with accounts signed into Notion" : destination.displayName
            setAccessibilityLabel(suggested ? "\(destination.displayName), suggested" : destination.displayName)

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
            icon.contentTintColor = nil
            icon.image = AppAssetCache.shared.icon(forBundleIdentifier: bundleID)

        case .mailto(let destination):
            ensureMailtoMode()
            isSuggested = false
            toolTip = destination.displayName
            setAccessibilityLabel(destination.displayName)
            mailtoTitleField.stringValue = destination.title
            updateMailtoSubtitle(destination.subtitle)

            switch destination {
            case .copyAddress:
                icon.image = AppAssetCache.shared.copyAddressIcon
                icon.contentTintColor = NSColor(calibratedWhite: 0.86, alpha: 1)
            case .protonMail(let appURL), .appleMail(let appURL), .outlook(let appURL):
                icon.contentTintColor = nil
                icon.image = AppAssetCache.shared.icon(forAppPath: appURL.path)
            case .gmailInEdge:
                icon.contentTintColor = nil
                icon.image = AppAssetCache.shared.icon(forBundleIdentifier: BrowserKind.edge.bundleIdentifier)
            }
        }

        updateBackground()
    }

    private func ensureBrowserMode() {
        guard mode != .browser else { return }
        if mode == .mailto {
            NSLayoutConstraint.deactivate(mailtoTitleBaseConstraints)
            mailtoTitleTrailingToIconConstraint.isActive = false
            NSLayoutConstraint.deactivate(mailtoSubtitleConstraints)
            mailtoTitleField.removeFromSuperview()
            mailtoSubtitleField.removeFromSuperview()
            hasMailtoSubtitle = false
        }
        addSubview(browser)
        addSubview(profileName)
        NSLayoutConstraint.activate(browserBaseConstraints)
        profileTrailingToIconConstraint.isActive = true
        showingSuggestedBadge = false
        mode = .browser
    }

    private func updateSuggestedBadge(_ suggested: Bool) {
        guard suggested != showingSuggestedBadge else { return }
        if suggested {
            profileTrailingToIconConstraint.isActive = false
            addSubview(badgeContainer)
            NSLayoutConstraint.activate(suggestedBadgeConstraints)
            showingSuggestedBadge = true
        } else {
            NSLayoutConstraint.deactivate(suggestedBadgeConstraints)
            badgeContainer.removeFromSuperview()
            profileTrailingToIconConstraint.isActive = true
            showingSuggestedBadge = false
        }
    }

    private func ensureMailtoMode() {
        guard mode != .mailto else { return }
        if mode == .browser {
            NSLayoutConstraint.deactivate(browserBaseConstraints)
            profileTrailingToIconConstraint.isActive = false
            NSLayoutConstraint.deactivate(suggestedBadgeConstraints)
            browser.removeFromSuperview()
            profileName.removeFromSuperview()
            badgeContainer.removeFromSuperview()
            showingSuggestedBadge = false
        }
        addSubview(mailtoTitleField)
        NSLayoutConstraint.activate(mailtoTitleBaseConstraints)
        mailtoTitleTrailingToIconConstraint.isActive = true
        hasMailtoSubtitle = false
        mode = .mailto
    }

    private func updateMailtoSubtitle(_ subtitle: String?) {
        if let subtitle {
            mailtoSubtitleField.stringValue = subtitle
            if !hasMailtoSubtitle {
                mailtoTitleTrailingToIconConstraint.isActive = false
                addSubview(mailtoSubtitleField)
                NSLayoutConstraint.activate(mailtoSubtitleConstraints)
                hasMailtoSubtitle = true
            }
        } else if hasMailtoSubtitle {
            NSLayoutConstraint.deactivate(mailtoSubtitleConstraints)
            mailtoSubtitleField.removeFromSuperview()
            mailtoTitleTrailingToIconConstraint.isActive = true
            hasMailtoSubtitle = false
        }
    }

    func showCopiedFeedback() {
        guard mode == .mailto else { return }
        showingCopiedFeedback = true
        mailtoTitleField.stringValue = "Copied"
        if hasMailtoSubtitle {
            mailtoSubtitleField.stringValue = "✓"
        }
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
