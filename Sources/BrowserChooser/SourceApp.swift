import AppKit
import CoreServices
import Darwin
import Foundation

struct SourceApp: Equatable, Sendable {
    enum Resolution: String, Equatable, Sendable {
        case eventSender
        case frontmostFallback
    }

    let name: String
    let bundleIdentifier: String?
    let bundleURL: URL?
    let resolution: Resolution

    init(
        name: String,
        bundleIdentifier: String?,
        bundleURL: URL?,
        resolution: Resolution = .eventSender
    ) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.resolution = resolution
    }

    var isSenderResolved: Bool { resolution == .eventSender }
    var displayLabel: String { "from \(name)" }
}

enum SourceAppKey {
    static func canonical(for sourceApp: SourceApp?) -> String? {
        guard let sourceApp, sourceApp.isSenderResolved else { return nil }
        return canonicalBundleID(sourceApp.bundleIdentifier)
    }

    static func rawBundleID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 160,
              !trimmed.hasPrefix("-"),
              trimmed.contains("."),
              trimmed.utf8.allSatisfy({ byte in
                  (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) ||
                  byte == 46 || byte == 95 || byte == 45
              }) else {
            return nil
        }
        return trimmed
    }

    static func canonicalBundleID(_ raw: String?) -> String? {
        guard let normalized = rawBundleID(raw) else { return nil }
        return "bundle:\(normalized)"
    }
}

struct RunningAppInfo: Equatable, Sendable {
    let pid: pid_t
    let name: String?
    let bundleIdentifier: String?
    let bundleURL: URL?
    let isProhibited: Bool

    init(
        pid: pid_t,
        name: String?,
        bundleIdentifier: String? = nil,
        bundleURL: URL? = nil,
        isProhibited: Bool = false
    ) {
        self.pid = pid
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.isProhibited = isProhibited
    }
}

struct SourceAppResolver {
    typealias AppLookup = @MainActor (pid_t) -> RunningAppInfo?
    typealias FrontmostLookup = @MainActor () -> RunningAppInfo?

    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.coreservices.uiagent",
        "com.apple.loginwindow",
        "com.apple.UserNotificationCenter"
    ]

    let currentPID: pid_t
    let currentBundleIdentifier: String?
    let appForPID: AppLookup
    let frontmostApp: FrontmostLookup

    @MainActor
    static let live = SourceAppResolver(
        currentPID: ProcessInfo.processInfo.processIdentifier,
        currentBundleIdentifier: Bundle.main.bundleIdentifier,
        appForPID: { pid in
            guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
            return RunningAppInfo(
                pid: app.processIdentifier,
                name: app.localizedName,
                bundleIdentifier: app.bundleIdentifier,
                bundleURL: app.bundleURL,
                isProhibited: app.activationPolicy == .prohibited
            )
        },
        frontmostApp: {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return RunningAppInfo(
                pid: app.processIdentifier,
                name: app.localizedName,
                bundleIdentifier: app.bundleIdentifier,
                bundleURL: app.bundleURL,
                isProhibited: app.activationPolicy == .prohibited
            )
        }
    )

    @MainActor
    func resolve(from event: NSAppleEventDescriptor) -> SourceApp? {
        resolve { event.attributeDescriptor(forKeyword: $0) }
    }

    @MainActor
    func resolve(attributeProvider: (AEKeyword) -> NSAppleEventDescriptor?) -> SourceApp? {
        for pid in Self.candidatePIDs(attributeProvider: attributeProvider) {
            if let source = resolvedApp(for: pid) {
                return source
            }
        }
        if let frontmost = frontmostApp() {
            return validSourceApp(from: frontmost, resolution: .frontmostFallback)
        }
        return nil
    }

    @MainActor
    private func resolvedApp(for pid: pid_t) -> SourceApp? {
        guard pid > 0, pid != currentPID, let info = appForPID(pid) else { return nil }
        return validSourceApp(from: info, resolution: .eventSender)
    }

    private func validSourceApp(from info: RunningAppInfo, resolution: SourceApp.Resolution) -> SourceApp? {
        guard !info.isProhibited, info.pid != currentPID else { return nil }
        if let bundleID = info.bundleIdentifier {
            if let currentBundleIdentifier, bundleID == currentBundleIdentifier { return nil }
            if Self.ignoredBundleIDs.contains(bundleID) { return nil }
        }
        guard let trimmed = info.name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return SourceApp(name: trimmed, bundleIdentifier: info.bundleIdentifier, bundleURL: info.bundleURL, resolution: resolution)
    }

    static func candidatePIDs(from event: NSAppleEventDescriptor) -> [pid_t] {
        candidatePIDs { event.attributeDescriptor(forKeyword: $0) }
    }

    static func candidatePIDs(attributeProvider: (AEKeyword) -> NSAppleEventDescriptor?) -> [pid_t] {
        let keywords: [AEKeyword] = [
            AEKeyword(keySenderPIDAttr),
            AEKeyword(keySenderAuditTokenAttr),
            AEKeyword(keyActualSenderAuditToken),
            AEKeyword(keyOriginalAddressAttr),
            AEKeyword(keyAddressAttr)
        ]
        var seen: Set<pid_t> = []
        var result: [pid_t] = []
        for keyword in keywords {
            guard let descriptor = attributeProvider(keyword),
                  let pid = extractPID(from: descriptor),
                  pid > 0,
                  seen.insert(pid).inserted else {
                continue
            }
            result.append(pid)
        }
        return result
    }

    static func extractPID(from descriptor: NSAppleEventDescriptor) -> pid_t? {
        let type = descriptor.descriptorType
        if type == DescType(typeAuditToken) {
            let data = descriptor.data
            guard data.count == MemoryLayout<audit_token_t>.size else { return nil }
            var token = audit_token_t()
            _ = withUnsafeMutableBytes(of: &token) { data.copyBytes(to: $0) }
            // In mach/message.h (audit_token_t), val.5 holds the sender PID (same value returned by audit_token_to_pid).
            let pid = pid_t(bitPattern: token.val.5)
            return pid > 0 ? pid : nil
        }
        if type == DescType(typeKernelProcessID) {
            let data = descriptor.data
            guard data.count == MemoryLayout<pid_t>.size else { return nil }
            var pid: pid_t = 0
            _ = withUnsafeMutableBytes(of: &pid) { data.copyBytes(to: $0) }
            return pid > 0 ? pid : nil
        }
        if type == DescType(typeSInt32) || type == DescType(typeSInt16) {
            let pid = pid_t(descriptor.int32Value)
            return pid > 0 ? pid : nil
        }
        return nil
    }
}
