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
        case account
        case host
    }

    let kind: Kind
    let rawValue: String

    var canonical: String { "\(kind.rawValue):\(rawValue)" }
}

enum LinkKeyExtractor {
    static func primaryKey(for url: URL) -> LinkKey? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        if scheme == "https", let account = URLAccountExtractor.extractAccount(from: url) {
            return LinkKey(kind: .account, rawValue: account)
        }
        guard let rawHost = url.host, let normalized = RuleRouting.normalizedHost(rawHost) else {
            return nil
        }
        return LinkKey(kind: .host, rawValue: normalized)
    }

    static func lookupKeys(for url: URL) -> [LinkKey] {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return []
        }
        var keys: [LinkKey] = []
        if scheme == "https", let account = URLAccountExtractor.extractAccount(from: url) {
            keys.append(LinkKey(kind: .account, rawValue: account))
        }
        if let rawHost = url.host, let normalized = RuleRouting.normalizedHost(rawHost) {
            keys.append(LinkKey(kind: .host, rawValue: normalized))
        }
        return keys
    }
}

final class SmartPicksStore: @unchecked Sendable {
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
    static let defaultMaxKeys: Int = 300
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

    func recordPick(for url: URL, profileID: String) {
        guard isLive,
              historySettings.smartListEnabled,
              BrowserProfile.validID(profileID),
              let defaults,
              let guardSettings,
              let key = LinkKeyExtractor.primaryKey(for: url) else {
            return
        }

        let keyHash = guardSettings.saltedHash(forRegistrableDomain: key.canonical)
        let nowTs = now().timeIntervalSince1970

        Self.storeLock.lock()
        var payload = loadPayloadLocked()
        var profileMap = payload.entries[keyHash] ?? [:]
        if let existing = profileMap[profileID] {
            let current = Self.decayedScore(existing, at: nowTs)
            profileMap[profileID] = ProfileScore(score: current + 1.0, lastUsedAt: nowTs)
        } else {
            profileMap[profileID] = ProfileScore(score: 1.0, lastUsedAt: nowTs)
        }
        payload.entries[keyHash] = profileMap
        payload.entries = Self.prunedEntries(payload.entries, at: nowTs, maxKeys: maxKeys, protectingKey: keyHash)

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
        allowAccountKey: Bool = true
    ) -> [PromotedProfile] {
        guard isLive,
              historySettings.smartListEnabled,
              let guardSettings else {
            return []
        }

        let allKeys = LinkKeyExtractor.lookupKeys(for: url)
        let lookupKeys = allowAccountKey ? allKeys : allKeys.filter { $0.kind != .account }
        guard !lookupKeys.isEmpty else { return [] }

        let installedOrder = Dictionary(uniqueKeysWithValues: profiles.enumerated().map { ($0.element.id, $0.offset) })
        guard !installedOrder.isEmpty else { return [] }

        Self.storeLock.lock()
        let payload = loadPayloadLocked()
        Self.storeLock.unlock()
        guard !payload.entries.isEmpty else { return [] }

        let nowTs = now().timeIntervalSince1970
        for key in lookupKeys {
            let keyHash = guardSettings.saltedHash(forRegistrableDomain: key.canonical)
            guard let profileMap = payload.entries[keyHash] else { continue }

            let ranked: [(profileID: String, score: Double, lastUsedAt: TimeInterval, order: Int)] = profileMap.compactMap { profileID, stat in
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

            guard !ranked.isEmpty else { continue }
            var result: [PromotedProfile] = [PromotedProfile(profileID: ranked[0].profileID, badge: .usual)]
            if ranked.count >= 2 {
                result.append(PromotedProfile(profileID: ranked[1].profileID, badge: .used))
            }
            return result
        }

        return []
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
        protectingKey: String? = nil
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
            var protectedItem: (key: String, map: [String: ProfileScore], maxScore: Double, maxLastUsedAt: TimeInterval)?
            if let protectingKey, let idx = active.firstIndex(where: { $0.key == protectingKey }) {
                protectedItem = active.remove(at: idx)
            }
            active.sort { lhs, rhs in
                if abs(lhs.maxScore - rhs.maxScore) > 1e-9 { return lhs.maxScore > rhs.maxScore }
                if lhs.maxLastUsedAt != rhs.maxLastUsedAt { return lhs.maxLastUsedAt > rhs.maxLastUsedAt }
                return lhs.key < rhs.key
            }
            let remainingSlots = protectedItem == nil ? maxKeys : max(0, maxKeys - 1)
            active = Array(active.prefix(remainingSlots))
            if let protectedItem {
                active.append(protectedItem)
            }
        }

        return Dictionary(uniqueKeysWithValues: active.map { ($0.key, $0.map) })
    }
}
