import AppKit
import Darwin
import Foundation

@MainActor
final class AppAssetCache {
    static let shared = AppAssetCache()

    private struct IconCacheKey: Hashable {
        let path: String
        let pointSize: Int
    }

    private var appURLs: [String: URL] = [:]
    private var icons: [IconCacheKey: NSImage] = [:]
    private var cachedCopyAddressIcon: NSImage?
    private var cachedSettingsIcon: NSImage?

    var copyAddressIcon: NSImage? {
        if let cachedCopyAddressIcon {
            return cachedCopyAddressIcon
        }
        guard let symbol = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy address") else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let configured = symbol.withSymbolConfiguration(config) ?? symbol
        cachedCopyAddressIcon = configured
        return configured
    }

    var settingsIcon: NSImage? {
        if let cachedSettingsIcon {
            return cachedSettingsIcon
        }
        guard let symbol = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Routing settings") else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let configured = symbol.withSymbolConfiguration(config) ?? symbol
        cachedSettingsIcon = configured
        return configured
    }

    func appURL(forBundleIdentifier bundleID: String) -> URL? {
        if let cached = appURLs[bundleID] {
            if access(cached.path, F_OK) == 0 {
                return cached
            }
            appURLs.removeValue(forKey: bundleID)
            icons = icons.filter { $0.key.path != cached.path }
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        appURLs[bundleID] = url
        return url
    }

    func isAvailable(bundleIdentifier: String) -> Bool {
        appURL(forBundleIdentifier: bundleIdentifier) != nil
    }

    func icon(forBundleIdentifier bundleID: String, pointSize: CGFloat = 20) -> NSImage? {
        guard let url = appURL(forBundleIdentifier: bundleID) else { return nil }
        return icon(forAppPath: url.path, pointSize: pointSize)
    }

    func icon(forAppPath path: String, pointSize: CGFloat = 20) -> NSImage? {
        let key = IconCacheKey(path: path, pointSize: Int(pointSize.rounded()))
        if let cached = icons[key] {
            if access(path, F_OK) == 0 {
                return cached
            }
            icons.removeValue(forKey: key)
            return nil
        }
        guard access(path, F_OK) == 0 else { return nil }
        let source = NSWorkspace.shared.icon(forFile: path)
        let rendered = Self.prerenderIcon(source, pointSize: pointSize)
        icons[key] = rendered
        return rendered
    }

    func icon(for sourceApp: SourceApp, pointSize: CGFloat = 14) -> NSImage? {
        if let path = sourceApp.bundleURL?.path, let image = icon(forAppPath: path, pointSize: pointSize) {
            return image
        }
        if let bundleID = sourceApp.bundleIdentifier {
            return icon(forBundleIdentifier: bundleID, pointSize: pointSize)
        }
        return nil
    }

    func warmUp(bundleIdentifiers: [String], appPaths: [String] = []) {
        for bundleID in bundleIdentifiers {
            _ = icon(forBundleIdentifier: bundleID)
        }
        for path in appPaths {
            _ = icon(forAppPath: path)
        }
        _ = copyAddressIcon
        _ = settingsIcon
    }

    func reset() {
        appURLs.removeAll()
        icons.removeAll()
        cachedCopyAddressIcon = nil
        cachedSettingsIcon = nil
    }

    private static func prerenderIcon(_ source: NSImage, pointSize: CGFloat) -> NSImage {
        let result = NSImage(size: NSSize(width: pointSize, height: pointSize))
        var addedRep = false
        for scale in [1, 2] {
            let pixels = Int(pointSize) * scale
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixels,
                pixelsHigh: pixels,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { continue }
            rep.size = NSSize(width: pointSize, height: pointSize)
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            source.draw(
                in: NSRect(x: 0, y: 0, width: pointSize, height: pointSize),
                from: .zero,
                operation: .copy,
                fraction: 1.0
            )
            NSGraphicsContext.restoreGraphicsState()
            result.addRepresentation(rep)
            addedRep = true
        }
        return addedRep ? result : source
    }
}
