import Foundation

struct PerfTimer: Sendable {
    enum PathKind: String, Sendable {
        case open
        case launch
        case cli
        case warmup
    }

    enum OpenMode: String, Sendable {
        case chooser
        case auto
        case noBrowser = "no_browser"
        case fallback
    }

    enum LaunchTarget: String, Sendable {
        case chromiumRunning = "chromium_running"
        case chromiumCold = "chromium_cold"
        case safariWorkspace = "safari_workspace"
        case safariProcess = "safari_process"
        case notionWorkspace = "notion_workspace"
    }

    enum CacheState: String, Sendable {
        case hit
        case miss
    }

    enum CLICommand: String, Sendable {
        case explainRoute = "explain_route"
        case addRule = "add_rule"
    }

    static let shared = PerfTimer.fromProcessInfo()
    static let disabled = PerfTimer(enabled: false, sink: { _ in })

    let enabled: Bool
    private let sink: @Sendable (String) -> Void

    init(enabled: Bool, sink: @escaping @Sendable (String) -> Void = { line in
        if let data = (line + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }) {
        self.enabled = enabled
        self.sink = sink
    }

    static func fromProcessInfo(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PerfTimer {
        let isEnabled = arguments.contains("--timing") || environment["BROWSER_CHOOSER_TIMING"] == "1"
        return isEnabled ? PerfTimer(enabled: true) : .disabled
    }

    @inline(__always)
    func now() -> UInt64 {
        enabled ? DispatchTime.now().uptimeNanoseconds : 0
    }

    @inline(__always)
    static func ms(from start: UInt64, to end: UInt64) -> Double {
        end >= start ? Double(end - start) / 1_000_000.0 : 0
    }

    func recordOpen(
        mode: OpenMode,
        profilesMs: Double,
        rulesMs: Double,
        guardMs: Double = 0,
        guardSignals: Int = 0,
        destMs: Double,
        uiMs: Double,
        showMs: Double,
        totalMs: Double,
        rows: Int,
        profileCache: CacheState,
        panelReuse: CacheState,
        sourceApp: String? = nil
    ) {
        guard enabled else { return }
        var line = String(
            format: "[browser-chooser timing] path=%@ mode=%@ profiles_ms=%.3f rules_ms=%.3f guard_ms=%.3f guard_signals=%d dest_ms=%.3f ui_ms=%.3f show_ms=%.3f total_ms=%.3f rows=%d profile_cache=%@ panel_reuse=%@",
            PathKind.open.rawValue,
            mode.rawValue,
            profilesMs,
            rulesMs,
            guardMs,
            guardSignals,
            destMs,
            uiMs,
            showMs,
            totalMs,
            rows,
            profileCache.rawValue,
            panelReuse.rawValue
        )
        if let sourceApp, !sourceApp.isEmpty {
            let safeName = sourceApp
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\"", with: "'")
            line += " source_app=\"\(safeName)\""
        }
        sink(line)
    }

    func recordLaunch(
        target: LaunchTarget,
        orderOutMs: Double,
        dispatchMs: Double,
        activateMs: Double,
        completeMs: Double,
        totalMs: Double,
        status: Int32
    ) {
        guard enabled else { return }
        sink(String(
            format: "[browser-chooser timing] path=%@ target=%@ order_out_ms=%.3f dispatch_ms=%.3f activate_ms=%.3f complete_ms=%.3f total_ms=%.3f status=%d",
            PathKind.launch.rawValue,
            target.rawValue,
            orderOutMs,
            dispatchMs,
            activateMs,
            completeMs,
            totalMs,
            status
        ))
    }

    func recordCLI(
        command: CLICommand,
        profilesMs: Double,
        rulesMs: Double,
        totalMs: Double
    ) {
        guard enabled else { return }
        sink(String(
            format: "[browser-chooser timing] path=%@ command=%@ profiles_ms=%.3f rules_ms=%.3f total_ms=%.3f",
            PathKind.cli.rawValue,
            command.rawValue,
            profilesMs,
            rulesMs,
            totalMs
        ))
    }

    func recordWarmup(
        profilesMs: Double,
        rulesMs: Double,
        uiMs: Double,
        totalMs: Double,
        rows: Int
    ) {
        guard enabled else { return }
        sink(String(
            format: "[browser-chooser timing] path=%@ profiles_ms=%.3f rules_ms=%.3f ui_ms=%.3f total_ms=%.3f rows=%d",
            PathKind.warmup.rawValue,
            profilesMs,
            rulesMs,
            uiMs,
            totalMs,
            rows
        ))
    }
}
