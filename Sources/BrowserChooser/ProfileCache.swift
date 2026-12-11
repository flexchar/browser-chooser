import Darwin
import Foundation

final class ProfileCache: @unchecked Sendable {
    private struct FileStamp: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct Entry {
        let stamp: FileStamp
        let result: ProfileDiscovery.Result
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let discovery: ProfileDiscovery

    init(discovery: ProfileDiscovery = ProfileDiscovery()) {
        self.discovery = discovery
    }

    func inspect(_ browser: BrowserKind, localStateURL: URL? = nil) -> (result: ProfileDiscovery.Result, cacheHit: Bool) {
        guard browser != .safari, let stateURL = localStateURL ?? browser.localStateURL else {
            return (discovery.inspect(browser, localStateURL: localStateURL), false)
        }
        let key = "\(browser.rawValue)|\(stateURL.path)"
        if let stamp = Self.fileStamp(at: stateURL.path) {
            lock.lock()
            let cached = entries[key]
            lock.unlock()
            if let cached, cached.stamp == stamp, cached.result.issue == nil {
                return (cached.result, true)
            }
        }

        let result = discovery.inspect(browser, localStateURL: stateURL)
        if result.issue == nil, let freshStamp = Self.fileStamp(at: stateURL.path) {
            lock.lock()
            entries[key] = Entry(stamp: freshStamp, result: result)
            lock.unlock()
        } else {
            lock.lock()
            entries.removeValue(forKey: key)
            lock.unlock()
        }
        return (result, false)
    }

    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    private static func fileStamp(at path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }
}
