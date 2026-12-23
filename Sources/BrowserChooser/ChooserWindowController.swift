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
    private(set) var isLaunching = false
    var currentGuardAssessment: PhishingAssessment { chooserView.currentGuardAssessment }
    private var isShowingSettings = false
    private var isPresented: Bool
    private var currentRowCount = 0

    convenience init(
        url: URL,
        destinations: [ChooserDestination],
        issues: [String],
        suggestedProfileID: String? = nil,
        promotedProfiles: [PromotedProfile] = [],
        sourceApp: SourceApp? = nil,
        guardAssessment: PhishingAssessment = .clean,
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let effectivePromotions = Self.effectivePromotions(
            suggestedProfileID: suggestedProfileID,
            promotedProfiles: promotedProfiles,
            guardAssessment: guardAssessment
        )
        let rows = Self.browserRowItems(for: destinations, promotedProfiles: effectivePromotions)
        let header = URLDisplayFormatter.header(for: url, issues: issues)
        self.init(
            title: "Choose a browser",
            rows: rows,
            header: header,
            sourceApp: sourceApp,
            issues: issues,
            guardAssessment: guardAssessment,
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
        sourceApp: SourceApp? = nil,
        guardAssessment: PhishingAssessment = .clean,
        choose: @escaping @MainActor (ChooserWindowController, MailtoDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let rows = destinations.map(ChooserRowItem.mailto)
        let header = URLDisplayFormatter.header(for: mailto)
        self.init(
            title: "Choose an email action",
            rows: rows,
            header: header,
            sourceApp: sourceApp,
            issues: [],
            guardAssessment: guardAssessment,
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
        let rows = Self.browserRowItems(for: destinations, promotedProfiles: [])
        let header = URLDisplayFormatter.header(for: placeholderURL, issues: [])
        self.init(
            title: "Choose a browser",
            rows: rows,
            header: header,
            sourceApp: nil,
            issues: [],
            guardAssessment: .clean,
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
        header: HeaderDisplay,
        sourceApp: SourceApp?,
        issues: [String],
        guardAssessment: PhishingAssessment,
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
        self.lastContentSize = .zero
        self.currentRowCount = rows.count

        let window = ChooserPanel(
            contentRect: NSRect(x: 0, y: 0, width: ChooserView.width, height: 240),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.title = title

        var onSettings: (@MainActor () -> Void)?
        var onSelectIndex: (@MainActor (Int) -> Void)?
        let viewController = ChooserView(
            rows: rows,
            header: header,
            sourceApp: sourceApp,
            issues: issues,
            guardAssessment: guardAssessment,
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
        viewController.onPreferredSizeChanged = { [weak self] in self?.syncWindowSizePreservingOrigin() }

        window.delegate = self
        window.contentViewController = viewController
        let initialSize = viewController.contentSize(forRowCount: rows.count)
        self.lastContentSize = initialSize
        window.setContentSize(initialSize)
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
        promotedProfiles: [PromotedProfile] = [],
        sourceApp: SourceApp? = nil,
        guardAssessment: PhishingAssessment = .clean,
        settings: @escaping @MainActor () -> Void = {},
        choose: @escaping @MainActor (ChooserWindowController, ChooserDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let effectivePromotions = Self.effectivePromotions(
            suggestedProfileID: suggestedProfileID,
            promotedProfiles: promotedProfiles,
            guardAssessment: guardAssessment
        )
        let rows = Self.browserRowItems(for: destinations, promotedProfiles: effectivePromotions)
        let header = URLDisplayFormatter.header(for: url, issues: issues)
        configure(
            title: "Choose a browser",
            rows: rows,
            header: header,
            sourceApp: sourceApp,
            issues: issues,
            guardAssessment: guardAssessment,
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
        sourceApp: SourceApp? = nil,
        guardAssessment: PhishingAssessment = .clean,
        choose: @escaping @MainActor (ChooserWindowController, MailtoDestination) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        let rows = destinations.map(ChooserRowItem.mailto)
        let header = URLDisplayFormatter.header(for: mailto)
        configure(
            title: "Choose an email action",
            rows: rows,
            header: header,
            sourceApp: sourceApp,
            issues: [],
            guardAssessment: guardAssessment,
            showSettingsButton: false,
            settings: {},
            selectIndex: { controller, index in
                guard destinations.indices.contains(index) else { return }
                choose(controller, destinations[index])
            },
            closed: closed
        )
    }

    func appendGuardSignals(_ signals: [PhishingSignal]) {
        guard !signals.isEmpty else { return }
        chooserView.appendGuardSignals(signals)
        syncWindowSizePreservingOrigin()
    }

    private func configure(
        title: String,
        rows: [ChooserRowItem],
        header: HeaderDisplay,
        sourceApp: SourceApp?,
        issues: [String],
        guardAssessment: PhishingAssessment,
        showSettingsButton: Bool,
        settings: @escaping @MainActor () -> Void,
        selectIndex: @escaping @MainActor (ChooserWindowController, Int) -> Void,
        closed: @escaping @MainActor (ChooserWindowController) -> Void
    ) {
        requestID = UUID()
        isLaunching = false
        isShowingSettings = false
        isPresented = true
        currentRowCount = rows.count
        self.settings = settings
        self.selectIndex = selectIndex
        self.closed = closed
        window?.title = title

        chooserView.configure(
            rows: rows,
            header: header,
            sourceApp: sourceApp,
            issues: issues,
            guardAssessment: guardAssessment,
            showSettingsButton: showSettingsButton
        )

        let newSize = chooserView.contentSize(forRowCount: rows.count)
        let sizeChanged = newSize != lastContentSize
        if sizeChanged {
            window?.setContentSize(newSize)
            lastContentSize = newSize
        }
        updateFrameNearPointer(sizeChanged: sizeChanged)
    }

    private func syncWindowSizePreservingOrigin() {
        guard let window else { return }
        let newSize = chooserView.contentSize(forRowCount: currentRowCount)
        guard newSize != lastContentSize else { return }
        let oldFrame = window.frame
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let updatedFrame = ChooserPlacement.resizedFrame(from: oldFrame, to: newSize, in: visibleFrame)
        lastContentSize = newSize
        window.setFrame(updatedFrame, display: true)
        window.invalidateShadow()
    }

    func present() {
        chooserView.clearDangerConfirm()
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

    func finishLaunch() {
        isLaunching = false
        chooserView.clearDangerConfirm()
    }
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

    private static func effectivePromotions(
        suggestedProfileID: String?,
        promotedProfiles: [PromotedProfile],
        guardAssessment: PhishingAssessment
    ) -> [PromotedProfile] {
        guard guardAssessment.level != .danger else { return [] }
        if !promotedProfiles.isEmpty { return promotedProfiles }
        if let suggestedProfileID {
            return [PromotedProfile(profileID: suggestedProfileID, badge: .suggested)]
        }
        return []
    }

    private static func browserRowItems(
        for destinations: [ChooserDestination],
        promotedProfiles: [PromotedProfile]
    ) -> [ChooserRowItem] {
        var badgesByProfileID: [String: PromotionBadge] = [:]
        for item in promotedProfiles where badgesByProfileID[item.profileID] == nil {
            badgesByProfileID[item.profileID] = item.badge
        }
        return destinations.map { destination in
            let badge: PromotionBadge?
            if case .browser(let profile) = destination {
                badge = badgesByProfileID[profile.id]
            } else {
                badge = nil
            }
            return .browser(destination, badge: badge)
        }
    }
}

private enum ChooserRowItem: Equatable {
    case browser(ChooserDestination, badge: PromotionBadge?)
    case mailto(MailtoDestination)
}

private final class ChooserPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing bufferingType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: bufferingType, defer: flag)
        isFloatingPanel = true
        level = .floating
        appearance = NSAppearance(named: .darkAqua)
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

    static func resizedFrame(from oldFrame: NSRect, to newSize: NSSize, in visibleFrame: NSRect?) -> NSRect {
        let heightDelta = newSize.height - oldFrame.height
        var frame = NSRect(
            x: oldFrame.origin.x,
            y: oldFrame.origin.y - heightDelta,
            width: newSize.width,
            height: newSize.height
        )
        if let visibleFrame {
            let margin: CGFloat = 12
            let width = min(frame.width, max(0, visibleFrame.width - 2 * margin))
            let height = min(frame.height, max(0, visibleFrame.height - 2 * margin))
            let minX = visibleFrame.minX + margin
            let maxX = max(minX, visibleFrame.maxX - margin - width)
            let minY = visibleFrame.minY + margin
            let maxY = max(minY, visibleFrame.maxY - margin - height)
            frame = NSRect(
                x: min(max(frame.origin.x, minX), maxX),
                y: min(max(frame.origin.y, minY), maxY),
                width: width,
                height: height
            )
        }
        return frame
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
    static let width: CGFloat = 380
    static let rowHeight: CGFloat = 32
    static let listPadding: CGFloat = 12
    static let dividerHeight: CGFloat = 1
    static let headerHorizontalInset: CGFloat = 16
    static let headerTopPadding: CGFloat = 13
    static let headerBottomPadding: CGFloat = 12
    static let headerStackSpacing: CGFloat = 4
    static let settingsReservedWidth: CGFloat = 30
    static let primaryHostFont = NSFont.systemFont(ofSize: 21, weight: .bold)
    static let primaryHostSuffixFont = NSFont.systemFont(ofSize: 21, weight: .regular)
    static let primaryOtherFont = NSFont.systemFont(ofSize: 20, weight: .bold)
    static let detailFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
    static let queryChipFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    static let warningFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)

    private static let warningContentWidth: CGFloat = width - 2 * headerHorizontalInset - 16

    private var rowItems: [ChooserRowItem] = []
    private var rowCount: Int { rowItems.count }
    private let selectIndex: @MainActor (Int) -> Void
    private let settings: @MainActor () -> Void
    var dismissWindow: (@MainActor () -> Void)?
    var onPreferredSizeChanged: (@MainActor () -> Void)?
    private var keyMonitor: Any?
    private var rowPool: [ChooserRowButton] = []
    private var activeRows: [ChooserRowButton] = []
    private var activeWidthConstraints: [ObjectIdentifier: NSLayoutConstraint] = [:]
    private var selectedIndex: Int? = 0
    private var pendingDangerConfirmIndex: Int? = nil
    private var hasCopiedFeedback = false

    private var hasConfiguredHeader = false
    private var lastHeader: HeaderDisplay?
    private var lastSourceApp: SourceApp?
    private var lastIssues: [String]?
    private var lastGuardAssessment: PhishingAssessment = .clean
    var currentGuardAssessment: PhishingAssessment { lastGuardAssessment }
    private var lastShowSettingsButton: Bool?
    private var cachedHeaderHeight: CGFloat = 52

    private let headerContainer = NSView()
    private let guardAccentBar = NSView()
    private let headerStack = NSStackView()
    private let sourceRow = NSStackView()
    private let sourceIconView = NSImageView()
    private let sourceLabel = NSTextField(labelWithString: "")
    private let primaryLabel = NSTextField(labelWithString: "")
    private let detailRow = NSStackView()
    private let detailLabel = NSTextField(labelWithString: "")
    private let queryChip = NSView()
    private let queryChipLabel = NSTextField(labelWithString: "")
    private let badgesRow = NSStackView()
    private let safeLinkPill = NSView()
    private let safeLinkLabel = NSTextField(labelWithString: "wrapped by Safe Links")
    private let guardInfoChip = NSView()
    private let guardInfoLabel = NSTextField(labelWithString: "")
    private let guardBanner = NSView()
    private let guardBannerStack = NSStackView()
    private let guardHeadlineLabel = NSTextField(labelWithString: "")
    private let guardReasonLabel = NSTextField(wrappingLabelWithString: "")
    private let guardHintLabel = NSTextField(labelWithString: "")
    private let guardConfirmLabel = NSTextField(labelWithString: "")
    private let warningBanner = NSView()
    private let warningLabel = NSTextField(wrappingLabelWithString: "")

    private lazy var settingsButton: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(openSettings))
        button.isBordered = false
        button.imagePosition = .imageOnly
        if let icon = AppAssetCache.shared.settingsIcon {
            button.image = icon
            button.contentTintColor = NSColor(calibratedWhite: 0.62, alpha: 1)
        } else {
            button.title = "⚙"
            button.imagePosition = .noImage
            button.font = .systemFont(ofSize: 15)
        }
        button.identifier = NSUserInterfaceItemIdentifier("settings-button")
        button.toolTip = "Routing settings"
        button.setAccessibilityLabel("Routing settings")
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    private let divider = NSView()
    private let list = FlippedStackView()
    private let scroll = NSScrollView()

    private var primaryWidthConstraint: NSLayoutConstraint!
    private var sourceRowMaxWidthConstraint: NSLayoutConstraint!

    fileprivate init(
        rows: [ChooserRowItem],
        header: HeaderDisplay,
        sourceApp: SourceApp?,
        issues: [String],
        guardAssessment: PhishingAssessment,
        showSettingsButton: Bool,
        settings: @escaping @MainActor () -> Void,
        selectIndex: @escaping @MainActor (Int) -> Void
    ) {
        self.selectIndex = selectIndex
        self.settings = settings
        super.init(nibName: nil, bundle: nil)

        let background = NSView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 240))
        background.wantsLayer = true
        background.layer?.cornerRadius = 13
        background.layer?.masksToBounds = true
        background.layer?.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 0.98).cgColor
        view = background

        // Header container
        headerContainer.wantsLayer = true
        headerContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.03).cgColor
        headerContainer.identifier = NSUserInterfaceItemIdentifier("chooser-header")
        headerContainer.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(headerContainer)

        // Top guard accent bar (hidden for clean/info, amber for warn, red for danger)
        guardAccentBar.wantsLayer = true
        guardAccentBar.identifier = NSUserInterfaceItemIdentifier("header-guard-accent")
        guardAccentBar.translatesAutoresizingMaskIntoConstraints = false
        guardAccentBar.isHidden = true
        headerContainer.addSubview(guardAccentBar)

        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = Self.headerStackSpacing
        headerStack.detachesHiddenViews = true
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerContainer.addSubview(headerStack)

        // Source app row ("from Outlook" with small icon)
        sourceRow.orientation = .horizontal
        sourceRow.alignment = .centerY
        sourceRow.spacing = 5
        sourceRow.detachesHiddenViews = true
        sourceRow.identifier = NSUserInterfaceItemIdentifier("header-source-row")
        sourceRow.translatesAutoresizingMaskIntoConstraints = false

        sourceIconView.imageScaling = .scaleProportionallyDown
        sourceIconView.identifier = NSUserInterfaceItemIdentifier("header-source-icon")
        sourceIconView.translatesAutoresizingMaskIntoConstraints = false

        sourceLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        sourceLabel.textColor = NSColor(calibratedWhite: 0.60, alpha: 1)
        sourceLabel.alignment = .left
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.maximumNumberOfLines = 1
        sourceLabel.identifier = NSUserInterfaceItemIdentifier("header-source-app")
        sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourceLabel.translatesAutoresizingMaskIntoConstraints = false

        sourceRow.addArrangedSubview(sourceIconView)
        sourceRow.addArrangedSubview(sourceLabel)
        sourceRow.isHidden = true
        sourceIconView.isHidden = true

        // Primary headline (registrable domain / email address / filename)
        primaryLabel.font = Self.primaryHostFont
        primaryLabel.alignment = .left
        primaryLabel.maximumNumberOfLines = 1
        primaryLabel.lineBreakMode = .byTruncatingMiddle
        primaryLabel.cell?.usesSingleLineMode = true
        primaryLabel.cell?.wraps = false
        primaryLabel.identifier = NSUserInterfaceItemIdentifier("header-primary")
        primaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        primaryLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        primaryLabel.setContentHuggingPriority(.required, for: .vertical)
        primaryLabel.translatesAutoresizingMaskIntoConstraints = false

        // Detail row (full host + path or email subject, 1 line middle-truncated, plus optional +N params chip)
        detailRow.orientation = .horizontal
        detailRow.alignment = .centerY
        detailRow.spacing = 6
        detailRow.detachesHiddenViews = true
        detailRow.identifier = NSUserInterfaceItemIdentifier("header-detail-row")
        detailRow.setContentCompressionResistancePriority(.required, for: .vertical)
        detailRow.setContentHuggingPriority(.required, for: .vertical)
        detailRow.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = Self.detailFont
        detailLabel.textColor = NSColor(calibratedWhite: 0.64, alpha: 1)
        detailLabel.alignment = .left
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.maximumNumberOfLines = 1
        detailLabel.cell?.usesSingleLineMode = true
        detailLabel.cell?.wraps = false
        detailLabel.identifier = NSUserInterfaceItemIdentifier("header-detail")
        detailLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentHuggingPriority(.required, for: .vertical)
        detailLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        queryChip.wantsLayer = true
        queryChip.layer?.cornerRadius = 4
        queryChip.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        queryChip.identifier = NSUserInterfaceItemIdentifier("header-query-chip")
        queryChip.setContentHuggingPriority(.required, for: .horizontal)
        queryChip.setContentCompressionResistancePriority(.required, for: .horizontal)
        queryChip.setContentHuggingPriority(.required, for: .vertical)
        queryChip.setContentCompressionResistancePriority(.required, for: .vertical)
        queryChip.translatesAutoresizingMaskIntoConstraints = false

        queryChipLabel.font = Self.queryChipFont
        queryChipLabel.textColor = NSColor(calibratedWhite: 0.68, alpha: 1)
        queryChipLabel.alignment = .center
        queryChipLabel.maximumNumberOfLines = 1
        queryChipLabel.cell?.usesSingleLineMode = true
        queryChipLabel.cell?.wraps = false
        queryChipLabel.identifier = NSUserInterfaceItemIdentifier("header-query-chip-label")
        queryChipLabel.setContentHuggingPriority(.required, for: .horizontal)
        queryChipLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        queryChipLabel.setContentHuggingPriority(.required, for: .vertical)
        queryChipLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        queryChipLabel.translatesAutoresizingMaskIntoConstraints = false
        queryChip.addSubview(queryChipLabel)

        detailRow.addArrangedSubview(detailLabel)
        detailRow.addArrangedSubview(queryChip)
        detailRow.isHidden = true
        detailLabel.isHidden = true
        queryChip.isHidden = true

        // Badges row (Safe Link pill + subtle grey info chip such as "first visit")
        badgesRow.orientation = .horizontal
        badgesRow.alignment = .centerY
        badgesRow.spacing = 6
        badgesRow.detachesHiddenViews = true
        badgesRow.identifier = NSUserInterfaceItemIdentifier("header-badges-row")
        badgesRow.translatesAutoresizingMaskIntoConstraints = false

        // Safe Link pill ("wrapped by Safe Links")
        safeLinkPill.wantsLayer = true
        safeLinkPill.layer?.cornerRadius = 5
        safeLinkPill.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.68, blue: 0.20, alpha: 0.16).cgColor
        safeLinkPill.identifier = NSUserInterfaceItemIdentifier("header-safe-link-pill")
        safeLinkPill.translatesAutoresizingMaskIntoConstraints = false

        safeLinkLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        safeLinkLabel.textColor = NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.38, alpha: 1)
        safeLinkLabel.alignment = .left
        safeLinkLabel.identifier = NSUserInterfaceItemIdentifier("header-safe-link-tag")
        safeLinkLabel.translatesAutoresizingMaskIntoConstraints = false
        safeLinkPill.addSubview(safeLinkLabel)
        safeLinkPill.isHidden = true

        // Subtle grey info chip ("first visit")
        guardInfoChip.wantsLayer = true
        guardInfoChip.layer?.cornerRadius = 5
        guardInfoChip.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
        guardInfoChip.identifier = NSUserInterfaceItemIdentifier("header-guard-info-chip")
        guardInfoChip.translatesAutoresizingMaskIntoConstraints = false

        guardInfoLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        guardInfoLabel.textColor = NSColor(calibratedWhite: 0.74, alpha: 1)
        guardInfoLabel.alignment = .left
        guardInfoLabel.maximumNumberOfLines = 1
        guardInfoLabel.lineBreakMode = .byTruncatingTail
        guardInfoLabel.identifier = NSUserInterfaceItemIdentifier("header-guard-info-label")
        guardInfoLabel.translatesAutoresizingMaskIntoConstraints = false
        guardInfoChip.addSubview(guardInfoLabel)
        guardInfoChip.isHidden = true

        badgesRow.addArrangedSubview(safeLinkPill)
        badgesRow.addArrangedSubview(guardInfoChip)
        badgesRow.isHidden = true

        // Phishing guard warn/danger banner
        guardBanner.wantsLayer = true
        guardBanner.layer?.cornerRadius = 6
        guardBanner.identifier = NSUserInterfaceItemIdentifier("header-guard-banner")
        guardBanner.translatesAutoresizingMaskIntoConstraints = false

        guardBannerStack.orientation = .vertical
        guardBannerStack.alignment = .leading
        guardBannerStack.spacing = 3
        guardBannerStack.detachesHiddenViews = true
        guardBannerStack.translatesAutoresizingMaskIntoConstraints = false
        guardBanner.addSubview(guardBannerStack)

        guardReasonLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        guardReasonLabel.alignment = .left
        guardReasonLabel.lineBreakMode = .byTruncatingTail
        guardReasonLabel.maximumNumberOfLines = 2
        guardReasonLabel.cell?.wraps = true
        guardReasonLabel.cell?.usesSingleLineMode = false
        guardReasonLabel.cell?.truncatesLastVisibleLine = true
        guardReasonLabel.preferredMaxLayoutWidth = Self.warningContentWidth
        guardReasonLabel.identifier = NSUserInterfaceItemIdentifier("header-guard-reason")
        guardReasonLabel.translatesAutoresizingMaskIntoConstraints = false

        guardConfirmLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        guardConfirmLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.90, blue: 0.60, alpha: 1)
        guardConfirmLabel.alignment = .left
        guardConfirmLabel.maximumNumberOfLines = 1
        guardConfirmLabel.lineBreakMode = .byTruncatingTail
        guardConfirmLabel.identifier = NSUserInterfaceItemIdentifier("header-guard-confirm")
        guardConfirmLabel.translatesAutoresizingMaskIntoConstraints = false
        guardConfirmLabel.isHidden = true

        // Headline plus the strongest reason. The resting hint explains the double press before the first key.
        guardHeadlineLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        guardHeadlineLabel.alignment = .left
        guardHeadlineLabel.maximumNumberOfLines = 1
        guardHeadlineLabel.lineBreakMode = .byTruncatingTail
        guardHeadlineLabel.identifier = NSUserInterfaceItemIdentifier("header-guard-headline")
        guardHeadlineLabel.translatesAutoresizingMaskIntoConstraints = false
        guardHeadlineLabel.isHidden = true

        guardHintLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        guardHintLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.90, blue: 0.60, alpha: 1)
        guardHintLabel.alignment = .left
        guardHintLabel.maximumNumberOfLines = 1
        guardHintLabel.lineBreakMode = .byTruncatingTail
        guardHintLabel.identifier = NSUserInterfaceItemIdentifier("header-guard-hint")
        guardHintLabel.translatesAutoresizingMaskIntoConstraints = false
        guardHintLabel.isHidden = true

        guardBannerStack.addArrangedSubview(guardHeadlineLabel)
        guardBannerStack.addArrangedSubview(guardReasonLabel)
        guardBannerStack.addArrangedSubview(guardHintLabel)
        guardBannerStack.addArrangedSubview(guardConfirmLabel)
        guardBanner.isHidden = true

        // Warning banner under header content (for routing/profile issues)
        warningBanner.wantsLayer = true
        warningBanner.layer?.cornerRadius = 6
        warningBanner.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.12).cgColor
        warningBanner.identifier = NSUserInterfaceItemIdentifier("header-warning-banner")
        warningBanner.translatesAutoresizingMaskIntoConstraints = false

        warningLabel.font = Self.warningFont
        warningLabel.textColor = .systemYellow
        warningLabel.alignment = .left
        warningLabel.lineBreakMode = .byTruncatingTail
        warningLabel.maximumNumberOfLines = 2
        warningLabel.cell?.wraps = true
        warningLabel.cell?.usesSingleLineMode = false
        warningLabel.cell?.truncatesLastVisibleLine = true
        warningLabel.preferredMaxLayoutWidth = Self.warningContentWidth
        warningLabel.identifier = NSUserInterfaceItemIdentifier("header-warning")
        warningLabel.translatesAutoresizingMaskIntoConstraints = false
        warningBanner.addSubview(warningLabel)
        warningBanner.isHidden = true

        headerStack.addArrangedSubview(sourceRow)
        headerStack.addArrangedSubview(primaryLabel)
        headerStack.addArrangedSubview(detailRow)
        headerStack.addArrangedSubview(badgesRow)
        headerStack.addArrangedSubview(guardBanner)
        headerStack.addArrangedSubview(warningBanner)
        headerStack.setCustomSpacing(4, after: sourceRow)
        headerStack.setCustomSpacing(2, after: primaryLabel)
        headerStack.setCustomSpacing(6, after: detailRow)
        headerStack.setCustomSpacing(6, after: badgesRow)
        headerStack.setCustomSpacing(6, after: guardBanner)

        headerContainer.addSubview(settingsButton)

        // Divider between header and rows
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(divider)

        // Rows list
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

        let initialSettingsInset: CGFloat = showSettingsButton ? -Self.settingsReservedWidth : 0
        primaryWidthConstraint = primaryLabel.widthAnchor.constraint(
            equalTo: headerStack.widthAnchor,
            constant: initialSettingsInset
        )
        sourceRowMaxWidthConstraint = sourceRow.widthAnchor.constraint(
            lessThanOrEqualTo: headerStack.widthAnchor,
            constant: initialSettingsInset
        )

        let headerWidthConstraint = headerContainer.widthAnchor.constraint(equalToConstant: Self.width)
        headerWidthConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            headerWidthConstraint,
            headerContainer.topAnchor.constraint(equalTo: background.topAnchor),
            headerContainer.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            headerContainer.trailingAnchor.constraint(equalTo: background.trailingAnchor),

            guardAccentBar.topAnchor.constraint(equalTo: headerContainer.topAnchor),
            guardAccentBar.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            guardAccentBar.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            guardAccentBar.heightAnchor.constraint(equalToConstant: 3),

            headerStack.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: Self.headerTopPadding),
            headerStack.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: Self.headerHorizontalInset),
            headerStack.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -Self.headerHorizontalInset),
            headerStack.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -Self.headerBottomPadding),

            sourceIconView.widthAnchor.constraint(equalToConstant: 14),
            sourceIconView.heightAnchor.constraint(equalToConstant: 14),
            sourceRowMaxWidthConstraint,
            primaryWidthConstraint,
            detailRow.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor),
            queryChipLabel.leadingAnchor.constraint(equalTo: queryChip.leadingAnchor, constant: 5),
            queryChipLabel.trailingAnchor.constraint(equalTo: queryChip.trailingAnchor, constant: -5),
            queryChipLabel.topAnchor.constraint(equalTo: queryChip.topAnchor, constant: 1.5),
            queryChipLabel.bottomAnchor.constraint(equalTo: queryChip.bottomAnchor, constant: -1.5),

            badgesRow.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor),
            safeLinkLabel.leadingAnchor.constraint(equalTo: safeLinkPill.leadingAnchor, constant: 7),
            safeLinkLabel.trailingAnchor.constraint(equalTo: safeLinkPill.trailingAnchor, constant: -7),
            safeLinkLabel.topAnchor.constraint(equalTo: safeLinkPill.topAnchor, constant: 2),
            safeLinkLabel.bottomAnchor.constraint(equalTo: safeLinkPill.bottomAnchor, constant: -2),

            guardInfoLabel.leadingAnchor.constraint(equalTo: guardInfoChip.leadingAnchor, constant: 7),
            guardInfoLabel.trailingAnchor.constraint(equalTo: guardInfoChip.trailingAnchor, constant: -7),
            guardInfoLabel.topAnchor.constraint(equalTo: guardInfoChip.topAnchor, constant: 2),
            guardInfoLabel.bottomAnchor.constraint(equalTo: guardInfoChip.bottomAnchor, constant: -2),

            guardBanner.widthAnchor.constraint(equalTo: headerStack.widthAnchor),
            guardBannerStack.leadingAnchor.constraint(equalTo: guardBanner.leadingAnchor, constant: 8),
            guardBannerStack.trailingAnchor.constraint(equalTo: guardBanner.trailingAnchor, constant: -8),
            guardBannerStack.topAnchor.constraint(equalTo: guardBanner.topAnchor, constant: 5),
            guardBannerStack.bottomAnchor.constraint(equalTo: guardBanner.bottomAnchor, constant: -5),

            warningBanner.widthAnchor.constraint(equalTo: headerStack.widthAnchor),
            warningLabel.leadingAnchor.constraint(equalTo: warningBanner.leadingAnchor, constant: 8),
            warningLabel.trailingAnchor.constraint(equalTo: warningBanner.trailingAnchor, constant: -8),
            warningLabel.topAnchor.constraint(equalTo: warningBanner.topAnchor, constant: 5),
            warningLabel.bottomAnchor.constraint(equalTo: warningBanner.bottomAnchor, constant: -5),

            settingsButton.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 12),
            settingsButton.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -10),
            settingsButton.widthAnchor.constraint(equalToConstant: 24),
            settingsButton.heightAnchor.constraint(equalToConstant: 24),

            divider.topAnchor.constraint(equalTo: headerContainer.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: Self.dividerHeight),

            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])

        configure(rows: rows, header: header, sourceApp: sourceApp, issues: issues, guardAssessment: guardAssessment, showSettingsButton: showSettingsButton)
    }

    required init?(coder: NSCoder) { nil }

    func contentSize(forRowCount count: Int) -> NSSize {
        let rowsHeight = CGFloat(min(count, 7)) * Self.rowHeight + Self.listPadding
        return NSSize(width: Self.width, height: cachedHeaderHeight + Self.dividerHeight + rowsHeight)
    }

    fileprivate func configure(
        rows: [ChooserRowItem],
        header: HeaderDisplay,
        sourceApp: SourceApp?,
        issues: [String],
        guardAssessment: PhishingAssessment,
        showSettingsButton: Bool
    ) {
        pendingDangerConfirmIndex = nil
        updateHeader(header, sourceApp: sourceApp, issues: issues, guardAssessment: guardAssessment, showSettingsButton: showSettingsButton)
        scroll.hasVerticalScroller = rows.count > 7
        let isDanger = guardAssessment.level == .danger
        selectedIndex = isDanger ? nil : 0

        if !hasCopiedFeedback && rows == rowItems && activeRows.count == rows.count {
            for (index, row) in activeRows.enumerated() {
                row.resetHover()
                row.isDangerMode = isDanger
                row.isDangerArmed = false
                row.isSelectedRow = selectedIndex == index
            }
            resetScrollToTop()
            return
        }

        hasCopiedFeedback = false
        rowItems = rows

        while activeRows.count > rows.count {
            let row = activeRows.removeLast()
            row.resetHover()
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
            row.resetHover()
            row.configure(item: item, shortcut: index < 9 ? index + 1 : nil)
            row.isDangerMode = isDanger
            row.isDangerArmed = false
            row.isSelectedRow = selectedIndex == index
        }
        resetScrollToTop()
    }

    func appendGuardSignals(_ signals: [PhishingSignal]) {
        guard let header = lastHeader else { return }
        let previousLevel = lastGuardAssessment.level
        let merged = lastGuardAssessment.merging(signals)
        guard merged != lastGuardAssessment else { return }
        let newlyEscalatedToDanger = previousLevel != .danger && merged.level == .danger
        let preserveDangerConfirm = previousLevel == .danger && merged.level == .danger && pendingDangerConfirmIndex != nil
        updateHeader(
            header,
            sourceApp: lastSourceApp,
            issues: lastIssues ?? [],
            guardAssessment: merged,
            showSettingsButton: lastShowSettingsButton ?? true,
            preserveDangerConfirm: preserveDangerConfirm
        )
        if newlyEscalatedToDanger {
            selectedIndex = nil
            pendingDangerConfirmIndex = nil
            for row in activeRows {
                row.isDangerMode = true
                row.isDangerArmed = false
                row.isSelectedRow = false
            }
        }
    }

    private func updateHeader(
        _ header: HeaderDisplay,
        sourceApp: SourceApp?,
        issues: [String],
        guardAssessment: PhishingAssessment,
        showSettingsButton: Bool,
        preserveDangerConfirm: Bool = false
    ) {
        let isFirst = !hasConfiguredHeader
        let settingsChanged = isFirst || lastShowSettingsButton != showSettingsButton
        let sourceChanged = isFirst || lastSourceApp != sourceApp
        let headerChanged = isFirst || lastHeader != header
        let issuesChanged = isFirst || lastIssues != issues
        let guardChanged = isFirst || lastGuardAssessment != guardAssessment || (!preserveDangerConfirm && !guardConfirmLabel.isHidden)

        guard settingsChanged || sourceChanged || headerChanged || issuesChanged || guardChanged else {
            return
        }

        let prevHadSource = lastSourceApp != nil
        let prevHadDetail = lastHeader?.hasDetailLine ?? false
        let prevHadQueryChip = (lastHeader?.queryParamCount ?? 0) > 0
        let prevWrapped = lastHeader?.isWrapped ?? false
        let prevHadIssues = !(lastIssues?.isEmpty ?? true)
        let prevPrimaryKind = lastHeader?.primary.isHostStyle
        let prevGuardLevel = lastGuardAssessment.level
        let prevHadInfoChip = !guardInfoChip.isHidden
        let prevHadGuardBanner = !guardBanner.isHidden
        let prevHadConfirm = !guardConfirmLabel.isHidden

        hasConfiguredHeader = true

        if settingsChanged {
            lastShowSettingsButton = showSettingsButton
            settingsButton.isHidden = !showSettingsButton
            let inset: CGFloat = showSettingsButton ? -Self.settingsReservedWidth : 0
            primaryWidthConstraint.constant = inset
            sourceRowMaxWidthConstraint.constant = inset
        }

        if sourceChanged {
            lastSourceApp = sourceApp
            if let sourceApp {
                sourceRow.isHidden = false
                sourceLabel.stringValue = sourceApp.displayLabel
                let icon = AppAssetCache.shared.icon(for: sourceApp, pointSize: 14)
                sourceIconView.image = icon
                sourceIconView.isHidden = icon == nil
            } else {
                sourceRow.isHidden = true
                sourceLabel.stringValue = ""
                sourceIconView.image = nil
                sourceIconView.isHidden = true
            }
        }

        if headerChanged {
            lastHeader = header
            Self.applyPrimaryHeader(header.primary, to: primaryLabel)

            if let detail = header.detail {
                detailLabel.isHidden = false
                detailLabel.stringValue = detail
            } else {
                detailLabel.isHidden = true
                detailLabel.stringValue = ""
            }

            if let chipText = header.queryParamChipText {
                queryChip.isHidden = false
                queryChipLabel.stringValue = chipText
            } else {
                queryChip.isHidden = true
                queryChipLabel.stringValue = ""
            }

            detailRow.isHidden = !header.hasDetailLine
            safeLinkPill.isHidden = !header.isWrapped
        }

        if headerChanged || guardChanged {
            let fullTooltip: String
            if let guardTip = guardAssessment.allReasonsTooltip {
                fullTooltip = header.tooltip + "\n" + guardTip
            } else {
                fullTooltip = header.tooltip
            }
            headerContainer.toolTip = fullTooltip
            primaryLabel.toolTip = fullTooltip
            detailRow.toolTip = fullTooltip
            detailLabel.toolTip = fullTooltip
            queryChip.toolTip = fullTooltip
            safeLinkPill.toolTip = fullTooltip
        }

        if guardChanged {
            lastGuardAssessment = guardAssessment
            applyGuardAppearance(guardAssessment, preserveDangerConfirm: preserveDangerConfirm)
        }

        badgesRow.isHidden = safeLinkPill.isHidden && guardInfoChip.isHidden

        if issuesChanged {
            lastIssues = issues
            if issues.isEmpty {
                warningBanner.isHidden = true
                warningLabel.stringValue = ""
                warningBanner.toolTip = nil
            } else {
                warningBanner.isHidden = false
                warningLabel.stringValue = "⚠ " + issues.joined(separator: " · ")
                warningBanner.toolTip = issues.joined(separator: "\n")
            }
        }

        let heightCouldChange = isFirst
            || prevHadSource != (sourceApp != nil)
            || prevHadDetail != header.hasDetailLine
            || prevHadQueryChip != (header.queryParamCount > 0)
            || prevWrapped != header.isWrapped
            || prevHadIssues != !issues.isEmpty
            || (issuesChanged && !issues.isEmpty)
            || prevPrimaryKind != header.primary.isHostStyle
            || prevGuardLevel != guardAssessment.level
            || prevHadInfoChip != !guardInfoChip.isHidden
            || prevHadGuardBanner != !guardBanner.isHidden
            || (guardChanged && !guardBanner.isHidden)
            || prevHadConfirm != !guardConfirmLabel.isHidden

        if heightCouldChange {
            primaryLabel.invalidateIntrinsicContentSize()
            cachedHeaderHeight = ceil(headerContainer.fittingSize.height)
        }
    }

    private func applyGuardAppearance(_ assessment: PhishingAssessment, preserveDangerConfirm: Bool = false) {
        if !preserveDangerConfirm {
            guardConfirmLabel.isHidden = true
            guardConfirmLabel.stringValue = ""
        }

        switch assessment.level {
        case .none:
            guardAccentBar.isHidden = true
            headerContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.03).cgColor
            divider.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
            guardInfoChip.isHidden = true
            guardInfoLabel.stringValue = ""
            guardInfoChip.toolTip = nil
            hideGuardBanner()

        case .info:
            guardAccentBar.isHidden = true
            headerContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.03).cgColor
            divider.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
            if let chipText = assessment.infoChipText {
                guardInfoChip.isHidden = false
                guardInfoLabel.stringValue = chipText
                guardInfoLabel.textColor = NSColor(calibratedWhite: 0.74, alpha: 1)
                guardInfoChip.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
                guardInfoChip.toolTip = assessment.allReasonsTooltip
            } else {
                guardInfoChip.isHidden = true
                guardInfoLabel.stringValue = ""
                guardInfoChip.toolTip = nil
            }
            hideGuardBanner()

        case .warn:
            guardAccentBar.isHidden = false
            guardAccentBar.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.66, blue: 0.16, alpha: 0.95).cgColor
            headerContainer.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.66, blue: 0.16, alpha: 0.10).cgColor
            divider.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.66, blue: 0.16, alpha: 0.30).cgColor

            if assessment.hasFirstVisit {
                guardInfoChip.isHidden = false
                guardInfoLabel.stringValue = "first visit"
                guardInfoLabel.textColor = NSColor(calibratedWhite: 0.74, alpha: 1)
                guardInfoChip.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.10).cgColor
                guardInfoChip.toolTip = assessment.allReasonsTooltip
            } else {
                guardInfoChip.isHidden = true
                guardInfoLabel.stringValue = ""
                guardInfoChip.toolTip = nil
            }

            guardBanner.isHidden = false
            guardBanner.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.66, blue: 0.16, alpha: 0.16).cgColor
            guardBanner.layer?.borderWidth = 0.5
            guardBanner.layer?.borderColor = NSColor(calibratedRed: 0.96, green: 0.66, blue: 0.16, alpha: 0.35).cgColor
            guardHeadlineLabel.isHidden = false
            guardHeadlineLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.48, alpha: 1)
            guardHeadlineLabel.stringValue = "Check this link"
            guardReasonLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.83, blue: 0.44, alpha: 1)
            guardReasonLabel.stringValue = Self.primaryBannerReason(assessment)
            setRestingDangerHint(visible: false)
            guardBanner.toolTip = assessment.allReasonsTooltip

        case .danger:
            guardAccentBar.isHidden = false
            guardAccentBar.layer?.backgroundColor = NSColor(calibratedRed: 0.95, green: 0.26, blue: 0.26, alpha: 1).cgColor
            headerContainer.layer?.backgroundColor = NSColor(calibratedRed: 0.72, green: 0.12, blue: 0.14, alpha: 0.44).cgColor
            divider.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.32, blue: 0.32, alpha: 0.48).cgColor

            if assessment.hasFirstVisit {
                guardInfoChip.isHidden = false
                guardInfoLabel.stringValue = "first visit"
                guardInfoChip.toolTip = assessment.allReasonsTooltip
            } else {
                guardInfoChip.isHidden = true
                guardInfoLabel.stringValue = ""
                guardInfoChip.toolTip = nil
            }

            guardBanner.isHidden = false
            guardBanner.layer?.backgroundColor = NSColor(calibratedRed: 0.95, green: 0.22, blue: 0.22, alpha: 0.24).cgColor
            guardBanner.layer?.borderWidth = 1
            guardBanner.layer?.borderColor = NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.72, alpha: 0.9).cgColor
            guardHeadlineLabel.isHidden = false
            guardHeadlineLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.94, blue: 0.94, alpha: 1)
            guardHeadlineLabel.stringValue = "This looks like phishing"
            guardReasonLabel.textColor = NSColor(calibratedWhite: 0.98, alpha: 1)
            guardReasonLabel.stringValue = Self.primaryBannerReason(assessment)
            if assessment.hasFirstVisit {
                guardInfoLabel.textColor = NSColor(calibratedWhite: 0.94, alpha: 1)
                guardInfoChip.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.18).cgColor
            }
            let keepArmedConfirm = preserveDangerConfirm && !guardConfirmLabel.isHidden
            setRestingDangerHint(visible: !keepArmedConfirm)
            guardBanner.toolTip = assessment.allReasonsTooltip
        }
    }

    private func hideGuardBanner() {
        guardBanner.isHidden = true
        guardHeadlineLabel.isHidden = true
        guardHeadlineLabel.stringValue = ""
        guardReasonLabel.stringValue = ""
        setRestingDangerHint(visible: false)
        guardBanner.toolTip = nil
    }

    private func setRestingDangerHint(visible: Bool) {
        guardHintLabel.isHidden = !visible
        guardHintLabel.stringValue = visible ? "Press a number twice to open" : ""
    }

    private static func primaryBannerReason(_ assessment: PhishingAssessment) -> String {
        assessment.bannerReasons.first ?? ""
    }

    private static func applyPrimaryHeader(_ primary: HeaderDisplay.Primary, to label: NSTextField) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingMiddle
        switch primary {
        case .host(let parts):
            label.font = Self.primaryHostFont
            let attributed = NSMutableAttributedString()
            let boldAttributes: [NSAttributedString.Key: Any] = [
                .font: Self.primaryHostFont,
                .foregroundColor: NSColor(calibratedWhite: 0.96, alpha: 1),
                .paragraphStyle: paragraph
            ]
            attributed.append(NSAttributedString(string: parts.registrableDomain, attributes: boldAttributes))
            if !parts.suffix.isEmpty {
                let suffixAttributes: [NSAttributedString.Key: Any] = [
                    .font: Self.primaryHostSuffixFont,
                    .foregroundColor: NSColor(calibratedWhite: 0.56, alpha: 1),
                    .paragraphStyle: paragraph
                ]
                attributed.append(NSAttributedString(string: parts.suffix, attributes: suffixAttributes))
            }
            label.attributedStringValue = attributed
            label.lineBreakMode = .byTruncatingMiddle

        case .recipients(let displayed, let overflowCount):
            label.font = Self.primaryOtherFont
            let attributed = NSMutableAttributedString()
            let addressAttributes: [NSAttributedString.Key: Any] = [
                .font: Self.primaryOtherFont,
                .foregroundColor: NSColor(calibratedWhite: 0.96, alpha: 1),
                .paragraphStyle: paragraph
            ]
            attributed.append(NSAttributedString(string: displayed, attributes: addressAttributes))
            if overflowCount > 0 {
                let overflowAttributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 20, weight: .medium),
                    .foregroundColor: NSColor(calibratedWhite: 0.58, alpha: 1),
                    .paragraphStyle: paragraph
                ]
                attributed.append(NSAttributedString(string: " +\(overflowCount)", attributes: overflowAttributes))
            }
            label.attributedStringValue = attributed
            label.lineBreakMode = .byTruncatingMiddle

        case .plain(let text):
            label.font = Self.primaryOtherFont
            let attributes: [NSAttributedString.Key: Any] = [
                .font: Self.primaryOtherFont,
                .foregroundColor: NSColor(calibratedWhite: 0.96, alpha: 1),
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
            return self.handleKeyDown(keyCode: event.keyCode, characters: event.characters, isARepeat: event.isARepeat) ? nil : event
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
            if self.lastGuardAssessment.level == .danger {
                return
            }
            self.updateSelection(to: index)
        }
        return row
    }

    private func resetScrollToTop() {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func handleKeyDown(keyCode: UInt16, characters: String?, isARepeat: Bool = false) -> Bool {
        let isDanger = lastGuardAssessment.level == .danger
        switch keyCode {
        case 53: // Escape
            if let dismissWindow {
                dismissWindow()
            } else {
                view.window?.close()
            }
            return true
        case 36, 76: // Return, Keypad Enter
            if isDanger { return true }
            activateSelectedRow()
            return true
        case 125: // Down arrow
            if isDanger { return true }
            if rowCount > 0 { updateSelection(to: ((selectedIndex ?? -1) + 1) % rowCount) }
            return true
        case 126: // Up arrow
            if isDanger { return true }
            if rowCount > 0 { updateSelection(to: ((selectedIndex ?? 0) - 1 + rowCount) % rowCount) }
            return true
        default:
            if let text = characters, let number = Int(text), (1...min(9, rowCount)).contains(number) {
                let targetIndex = number - 1
                if isDanger {
                    if isARepeat { return true }
                    if pendingDangerConfirmIndex == targetIndex {
                        clearDangerConfirm()
                        activateRow(at: targetIndex)
                    } else {
                        armDangerConfirm(forRowIndex: targetIndex, number: number)
                    }
                    return true
                }
                activateRow(at: targetIndex)
                return true
            }
            return false
        }
    }

    func handleRowClick(at index: Int) {
        guard (0..<rowCount).contains(index) else { return }
        if lastGuardAssessment.level == .danger {
            if pendingDangerConfirmIndex == index {
                clearDangerConfirm()
                activateRow(at: index)
            } else {
                armDangerConfirm(forRowIndex: index, triggeredByClick: true)
            }
            return
        }
        activateRow(at: index)
    }

    func clearDangerConfirm() {
        let wasVisible = !guardConfirmLabel.isHidden
        pendingDangerConfirmIndex = nil
        for row in activeRows {
            row.isDangerArmed = false
        }
        guardConfirmLabel.isHidden = true
        guardConfirmLabel.stringValue = ""
        if lastGuardAssessment.level == .danger {
            setRestingDangerHint(visible: true)
        }
        if wasVisible {
            cachedHeaderHeight = ceil(headerContainer.fittingSize.height)
            onPreferredSizeChanged?()
        }
    }

    private func armDangerConfirm(forRowIndex index: Int, number: Int? = nil, triggeredByClick: Bool = false) {
        guard activeRows.indices.contains(index) else { return }
        pendingDangerConfirmIndex = index
        for (i, item) in activeRows.enumerated() {
            item.isDangerArmed = (i == index)
        }
        let wasHidden = guardConfirmLabel.isHidden
        if triggeredByClick {
            guardConfirmLabel.stringValue = "click again to open anyway"
        } else if let number {
            guardConfirmLabel.stringValue = "press \(number) again to open anyway"
        } else {
            guardConfirmLabel.stringValue = "select again to open anyway"
        }
        guardConfirmLabel.isHidden = false
        setRestingDangerHint(visible: false)
        if wasHidden {
            cachedHeaderHeight = ceil(headerContainer.fittingSize.height)
            onPreferredSizeChanged?()
        }
    }

    func activateSelectedRow() {
        guard lastGuardAssessment.level != .danger, let selectedIndex else { return }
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

    @objc private func selectRow(_ sender: NSButton) { handleRowClick(at: sender.tag) }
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
    var isDangerMode = false {
        didSet {
            if !isDangerMode { isHovered = false }
            if mode == .browser { updateBadge(isDangerMode ? nil : promotionBadge) }
            updateBackground()
        }
    }
    var isDangerArmed = false { didSet { updateBackground() } }
    private var isHovered = false { didSet { updateBackground() } }
    var onHover: (() -> Void)?

    func resetHover() {
        if isHovered { isHovered = false }
    }

    private var mode: Mode = .none
    private var promotionBadge: PromotionBadge?
    private var displayedBadge: PromotionBadge?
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
        case .browser(let destination, let promotionBadge):
            ensureBrowserMode()
            self.promotionBadge = promotionBadge
            updateBadge(isDangerMode ? nil : promotionBadge)
            toolTip = destination == .notion ? "Opens with accounts signed into Notion" : destination.displayName
            setAccessibilityLabel(promotionBadge.map { "\(destination.displayName), \($0.rawValue)" } ?? destination.displayName)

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
            promotionBadge = nil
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
        displayedBadge = nil
        mode = .browser
    }

    private func updateBadge(_ nextBadge: PromotionBadge?) {
        guard nextBadge != displayedBadge else { return }
        if let nextBadge {
            badge.stringValue = nextBadge.rawValue
            switch nextBadge {
            case .suggested, .usual:
                badgeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.16).cgColor
                badge.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)
            case .used:
                badgeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.09).cgColor
                badge.textColor = NSColor(calibratedWhite: 0.68, alpha: 1)
            }
            if displayedBadge == nil {
                profileTrailingToIconConstraint.isActive = false
                addSubview(badgeContainer)
                NSLayoutConstraint.activate(suggestedBadgeConstraints)
            }
            displayedBadge = nextBadge
        } else {
            NSLayoutConstraint.deactivate(suggestedBadgeConstraints)
            badgeContainer.removeFromSuperview()
            profileTrailingToIconConstraint.isActive = true
            displayedBadge = nil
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
            displayedBadge = nil
            promotionBadge = nil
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

    override func mouseEntered(with event: NSEvent) {
        if isDangerMode { isHovered = true }
        onHover?()
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered { isHovered = false }
    }

    private func updateBackground() {
        if isDangerArmed {
            layer?.backgroundColor = NSColor(calibratedRed: 0.78, green: 0.16, blue: 0.18, alpha: 0.85).cgColor
        } else if isSelectedRow {
            layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.35, blue: 0.83, alpha: 1).cgColor
        } else if isDangerMode && isHovered {
            layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        } else if let promotionBadge, promotionBadge != .used, !isDangerMode {
            layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.35, blue: 0.83, alpha: 0.28).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}
