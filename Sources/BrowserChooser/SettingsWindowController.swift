import AppKit

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static let matchKinds: [RoutingMatchKind] = [.host, .urlDomain, .urlText, .urlAccount]

    private let store: RoutingRuleStore
    private let guardSettings: PhishingGuardSettings
    private let historySettings: HistorySettings
    private let smartPicksStore: SmartPicksStore
    private let linkHistoryStore: LinkHistoryStore
    private let profiles: [BrowserProfile]
    private let closed: @MainActor () -> Void
    private let hostField = NSTextField()
    private let pathField = NSTextField()
    private let matchPicker = NSPopUpButton()
    private let profilePicker = NSPopUpButton()
    private let enabledButton = NSButton(checkboxWithTitle: "Enabled", target: nil, action: nil)
    private let errorLabel = NSTextField(labelWithString: "")
    private let rulesStack = NSStackView()
    private let phishingGuardEnabledButton = NSButton(checkboxWithTitle: "Enable phishing guard (offline)", target: nil, action: nil)
    private let phishingGuardRDAPButton = NSButton(checkboxWithTitle: "Check domain age online (sends only the domain to rdap.org)", target: nil, action: nil)
    private let smartListEnabledButton = NSButton(checkboxWithTitle: "Remember profile picks per site (smart list)", target: nil, action: nil)
    private let historyLogEnabledButton = NSButton(checkboxWithTitle: "Log opened links locally for 7 days (sanitized)", target: nil, action: nil)
    private let historyActionStatusLabel = NSTextField(labelWithString: "")
    private var editingID: String?

    init(
        store: RoutingRuleStore,
        profiles: [BrowserProfile],
        guardSettings: PhishingGuardSettings = PhishingGuardSettings(),
        historySettings: HistorySettings = .disabled,
        smartPicksStore: SmartPicksStore = .disabled,
        linkHistoryStore: LinkHistoryStore = .disabled,
        closed: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.guardSettings = guardSettings
        self.historySettings = historySettings
        self.smartPicksStore = smartPicksStore
        self.linkHistoryStore = linkHistoryStore
        self.profiles = profiles
        self.closed = closed
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 560, height: 600)
        window.title = "Routing settings"
        window.center()
        super.init(window: window)
        window.delegate = self

        let content = NSView()
        window.contentView = content
        let heading = NSTextField(labelWithString: "Always open matching links in a profile")
        heading.font = .systemFont(ofSize: 16, weight: .semibold)
        let hint = NSTextField(labelWithString: "Enter a host, domain, or account. Account and host rules take priority.")
        hint.textColor = .secondaryLabelColor
        matchPicker.addItems(withTitles: ["Exact host", "Domain in URL (including emails)", "Text anywhere in URL", "Account in URL (authuser / login_hint)"])
        matchPicker.target = self
        matchPicker.action = #selector(matchKindChanged)
        hostField.placeholderString = "work.example.com"
        let pathHint = NSTextField(labelWithString: "Optional path prefix (whole segments only)")
        pathHint.textColor = .secondaryLabelColor
        pathField.placeholderString = "/acme"
        profilePicker.addItems(withTitles: profiles.map(\.displayName))
        let saveButton = NSButton(title: "Save rule", target: self, action: #selector(saveRule))
        let cancelButton = NSButton(title: "Cancel edit", target: self, action: #selector(cancelEdit))
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        rulesStack.orientation = .vertical
        rulesStack.alignment = .leading
        rulesStack.spacing = 6
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = rulesStack

        let guardSeparator = NSBox()
        guardSeparator.boxType = .separator
        let guardHeading = NSTextField(labelWithString: "Phishing guard")
        guardHeading.font = .systemFont(ofSize: 14, weight: .semibold)
        phishingGuardEnabledButton.target = self
        phishingGuardEnabledButton.action = #selector(phishingGuardEnabledChanged)
        phishingGuardEnabledButton.identifier = NSUserInterfaceItemIdentifier("settings-phishing-guard-enabled")
        phishingGuardEnabledButton.state = guardSettings.isEnabled ? .on : .off

        phishingGuardRDAPButton.target = self
        phishingGuardRDAPButton.action = #selector(phishingGuardRDAPChanged)
        phishingGuardRDAPButton.identifier = NSUserInterfaceItemIdentifier("settings-phishing-guard-rdap")
        phishingGuardRDAPButton.state = guardSettings.checkDomainAgeOnline ? .on : .off
        phishingGuardRDAPButton.isEnabled = guardSettings.isEnabled

        let historySeparator = NSBox()
        historySeparator.boxType = .separator
        let historyHeading = NSTextField(labelWithString: "Smart list & history")
        historyHeading.font = .systemFont(ofSize: 14, weight: .semibold)
        smartListEnabledButton.target = self
        smartListEnabledButton.action = #selector(smartListEnabledChanged)
        smartListEnabledButton.identifier = NSUserInterfaceItemIdentifier("settings-smart-list-enabled")
        smartListEnabledButton.state = historySettings.smartListEnabled ? .on : .off

        historyLogEnabledButton.target = self
        historyLogEnabledButton.action = #selector(historyLogEnabledChanged)
        historyLogEnabledButton.identifier = NSUserInterfaceItemIdentifier("settings-history-log-enabled")
        historyLogEnabledButton.state = historySettings.historyLogEnabled ? .on : .off

        let historyHintLabel = NSTextField(labelWithString: "Disabling deletes the 7-day log. Smart list stays separate.")
        historyHintLabel.font = .systemFont(ofSize: 11)
        historyHintLabel.textColor = .secondaryLabelColor

        let clearSmartPicksButton = NSButton(title: "Clear learned picks", target: self, action: #selector(clearSmartPicks))
        clearSmartPicksButton.identifier = NSUserInterfaceItemIdentifier("settings-clear-smart-picks")
        let clearHistoryLogButton = NSButton(title: "Clear 7-day log", target: self, action: #selector(clearHistoryLog))
        clearHistoryLogButton.identifier = NSUserInterfaceItemIdentifier("settings-clear-history-log")
        historyActionStatusLabel.font = .systemFont(ofSize: 11)
        historyActionStatusLabel.textColor = .secondaryLabelColor
        historyActionStatusLabel.identifier = NSUserInterfaceItemIdentifier("settings-history-status")

        for view in [heading, hint, matchPicker, hostField, pathHint, pathField, profilePicker, enabledButton, saveButton, cancelButton, errorLabel, scroll, guardSeparator, guardHeading, phishingGuardEnabledButton, phishingGuardRDAPButton, historySeparator, historyHeading, smartListEnabledButton, historyLogEnabledButton, historyHintLabel, clearSmartPicksButton, clearHistoryLogButton, historyActionStatusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22), heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            hint.leadingAnchor.constraint(equalTo: heading.leadingAnchor), hint.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            matchPicker.leadingAnchor.constraint(equalTo: heading.leadingAnchor), matchPicker.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 12),
            hostField.leadingAnchor.constraint(equalTo: heading.leadingAnchor), hostField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22), hostField.topAnchor.constraint(equalTo: matchPicker.bottomAnchor, constant: 8),
            pathHint.leadingAnchor.constraint(equalTo: heading.leadingAnchor), pathHint.topAnchor.constraint(equalTo: hostField.bottomAnchor, constant: 12),
            pathField.leadingAnchor.constraint(equalTo: heading.leadingAnchor), pathField.trailingAnchor.constraint(equalTo: hostField.trailingAnchor), pathField.topAnchor.constraint(equalTo: pathHint.bottomAnchor, constant: 6),
            profilePicker.leadingAnchor.constraint(equalTo: heading.leadingAnchor), profilePicker.topAnchor.constraint(equalTo: pathField.bottomAnchor, constant: 12), profilePicker.widthAnchor.constraint(equalToConstant: 250),
            enabledButton.leadingAnchor.constraint(equalTo: profilePicker.trailingAnchor, constant: 12), enabledButton.centerYAnchor.constraint(equalTo: profilePicker.centerYAnchor),
            saveButton.leadingAnchor.constraint(equalTo: heading.leadingAnchor), saveButton.topAnchor.constraint(equalTo: profilePicker.bottomAnchor, constant: 14),
            cancelButton.leadingAnchor.constraint(equalTo: saveButton.trailingAnchor, constant: 10), cancelButton.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: heading.leadingAnchor), errorLabel.topAnchor.constraint(equalTo: saveButton.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: heading.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            scroll.topAnchor.constraint(equalTo: errorLabel.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: guardSeparator.topAnchor, constant: -12),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            rulesStack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            guardSeparator.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            guardSeparator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            guardSeparator.bottomAnchor.constraint(equalTo: guardHeading.topAnchor, constant: -10),
            guardHeading.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            guardHeading.bottomAnchor.constraint(equalTo: phishingGuardEnabledButton.topAnchor, constant: -6),
            phishingGuardEnabledButton.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            phishingGuardEnabledButton.bottomAnchor.constraint(equalTo: phishingGuardRDAPButton.topAnchor, constant: -5),
            phishingGuardRDAPButton.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            phishingGuardRDAPButton.bottomAnchor.constraint(equalTo: historySeparator.topAnchor, constant: -12),

            historySeparator.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            historySeparator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            historySeparator.bottomAnchor.constraint(equalTo: historyHeading.topAnchor, constant: -10),
            historyHeading.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            historyHeading.bottomAnchor.constraint(equalTo: smartListEnabledButton.topAnchor, constant: -6),
            smartListEnabledButton.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            smartListEnabledButton.bottomAnchor.constraint(equalTo: historyLogEnabledButton.topAnchor, constant: -5),
            historyLogEnabledButton.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            historyLogEnabledButton.bottomAnchor.constraint(equalTo: historyHintLabel.topAnchor, constant: -3),
            historyHintLabel.leadingAnchor.constraint(equalTo: heading.leadingAnchor, constant: 20),
            historyHintLabel.bottomAnchor.constraint(equalTo: clearSmartPicksButton.topAnchor, constant: -8),
            clearSmartPicksButton.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            clearSmartPicksButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            clearHistoryLogButton.leadingAnchor.constraint(equalTo: clearSmartPicksButton.trailingAnchor, constant: 8),
            clearHistoryLogButton.centerYAnchor.constraint(equalTo: clearSmartPicksButton.centerYAnchor),
            historyActionStatusLabel.leadingAnchor.constraint(equalTo: clearHistoryLogButton.trailingAnchor, constant: 10),
            historyActionStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -22),
            historyActionStatusLabel.centerYAnchor.constraint(equalTo: clearSmartPicksButton.centerYAnchor)
        ])
        enabledButton.state = .on
        reloadList()
    }

    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) { closed() }
    var selectedProfileID: String? {
        guard profiles.indices.contains(profilePicker.indexOfSelectedItem) else { return nil }
        return profiles[profilePicker.indexOfSelectedItem].id
    }
    var validationMessage: String? { errorLabel.isHidden ? nil : errorLabel.stringValue }

    @objc private func phishingGuardEnabledChanged() {
        let enabled = phishingGuardEnabledButton.state == .on
        guardSettings.isEnabled = enabled
        phishingGuardRDAPButton.isEnabled = enabled
    }

    @objc private func phishingGuardRDAPChanged() {
        guardSettings.checkDomainAgeOnline = phishingGuardRDAPButton.state == .on
    }

    @objc private func smartListEnabledChanged() {
        historySettings.smartListEnabled = smartListEnabledButton.state == .on
    }

    @objc private func historyLogEnabledChanged() {
        let enabled = historyLogEnabledButton.state == .on
        historySettings.historyLogEnabled = enabled
        if !enabled {
            if linkHistoryStore.clear() {
                historyActionStatusLabel.stringValue = "7-day log deleted."
            } else {
                historyActionStatusLabel.stringValue = "Could not delete 7-day log."
            }
        } else {
            historyActionStatusLabel.stringValue = ""
        }
    }

    @objc private func clearSmartPicks() {
        smartPicksStore.clear()
        historyActionStatusLabel.stringValue = "Cleared learned picks."
    }

    @objc private func clearHistoryLog() {
        if linkHistoryStore.clear() {
            historyActionStatusLabel.stringValue = "Cleared 7-day log."
        } else {
            historyActionStatusLabel.stringValue = "Could not delete 7-day log."
        }
    }

    @objc private func saveRule() {
        do {
            guard let host = RuleRouting.normalizedPattern(hostField.stringValue, for: selectedMatchKind) else {
                throw selectedMatchKind == .urlAccount ? RuleError.invalidAccount : RuleError.invalidHost
            }
            let rawPath = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let pathPrefix: String?
            if selectedMatchKind != .host || rawPath.isEmpty { pathPrefix = nil }
            else { guard let path = RuleRouting.normalizedPathPrefix(rawPath) else { throw RuleError.invalidPathPrefix }; pathPrefix = path }
            guard profilePicker.indexOfSelectedItem >= 0, profilePicker.indexOfSelectedItem < profiles.count else { throw RuleError.invalidProfile }
            var rules = store.load()
            if let editingID { rules.removeAll { $0.id == editingID } }
            let rule = RoutingRule(host: host, profileID: profiles[profilePicker.indexOfSelectedItem].id, enabled: enabledButton.state == .on, pathPrefix: pathPrefix, matchKind: selectedMatchKind == .host ? nil : selectedMatchKind)
            if rules.contains(where: { $0.id == rule.id }) { throw RuleError.duplicateHost }
            rules.append(rule)
            try store.save(rules.sorted { $0.id < $1.id })
            cancelEdit()
            reloadList()
        } catch {
            errorLabel.stringValue = error.localizedDescription
            errorLabel.isHidden = false
        }
    }

    @objc private func cancelEdit() {
        editingID = nil
        hostField.stringValue = ""
        pathField.stringValue = ""
        matchPicker.selectItem(at: 0)
        matchKindChanged()
        enabledButton.state = .on
        errorLabel.isHidden = true
    }

    var selectedMatchKind: RoutingMatchKind {
        let index = max(0, min(Self.matchKinds.count - 1, matchPicker.indexOfSelectedItem))
        return Self.matchKinds[index]
    }

    @objc private func matchKindChanged() {
        pathField.isEnabled = selectedMatchKind == .host
        switch selectedMatchKind {
        case .host, .urlDomain:
            hostField.placeholderString = "work.example.com"
        case .urlText:
            hostField.placeholderString = "keyword"
        case .urlAccount:
            hostField.placeholderString = "name@example.com"
        }
    }

    @objc private func editRule(_ sender: NSButton) {
        beginEditingRule(at: sender.tag)
    }

    func beginEditingRule(at index: Int) {
        let rules = store.load()
        guard rules.indices.contains(index) else { return }
        let rule = rules[index]
        editingID = rule.id
        matchPicker.selectItem(at: Self.matchKinds.firstIndex(of: rule.kind) ?? 0)
        matchKindChanged()
        hostField.stringValue = rule.host
        pathField.stringValue = rule.pathPrefix ?? ""
        if let index = profiles.firstIndex(where: { $0.id == rule.profileID }) { profilePicker.selectItem(at: index) }
        else { profilePicker.select(nil); errorLabel.stringValue = "Saved profile is unavailable. Choose another profile before saving."; errorLabel.isHidden = false }
        enabledButton.state = rule.enabled ? .on : .off
        window?.makeFirstResponder(hostField)
    }

    @objc private func deleteRule(_ sender: NSButton) {
        var rules = store.load()
        guard rules.indices.contains(sender.tag) else { return }
        rules.remove(at: sender.tag)
        do { try store.save(rules); cancelEdit(); reloadList() }
        catch { errorLabel.stringValue = error.localizedDescription; errorLabel.isHidden = false }
    }

    private func reloadList() {
        for view in rulesStack.arrangedSubviews { rulesStack.removeArrangedSubview(view); view.removeFromSuperview() }
        let rules = store.load()
        if rules.isEmpty { rulesStack.addArrangedSubview(NSTextField(labelWithString: "No routing rules yet.")) }
        for (index, rule) in rules.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 10
            let name = profiles.first(where: { $0.id == rule.profileID })?.displayName ?? "Unavailable: \(rule.profileID)"
            let prefix: String
            switch rule.kind {
            case .host: prefix = ""
            case .urlDomain: prefix = "Domain in URL: "
            case .urlText: prefix = "Text in URL: "
            case .urlAccount: prefix = "Account in URL: "
            }
            let label = NSTextField(labelWithString: "\(rule.enabled ? "" : "Off · ")\(prefix)\(rule.host)\(rule.pathPrefix ?? "")  →  \(name)")
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let edit = NSButton(title: "Edit", target: self, action: #selector(editRule(_:)))
            edit.tag = index
            let delete = NSButton(title: "Delete", target: self, action: #selector(deleteRule(_:)))
            delete.tag = index
            for item in [label, edit, delete] { row.addArrangedSubview(item) }
            row.translatesAutoresizingMaskIntoConstraints = false
            rulesStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rulesStack.widthAnchor).isActive = true
        }
    }
}
