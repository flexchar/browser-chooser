import Darwin
import Foundation

struct LinkHistoryEntry: Codable, Equatable, Sendable {
    let timestamp: TimeInterval
    let mode: String
    let host: String
    let accountHint: String?
    let sourceApp: String?
    let sourceAppBundleID: String?
    let sourceAppResolvedBySender: Bool?
    let chosenProfileID: String
    let promotedProfileIDs: [String]
    let promotionSource: String?
    let smartMatchKind: String?
    let chosenRow: Int?
    let matchedRuleKind: String?
    let guardPaused: Bool

    init(
        timestamp: TimeInterval,
        mode: String,
        host: String,
        accountHint: String?,
        sourceApp: String?,
        sourceAppBundleID: String? = nil,
        sourceAppResolvedBySender: Bool? = nil,
        chosenProfileID: String,
        promotedProfileIDs: [String],
        promotionSource: String?,
        smartMatchKind: String? = nil,
        chosenRow: Int? = nil,
        matchedRuleKind: String?,
        guardPaused: Bool
    ) {
        self.timestamp = timestamp
        self.mode = mode
        self.host = host
        self.accountHint = accountHint
        self.sourceApp = sourceApp
        self.sourceAppBundleID = sourceAppBundleID
        self.sourceAppResolvedBySender = sourceAppResolvedBySender
        self.chosenProfileID = chosenProfileID
        self.promotedProfileIDs = promotedProfileIDs
        self.promotionSource = promotionSource
        self.smartMatchKind = smartMatchKind
        self.chosenRow = chosenRow
        self.matchedRuleKind = matchedRuleKind
        self.guardPaused = guardPaused
    }
}

final class LinkHistoryStore: @unchecked Sendable {
    static let retentionDays = 7
    static let retentionSeconds = TimeInterval(retentionDays) * 86_400.0
    static let disabled = LinkHistoryStore()

    private let fileURL: URL?
    private let settings: HistorySettings
    private let fileManager: FileManager
    private let now: @Sendable () -> Date
    private let isLive: Bool
    private let ioQueue = DispatchQueue(label: "dk.lvc.browserchooser.link-history", qos: .utility)
    private static let processFileLock = NSLock()

    init(
        fileURL: URL = PhishingGuardStorage.defaultDirectoryURL().appendingPathComponent("open-history.jsonl"),
        settings: HistorySettings,
        fileManager: FileManager = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.settings = settings
        self.fileManager = fileManager
        self.now = now
        self.isLive = true
    }

    private init() {
        self.fileURL = nil
        self.settings = .disabled
        self.fileManager = .default
        self.now = Date.init
        self.isLive = false
    }

    func recordOpen(
        url: URL,
        mode: String,
        sourceApp: String?,
        sourceAppBundleID: String? = nil,
        sourceAppResolvedBySender: Bool? = nil,
        chosenProfileID: String,
        promotedProfileIDs: [String],
        promotionSource: PromotionSource?,
        smartMatchKind: SmartPicksStore.SmartMatchKind? = nil,
        chosenRow: Int? = nil,
        matchedRuleKind: RoutingMatchKind?,
        guardPaused: Bool
    ) {
        guard isLive,
              settings.historyLogEnabled,
              let fileURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host,
              let host = RuleRouting.normalizedHost(rawHost),
              chosenProfileID == "notion" || BrowserProfile.validID(chosenProfileID) else {
            return
        }

        let cleanSource = Self.sanitizeSourceApp(sourceApp)
        let cleanBundleID = SourceAppKey.rawBundleID(sourceAppBundleID)
        let cleanPromoted = Array(promotedProfileIDs.filter { BrowserProfile.validID($0) }.prefix(2))
        let accountHint = scheme == "https" ? URLAccountExtractor.extractTrustedAccount(from: url) : nil
        let entry = LinkHistoryEntry(
            timestamp: now().timeIntervalSince1970,
            mode: mode,
            host: host,
            accountHint: accountHint,
            sourceApp: cleanSource,
            sourceAppBundleID: cleanBundleID,
            sourceAppResolvedBySender: sourceAppResolvedBySender,
            chosenProfileID: chosenProfileID,
            promotedProfileIDs: cleanPromoted,
            promotionSource: promotionSource?.rawValue,
            smartMatchKind: smartMatchKind?.rawValue,
            chosenRow: chosenRow,
            matchedRuleKind: matchedRuleKind?.rawValue,
            guardPaused: guardPaused
        )

        ioQueue.async { [self] in
            _ = self.withFileLock(fileURL: fileURL, exclusive: true, createIfMissing: true) {
                // Re-check consent under the lock so a concurrent disable/clear is never undone.
                guard self.settings.historyLogEnabled else { return }
                let cutoff = self.now().timeIntervalSince1970 - Self.retentionSeconds
                var entries = self.readEntriesUnlocked(from: fileURL).filter { $0.timestamp >= cutoff }
                entries.append(entry)
                self.writeEntriesAtomicallyUnlocked(entries, to: fileURL)
            }
        }
    }

    func pruneExpired() {
        guard isLive, let fileURL else { return }
        ioQueue.async { [self] in
            let dirURL = fileURL.deletingLastPathComponent()
            let hasLog = self.fileManager.fileExists(atPath: fileURL.path)
            let hasTemp = self.hasTempFiles(in: dirURL, baseName: fileURL.lastPathComponent)
            guard hasLog || hasTemp else { return }
            _ = self.withFileLock(fileURL: fileURL, exclusive: true, createIfMissing: true) {
                self.sweepTempFilesUnlocked(in: dirURL, baseName: fileURL.lastPathComponent)
                guard self.fileManager.fileExists(atPath: fileURL.path) else { return }
                if !self.settings.historyLogEnabled {
                    _ = Darwin.unlink(fileURL.path)
                    return
                }
                let cutoff = self.now().timeIntervalSince1970 - Self.retentionSeconds
                let existing = self.readEntriesUnlocked(from: fileURL)
                let kept = existing.filter { $0.timestamp >= cutoff }
                guard kept.count != existing.count else { return }
                if kept.isEmpty {
                    _ = Darwin.unlink(fileURL.path)
                } else {
                    self.writeEntriesAtomicallyUnlocked(kept, to: fileURL)
                }
            }
        }
    }

    @discardableResult
    func clear() -> Bool {
        guard isLive, let fileURL else { return true }
        return ioQueue.sync {
            let dirURL = fileURL.deletingLastPathComponent()
            let hasLog = self.fileManager.fileExists(atPath: fileURL.path)
            let hasTemp = self.hasTempFiles(in: dirURL, baseName: fileURL.lastPathComponent)
            guard hasLog || hasTemp else { return true }
            return self.withFileLock(fileURL: fileURL, exclusive: true, createIfMissing: true) {
                self.sweepTempFilesUnlocked(in: dirURL, baseName: fileURL.lastPathComponent)
                if Darwin.unlink(fileURL.path) == 0 || errno == ENOENT {
                    return true
                }
                return false
            } ?? false
        }
    }

    func loadEntries(withinDays days: Int? = nil) -> [LinkHistoryEntry] {
        guard isLive, settings.historyLogEnabled, let fileURL else { return [] }
        guard fileManager.fileExists(atPath: fileURL.path) else { return [] }
        let entries = withFileLock(fileURL: fileURL, exclusive: false, createIfMissing: false) {
            self.readEntriesUnlocked(from: fileURL)
        } ?? []
        let effectiveDays = max(1, min(days ?? Self.retentionDays, Self.retentionDays))
        let cutoff = now().timeIntervalSince1970 - Double(effectiveDays) * 86_400.0
        return entries.filter { $0.timestamp >= cutoff }
    }

    func flushPendingWrites() {
        ioQueue.sync {}
    }

    private func readEntriesUnlocked(from fileURL: URL) -> [LinkHistoryEntry] {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.readToEnd(), !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        var entries: [LinkHistoryEntry] = []
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let entry = try? decoder.decode(LinkHistoryEntry.self, from: lineData) else {
                return
            }
            entries.append(entry)
        }
        return entries
    }

    private func writeEntriesAtomicallyUnlocked(_ entries: [LinkHistoryEntry], to fileURL: URL) {
        let dirURL = fileURL.deletingLastPathComponent()
        guard Self.ensurePrivateDirectory(dirURL, fileManager: fileManager) else { return }

        let encoder = JSONEncoder()
        var lines = [String]()
        lines.reserveCapacity(entries.count)
        for entry in entries {
            guard let data = try? encoder.encode(entry),
                  let line = String(data: data, encoding: .utf8) else {
                continue
            }
            lines.append(line)
        }
        let payloadText = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        let payloadData = Data(payloadText.utf8)

        let tmpPath = dirURL.appendingPathComponent(".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)").path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }

        var writeFailed = false
        payloadData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if n > 0 {
                    totalWritten += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeFailed = true
                    break
                }
            }
        }
        if Darwin.fchmod(fd, 0o600) != 0 {
            writeFailed = true
        }
        if Darwin.close(fd) != 0 {
            writeFailed = true
        }

        if writeFailed {
            _ = Darwin.unlink(tmpPath)
            return
        }

        var tmpURL = URL(fileURLWithPath: tmpPath)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        do {
            try tmpURL.setResourceValues(resourceValues)
        } catch {
            _ = Darwin.unlink(tmpPath)
            return
        }

        if Darwin.rename(tmpPath, fileURL.path) != 0 {
            _ = Darwin.unlink(tmpPath)
        }
    }

    private func withFileLock<T>(
        fileURL: URL,
        exclusive: Bool,
        createIfMissing: Bool,
        _ body: () -> T
    ) -> T? {
        Self.processFileLock.lock()
        defer { Self.processFileLock.unlock() }

        let dirURL = fileURL.deletingLastPathComponent()
        let lockPath = dirURL.appendingPathComponent(".\(fileURL.lastPathComponent).lock").path
        let fd: Int32
        if createIfMissing {
            guard Self.ensurePrivateDirectory(dirURL, fileManager: fileManager) else { return nil }
            fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        } else {
            guard Self.isSafeExistingDirectory(dirURL) else { return nil }
            fd = Darwin.open(lockPath, O_RDONLY | O_NOFOLLOW)
            if fd < 0 && errno == ENOENT {
                // Read-only call when no lock file exists yet (file was never written by locked writer or lock removed).
                return body()
            }
        }
        guard fd >= 0 else { return nil }
        defer {
            var unlock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_UNLCK), l_whence: Int16(SEEK_SET))
            _ = Darwin.fcntl(fd, F_SETLK, &unlock)
            _ = Darwin.close(fd)
        }
        var lock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(exclusive ? F_WRLCK : F_RDLCK), l_whence: Int16(SEEK_SET))
        var lockResult: Int32 = -1
        repeat {
            lockResult = Darwin.fcntl(fd, F_SETLKW, &lock)
        } while lockResult == -1 && errno == EINTR
        guard lockResult == 0 else { return nil }
        return body()
    }

    private func hasTempFiles(in dirURL: URL, baseName: String) -> Bool {
        let prefix = ".\(baseName).tmp."
        guard let names = try? fileManager.contentsOfDirectory(atPath: dirURL.path) else { return false }
        return names.contains { $0.hasPrefix(prefix) }
    }

    private func sweepTempFilesUnlocked(in dirURL: URL, baseName: String) {
        let prefix = ".\(baseName).tmp."
        guard let names = try? fileManager.contentsOfDirectory(atPath: dirURL.path) else { return }
        for name in names where name.hasPrefix(prefix) {
            _ = Darwin.unlink(dirURL.appendingPathComponent(name).path)
        }
    }

    private static func isSafeExistingDirectory(_ dirURL: URL) -> Bool {
        var st = stat()
        guard Darwin.lstat(dirURL.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func ensurePrivateDirectory(_ dirURL: URL, fileManager: FileManager) -> Bool {
        do {
            try fileManager.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            return false
        }
        guard isSafeExistingDirectory(dirURL) else { return false }
        return Darwin.chmod(dirURL.path, 0o700) == 0
    }

    private static func sanitizeSourceApp(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.map { scalar -> UnicodeScalar in
            if CharacterSet.controlCharacters.contains(scalar) {
                return UnicodeScalar(32)!
            }
            return scalar
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(80))
    }
}

struct LinkHistoryReport: Codable, Equatable, Sendable {
    struct Summary: Codable, Equatable, Sendable {
        let totalOpens: Int
        let autoOpens: Int
        let manualOpens: Int
        let smartEligibleManualOpens: Int
        let smartTop1Hits: Int
        let smartTop2Hits: Int
    }

    struct AutoRouteCandidate: Codable, Equatable, Sendable {
        let groupKey: String
        let matchKind: String
        let pattern: String
        let recommendedProfileID: String
        let recommendedProfileName: String
        let profileCount: Int
        let totalCount: Int
        let suggestedCommand: String
    }

    struct ProfileBreakdown: Codable, Equatable, Sendable {
        let profileID: String
        let profileName: String
        let count: Int
    }

    struct SplitSite: Codable, Equatable, Sendable {
        let groupKey: String
        let pattern: String
        let totalCount: Int
        let breakdown: [ProfileBreakdown]
    }

    struct AutoRoutedGroup: Codable, Equatable, Sendable {
        let groupKey: String
        let pattern: String
        let matchKind: String?
        let count: Int
        let profileID: String
        let profileName: String
    }

    let days: Int
    let summary: Summary
    let autoRouteCandidates: [AutoRouteCandidate]
    let splitSites: [SplitSite]
    let otherManual: [SplitSite]
    let topAutoRouted: [AutoRoutedGroup]

    static func generate(
        entries: [LinkHistoryEntry],
        rules: [RoutingRule],
        profiles: [BrowserProfile],
        days: Int = 7,
        now: Date = Date()
    ) -> LinkHistoryReport {
        let clampedDays = max(1, min(LinkHistoryStore.retentionDays, days))
        let cutoff = now.timeIntervalSince1970 - Double(clampedDays) * 86_400.0
        let windowed = entries.filter { $0.timestamp >= cutoff }
        let profileNames = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.displayName) })
        let displayName: (String) -> String = { id in
            if id == "notion" { return "Notion" }
            return profileNames[id] ?? id
        }

        let autoEntries = windowed.filter { $0.mode == "auto" }
        let manualEntries = windowed.filter { $0.mode != "auto" }
        let eligibleManual = manualEntries.filter { !$0.guardPaused && $0.chosenProfileID != "notion" }

        var smartEligible = 0
        var smartTop1 = 0
        var smartTop2 = 0
        for entry in eligibleManual where entry.promotionSource == PromotionSource.smart.rawValue && !entry.promotedProfileIDs.isEmpty {
            smartEligible += 1
            if entry.promotedProfileIDs.first == entry.chosenProfileID {
                smartTop1 += 1
            }
            if entry.promotedProfileIDs.contains(entry.chosenProfileID) {
                smartTop2 += 1
            }
        }

        struct GroupBucket {
            let key: String
            let matchKind: RoutingMatchKind
            let pattern: String
            var counts: [String: Int] = [:]
            var total: Int = 0
        }

        var manualBuckets: [String: GroupBucket] = [:]
        for entry in eligibleManual {
            let kind: RoutingMatchKind
            let pattern: String
            if let account = entry.accountHint, URLAccountExtractor.trustedAutoRouteHosts.contains(entry.host) {
                kind = .urlAccount
                pattern = account
            } else {
                kind = .host
                pattern = entry.host
            }
            let key = "\(kind.rawValue):\(pattern)"
            var bucket = manualBuckets[key] ?? GroupBucket(key: key, matchKind: kind, pattern: pattern)
            bucket.counts[entry.chosenProfileID, default: 0] += 1
            bucket.total += 1
            manualBuckets[key] = bucket
        }

        var candidates: [AutoRouteCandidate] = []
        var splits: [SplitSite] = []
        var others: [SplitSite] = []

        for bucket in manualBuckets.values {
            let breakdown = bucket.counts
                .map { ProfileBreakdown(profileID: $0.key, profileName: displayName($0.key), count: $0.value) }
                .sorted { lhs, rhs in
                    if lhs.count != rhs.count { return lhs.count > rhs.count }
                    return lhs.profileID < rhs.profileID
                }
            guard let top = breakdown.first else { continue }
            let share = Double(top.count) / Double(bucket.total)
            let covered = isCoveredByRule(kind: bucket.matchKind, pattern: bucket.pattern, rules: rules)

            if bucket.total >= 3 && share >= 0.90 && !covered {
                let cmdFlag = bucket.matchKind == .urlAccount ? " --url-account" : ""
                let command = "BrowserChooser --add-rule \(shellQuote(bucket.pattern))\(cmdFlag) --profile \(shellQuote(top.profileID))"
                candidates.append(AutoRouteCandidate(
                    groupKey: bucket.key,
                    matchKind: bucket.matchKind.rawValue,
                    pattern: bucket.pattern,
                    recommendedProfileID: top.profileID,
                    recommendedProfileName: top.profileName,
                    profileCount: top.count,
                    totalCount: bucket.total,
                    suggestedCommand: command
                ))
            } else if bucket.total >= 2 && breakdown.count >= 2 {
                splits.append(SplitSite(
                    groupKey: bucket.key,
                    pattern: bucket.pattern,
                    totalCount: bucket.total,
                    breakdown: breakdown
                ))
            } else if bucket.total >= 2 {
                others.append(SplitSite(
                    groupKey: bucket.key,
                    pattern: bucket.pattern,
                    totalCount: bucket.total,
                    breakdown: breakdown
                ))
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
            return lhs.groupKey < rhs.groupKey
        }
        splits.sort { lhs, rhs in
            if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
            return lhs.groupKey < rhs.groupKey
        }
        others.sort { lhs, rhs in
            if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
            return lhs.groupKey < rhs.groupKey
        }

        var autoGroups: [String: (pattern: String, matchKind: String?, profileID: String, count: Int)] = [:]
        for entry in autoEntries {
            let pattern = (entry.matchedRuleKind == RoutingMatchKind.urlAccount.rawValue)
                ? (entry.accountHint ?? entry.host)
                : entry.host
            let key = "\(entry.matchedRuleKind ?? "auto"):\(pattern):\(entry.chosenProfileID)"
            var current = autoGroups[key] ?? (pattern, entry.matchedRuleKind, entry.chosenProfileID, 0)
            current.count += 1
            autoGroups[key] = current
        }
        let topAuto = autoGroups.map { key, val in
            AutoRoutedGroup(
                groupKey: key,
                pattern: val.pattern,
                matchKind: val.matchKind,
                count: val.count,
                profileID: val.profileID,
                profileName: displayName(val.profileID)
            )
        }
        .sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.groupKey < rhs.groupKey
        }

        return LinkHistoryReport(
            days: clampedDays,
            summary: Summary(
                totalOpens: windowed.count,
                autoOpens: autoEntries.count,
                manualOpens: manualEntries.count,
                smartEligibleManualOpens: smartEligible,
                smartTop1Hits: smartTop1,
                smartTop2Hits: smartTop2
            ),
            autoRouteCandidates: candidates,
            splitSites: splits,
            otherManual: Array(others.prefix(10)),
            topAutoRouted: Array(topAuto.prefix(10))
        )
    }

    func formattedText() -> String {
        var lines: [String] = []
        lines.append("Browser Chooser - Last \(days) day\(days == 1 ? "" : "s")")
        lines.append("Total opens: \(summary.totalOpens) (\(summary.autoOpens) auto, \(summary.manualOpens) manual)")
        if summary.smartEligibleManualOpens > 0 {
            let top1Pct = Int((Double(summary.smartTop1Hits) * 100.0 / Double(summary.smartEligibleManualOpens)).rounded())
            let top2Pct = Int((Double(summary.smartTop2Hits) * 100.0 / Double(summary.smartEligibleManualOpens)).rounded())
            lines.append("Smart list accuracy: top-1 \(summary.smartTop1Hits)/\(summary.smartEligibleManualOpens) (\(top1Pct)%), top-2 \(summary.smartTop2Hits)/\(summary.smartEligibleManualOpens) (\(top2Pct)%)")
        }

        lines.append("")
        lines.append("Auto-route candidates (>=3 manual opens, >=90% same profile):")
        if autoRouteCandidates.isEmpty {
            lines.append("  (none)")
        } else {
            for item in autoRouteCandidates {
                lines.append("  - \(item.pattern) [\(item.matchKind)] -> \(item.recommendedProfileName) (\(item.profileCount)/\(item.totalCount))")
                lines.append("    \(item.suggestedCommand)")
            }
        }

        lines.append("")
        lines.append("Split / \"depends on\" sites (>=2 opens across >=2 profiles):")
        if splitSites.isEmpty {
            lines.append("  (none)")
        } else {
            for site in splitSites {
                let parts = site.breakdown.map { "\($0.profileName) (\($0.count))" }.joined(separator: ", ")
                lines.append("  - \(site.pattern) (\(site.totalCount)): \(parts)")
            }
        }

        if !topAutoRouted.isEmpty {
            lines.append("")
            lines.append("Top auto-routed:")
            for item in topAutoRouted {
                let kindLabel = item.matchKind.map { " [\($0)]" } ?? ""
                lines.append("  - \(item.pattern)\(kindLabel) -> \(item.profileName) (\(item.count))")
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func isCoveredByRule(kind: RoutingMatchKind, pattern: String, rules: [RoutingRule]) -> Bool {
        switch kind {
        case .urlAccount:
            return rules.contains { $0.enabled && $0.kind == .urlAccount && $0.host == pattern }
        case .host:
            return rules.contains { rule in
                guard rule.enabled else { return false }
                if rule.kind == .host && rule.pathPrefix == nil && rule.host == pattern {
                    return true
                }
                if rule.kind == .urlDomain && (pattern == rule.host || pattern.hasSuffix("." + rule.host)) {
                    return true
                }
                return false
            }
        case .urlDomain, .urlText:
            return false
        }
    }

    private static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}
