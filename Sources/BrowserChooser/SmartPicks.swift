import Foundation

final class HistorySettings: @unchecked Sendable {
    static let smartListEnabledKey = "smartList.enabled"
    static let historyLogEnabledKey = "historyLog.enabled"
    static let disabled = HistorySettings(isLive: false)

    private let defaults: UserDefaults?
    private let isLive: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isLive = true
    }

    private init(isLive: Bool) {
        self.defaults = nil
        self.isLive = isLive
    }

    var smartListEnabled: Bool {
        get {
            guard isLive, let defaults else { return false }
            guard defaults.object(forKey: Self.smartListEnabledKey) != nil else { return true }
            return defaults.bool(forKey: Self.smartListEnabledKey)
        }
        set {
            guard isLive, let defaults else { return }
            defaults.set(newValue, forKey: Self.smartListEnabledKey)
        }
    }

    var historyLogEnabled: Bool {
        get {
            guard isLive, let defaults else { return false }
            return defaults.bool(forKey: Self.historyLogEnabledKey)
        }
        set {
            guard isLive, let defaults else { return }
            defaults.set(newValue, forKey: Self.historyLogEnabledKey)
        }
    }
}

struct LinkKey: Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case account = "account.v2"
        case hostApp = "host+app"
        case host
    }

    let kind: Kind
    let rawValue: String

    var canonical: String { "\(kind.rawValue):\(rawValue)" }
}

enum LinkKeyExtractor {
    static func hostKey(for url: URL) -> LinkKey? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = url.host, let normalized = RuleRouting.normalizedHost(rawHost) else {
            return nil
        }
        return LinkKey(kind: .host, rawValue: normalized)
    }

    static func hostAppKey(for url: URL, sourceApp: SourceApp?) -> LinkKey? {
        guard let host = hostKey(for: url),
              let appKey = SourceAppKey.canonical(for: sourceApp) else {
            return nil
        }
        return LinkKey(kind: .hostApp, rawValue: "\(host.rawValue)|\(appKey)")
    }

    static func accountKey(for url: URL, allowAccountKey: Bool) -> LinkKey? {
        guard allowAccountKey,
              url.scheme?.lowercased() == "https",
              let account = URLAccountExtractor.extractTrustedAccount(from: url) else {
            return nil
        }
        return LinkKey(kind: .account, rawValue: account)
    }

    static func primaryKey(for url: URL) -> LinkKey? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        if scheme == "https", let account = URLAccountExtractor.extractTrustedAccount(from: url) {
            return LinkKey(kind: .account, rawValue: account)
        }
        return hostKey(for: url)
    }

    static func lookupKeys(for url: URL) -> [LinkKey] {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return []
        }
        var keys: [LinkKey] = []
        if scheme == "https", let account = URLAccountExtractor.extractTrustedAccount(from: url) {
            keys.append(LinkKey(kind: .account, rawValue: account))
        }
        if let host = hostKey(for: url) {
            keys.append(host)
        }
        return keys
    }
}

final class SmartPicksStore: @unchecked Sendable {
    enum SmartMatchKind: String, Codable, Equatable, Sendable {
        case account
        case hostApp
        case host
    }

    struct SmartPromotionResult: Equatable, Sendable {
        let profiles: [PromotedProfile]
        let matchKind: SmartMatchKind?

        static let empty = SmartPromotionResult(profiles: [], matchKind: nil)
    }

    struct ProfileScore: Codable, Equatable, Sendable {
        var score: Double
        var lastUsedAt: TimeInterval
    }

    private struct DiskPayload: Codable, Equatable {
        let version: Int
        var entries: [String: [String: ProfileScore]]

        static let empty = DiskPayload(version: 1, entries: [:])
    }

    static let storageKey = "smartPicks.v1"
    static let halfLifeSeconds: TimeInterval = 30.0 * 86_400.0
    static let minActiveScore: Double = 0.15
    static let hostAppOverrideThreshold: Double = 1.5
    static let defaultMaxKeys: Int = 600
    static let disabled = SmartPicksStore()

    private static let decayLambda: Double = log(2.0) / halfLifeSeconds
    private static let storeLock = NSLock()

    private let defaults: UserDefaults?
    private let guardSettings: PhishingGuardSettings?
    private let historySettings: HistorySettings
    private let maxKeys: Int
    private let now: @Sendable () -> Date
    private let isLive: Bool
    private var hasCache = false
    private var cachedData: Data?
    private var cachedPayload: DiskPayload = .empty

    init(
        defaults: UserDefaults,
        guardSettings: PhishingGuardSettings,
        historySettings: HistorySettings,
        maxKeys: Int = SmartPicksStore.defaultMaxKeys,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.guardSettings = guardSettings
        self.historySettings = historySettings
        self.maxKeys = max(1, maxKeys)
        self.now = now
        self.isLive = true
    }

    private init() {
        self.defaults = nil
        self.guardSettings = nil
        self.historySettings = .disabled
        self.maxKeys = SmartPicksStore.defaultMaxKeys
        self.now = Date.init
        self.isLive = false
    }

    func warmUp() {
        guard isLive, let guardSettings else { return }
        _ = guardSettings.domainHashSalt()
        Self.storeLock.lock()
        _ = loadPayloadLocked()
        Self.storeLock.unlock()
    }

    func recordPick(
        for url: URL,
        profileID: String,
        sourceApp: SourceApp? = nil,
        allowAccountKey: Bool = true
    ) {
        guard isLive,
              historySettings.smartListEnabled,
              BrowserProfile.validID(profileID),
              let defaults,
              let guardSettings else {
            return
        }

        // Priority order determines which keys survive when maxKeys is smaller than the write set (host > host+app).
        let writeKeys: [LinkKey]
        if let accountKey = LinkKeyExtractor.accountKey(for: url, allowAccountKey: allowAccountKey) {
            writeKeys = [accountKey]
        } else if let hostKey = LinkKeyExtractor.hostKey(for: url) {
            var keys = [hostKey]
            if let hostAppKey = LinkKeyExtractor.hostAppKey(for: url, sourceApp: sourceApp) {
                keys.append(hostAppKey)
            }
            writeKeys = keys
        } else {
            return
        }

        // Hash before acquiring storeLock so guardSettings' lock never nests inside storeLock.
        let keyHashes = writeKeys.map { guardSettings.saltedHash(forRegistrableDomain: $0.canonical) }
        let nowTs = now().timeIntervalSince1970

        Self.storeLock.lock()
        var payload = loadPayloadLocked()
        for keyHash in keyHashes {
            var profileMap = payload.entries[keyHash] ?? [:]
            if let existing = profileMap[profileID] {
                let current = Self.decayedScore(existing, at: nowTs)
                profileMap[profileID] = ProfileScore(score: current + 1.0, lastUsedAt: nowTs)
            } else {
                profileMap[profileID] = ProfileScore(score: 1.0, lastUsedAt: nowTs)
            }
            payload.entries[keyHash] = profileMap
        }
        payload.entries = Self.prunedEntries(payload.entries, at: nowTs, maxKeys: maxKeys, protectingKeys: keyHashes)

        if let encoded = try? JSONEncoder().encode(payload) {
            defaults.set(encoded, forKey: Self.storageKey)
            cachedData = encoded
            cachedPayload = payload
            hasCache = true
        }
        Self.storeLock.unlock()
    }

    func promotedProfiles(
        for url: URL,
        profiles: [BrowserProfile],
        sourceApp: SourceApp? = nil,
        allowAccountKey: Bool = true
    ) -> [PromotedProfile] {
        promotedResult(for: url, profiles: profiles, sourceApp: sourceApp, allowAccountKey: allowAccountKey).profiles
    }

    func promotedResult(
        for url: URL,
        profiles: [BrowserProfile],
        sourceApp: SourceApp? = nil,
        allowAccountKey: Bool = true
    ) -> SmartPromotionResult {
        guard isLive,
              historySettings.smartListEnabled,
              let guardSettings else {
            return .empty
        }

        let accountKey = LinkKeyExtractor.accountKey(for: url, allowAccountKey: allowAccountKey)
        let hostKey = LinkKeyExtractor.hostKey(for: url)
        let hostAppKey = LinkKeyExtractor.hostAppKey(for: url, sourceApp: sourceApp)
        guard accountKey != nil || hostKey != nil || hostAppKey != nil else { return .empty }

        let installedOrder = Dictionary(uniqueKeysWithValues: profiles.enumerated().map { ($0.element.id, $0.offset) })
        guard !installedOrder.isEmpty else { return .empty }

        Self.storeLock.lock()
        let payload = loadPayloadLocked()
        Self.storeLock.unlock()
        guard !payload.entries.isEmpty else { return .empty }

        let nowTs = now().timeIntervalSince1970

        func rankedProfiles(for key: LinkKey) -> [(profileID: String, score: Double, lastUsedAt: TimeInterval, order: Int)] {
            let keyHash = guardSettings.saltedHash(forRegistrableDomain: key.canonical)
            guard let profileMap = payload.entries[keyHash] else { return [] }
            return profileMap.compactMap { profileID, stat in
                guard let order = installedOrder[profileID] else { return nil }
                let decayed = Self.decayedScore(stat, at: nowTs)
                guard decayed >= Self.minActiveScore else { return nil }
                return (profileID, decayed, stat.lastUsedAt, order)
            }
            .sorted { lhs, rhs in
                if abs(lhs.score - rhs.score) > 1e-9 { return lhs.score > rhs.score }
                if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
                return lhs.order < rhs.order
            }
        }

        if let accountKey {
            let accountRanked = rankedProfiles(for: accountKey)
            if !accountRanked.isEmpty {
                var result = [PromotedProfile(profileID: accountRanked[0].profileID, badge: .usual)]
                if accountRanked.count >= 2 {
                    result.append(PromotedProfile(profileID: accountRanked[1].profileID, badge: .used))
                }
                return SmartPromotionResult(profiles: result, matchKind: .account)
            }
        }

        let appRanked = hostAppKey.map(rankedProfiles(for:)) ?? []
        let hostRanked = hostKey.map(rankedProfiles(for:)) ?? []

        if appRanked.isEmpty {
            guard !hostRanked.isEmpty else { return .empty }
            var result = [PromotedProfile(profileID: hostRanked[0].profileID, badge: .usual)]
            if hostRanked.count >= 2 {
                result.append(PromotedProfile(profileID: hostRanked[1].profileID, badge: .used))
            }
            return SmartPromotionResult(profiles: result, matchKind: .host)
        }

        if hostRanked.isEmpty {
            var result = [PromotedProfile(profileID: appRanked[0].profileID, badge: .usual)]
            if appRanked.count >= 2 {
                result.append(PromotedProfile(profileID: appRanked[1].profileID, badge: .used))
            }
            return SmartPromotionResult(profiles: result, matchKind: .hostApp)
        }

        let appTop = appRanked[0]
        let hostTop = hostRanked[0]
        if appTop.profileID == hostTop.profileID
            || appTop.score >= Self.hostAppOverrideThreshold
            || hostTop.score < Self.hostAppOverrideThreshold {
            var result = [PromotedProfile(profileID: appTop.profileID, badge: .usual)]
            if let secondApp = appRanked.dropFirst().first(where: { $0.profileID != appTop.profileID }) {
                result.append(PromotedProfile(profileID: secondApp.profileID, badge: .used))
            } else if let secondHost = hostRanked.first(where: { $0.profileID != appTop.profileID }) {
                result.append(PromotedProfile(profileID: secondHost.profileID, badge: .used))
            }
            return SmartPromotionResult(profiles: result, matchKind: .hostApp)
        }

        // Single stray host+app pick (< 1.5) must not dethrone an established host winner (>= 1.5).
        return SmartPromotionResult(
            profiles: [
                PromotedProfile(profileID: hostTop.profileID, badge: .usual),
                PromotedProfile(profileID: appTop.profileID, badge: .used)
            ],
            matchKind: .host
        )
    }

    func clear() {
        guard isLive, let defaults else { return }
        Self.storeLock.lock()
        defaults.removeObject(forKey: Self.storageKey)
        cachedData = nil
        cachedPayload = .empty
        hasCache = false
        Self.storeLock.unlock()
    }

    static func decayedScore(_ entry: ProfileScore, at now: TimeInterval) -> Double {
        let elapsed = max(0, now - entry.lastUsedAt)
        return entry.score * exp(-decayLambda * elapsed)
    }

    private func loadPayloadLocked() -> DiskPayload {
        guard let defaults else { return .empty }
        let data = defaults.data(forKey: Self.storageKey)
        if hasCache && data == cachedData {
            return cachedPayload
        }

        let loaded: DiskPayload
        if let data, let decoded = try? JSONDecoder().decode(DiskPayload.self, from: data), decoded.version == 1 {
            loaded = decoded
        } else {
            loaded = .empty
        }

        cachedData = data
        cachedPayload = loaded
        hasCache = true
        return loaded
    }

    private static func prunedEntries(
        _ entries: [String: [String: ProfileScore]],
        at now: TimeInterval,
        maxKeys: Int,
        protectingKeys: [String] = []
    ) -> [String: [String: ProfileScore]] {
        var active: [(key: String, map: [String: ProfileScore], maxScore: Double, maxLastUsedAt: TimeInterval)] = []
        active.reserveCapacity(entries.count)

        for (key, profileMap) in entries {
            var kept: [String: ProfileScore] = [:]
            var keyMaxScore = 0.0
            var keyMaxLastUsedAt = 0.0

            for (profileID, stat) in profileMap where BrowserProfile.validID(profileID) {
                let decayed = decayedScore(stat, at: now)
                guard decayed >= minActiveScore else { continue }
                kept[profileID] = stat
                if decayed > keyMaxScore { keyMaxScore = decayed }
                if stat.lastUsedAt > keyMaxLastUsedAt { keyMaxLastUsedAt = stat.lastUsedAt }
            }

            if !kept.isEmpty {
                active.append((key, kept, keyMaxScore, keyMaxLastUsedAt))
            }
        }

        if active.count > maxKeys {
            var seenProtected = Set<String>()
            let priorityKeys = protectingKeys.filter { seenProtected.insert($0).inserted }.prefix(maxKeys)
            var protectedItems: [(key: String, map: [String: ProfileScore], maxScore: Double, maxLastUsedAt: TimeInterval)] = []
            for protectedKey in priorityKeys {
                if let idx = active.firstIndex(where: { $0.key == protectedKey }) {
                    protectedItems.append(active.remove(at: idx))
                }
            }
            active.sort { lhs, rhs in
                if abs(lhs.maxScore - rhs.maxScore) > 1e-9 { return lhs.maxScore > rhs.maxScore }
                if lhs.maxLastUsedAt != rhs.maxLastUsedAt { return lhs.maxLastUsedAt > rhs.maxLastUsedAt }
                return lhs.key < rhs.key
            }
            let remainingSlots = max(0, maxKeys - protectedItems.count)
            active = Array(active.prefix(remainingSlots)) + protectedItems
        }

        return Dictionary(uniqueKeysWithValues: active.map { ($0.key, $0.map) })
    }
}
