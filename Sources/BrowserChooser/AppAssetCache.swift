import AppKit
import Darwin
import Foundation

@MainActor
final class AppAssetCache {
    static let shared = AppAssetCache()

    private var appURLs: [String: URL] = [:]
    private var icons: [String: NSImage] = [:]
    private var cachedCopyAddressIcon: NSImage?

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

    func appURL(forBundleIdentifier bundleID: String) -> URL? {
        if let cached = appURLs[bundleID] {
            if access(cached.path, F_OK) == 0 {
                return cached
            }
            appURLs.removeValue(forKey: bundleID)
            icons.removeValue(forKey: cached.path)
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

    func icon(forBundleIdentifier bundleID: String) -> NSImage? {
        guard let url = appURL(forBundleIdentifier: bundleID) else { return nil }
        return icon(forAppPath: url.path)
    }

    func icon(forAppPath path: String) -> NSImage? {
        if let cached = icons[path] {
            if access(path, F_OK) == 0 {
                return cached
            }
            icons.removeValue(forKey: path)
            return nil
        }
        guard access(path, F_OK) == 0 else { return nil }
        let source = NSWorkspace.shared.icon(forFile: path)
        let rendered = Self.prerenderIcon(source, pointSize: 20)
        icons[path] = rendered
        return rendered
    }

    func warmUp(bundleIdentifiers: [String], appPaths: [String] = []) {
        for bundleID in bundleIdentifiers {
            _ = icon(forBundleIdentifier: bundleID)
        }
        for path in appPaths {
            _ = icon(forAppPath: path)
        }
        _ = copyAddressIcon
    }

    func reset() {
        appURLs.removeAll()
        icons.removeAll()
        cachedCopyAddressIcon = nil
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
