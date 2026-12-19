import Foundation
import Synchronization

struct OfflineCacheFileBudget {
    let root: URL
    let limit: Int
    let excludedName: String
    private let readMetadata: @Sendable (URL, Set<URLResourceKey>) throws -> URLResourceValues

    private struct Entry {
        let size: Int
        let modified: Date
    }

    private var used = 0
    private var entries: [URL: Entry]?

    init(
        root: URL, limit: Int, excludedName: String,
        readMetadata: @escaping @Sendable (URL, Set<URLResourceKey>) throws -> URLResourceValues = {
            try $0.resourceValues(forKeys: $1)
        }
    ) {
        self.root = root
        self.limit = limit
        self.excludedName = excludedName
        self.readMetadata = readMetadata
    }

    mutating func invalidate() {
        entries = nil
        used = 0
    }

    mutating func didWrite(_ url: URL, size: Int) {
        let complete = entries != nil || indexFiles()
        let key = url.standardizedFileURL
        used -= entries?[key]?.size ?? 0
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        entries?[key] = Entry(size: size, modified: modified ?? .now)
        used += size
        trim()
        // The known entries can still be trimmed, but the next write must rebuild an incomplete inventory.
        if !complete { invalidate() }
    }

    private mutating func indexFiles() -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let complete = Mutex(true)
        guard
            let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
                errorHandler: { _, _ in
                    complete.withLock { $0 = false }
                    return true
                }
            )
        else { return false }
        entries = [:]
        for case let url as URL in files where url.lastPathComponent != excludedName {
            guard let values = try? readMetadata(url, keys), let regular = values.isRegularFile else {
                complete.withLock { $0 = false }
                continue
            }
            guard regular else { continue }
            guard let size = values.fileSize, let modified = values.contentModificationDate else {
                complete.withLock { $0 = false }
                continue
            }
            entries?[url.standardizedFileURL] = Entry(size: size, modified: modified)
            used += size
        }
        return complete.withLock { $0 }
    }

    private mutating func reconcileMissingEntries() {
        guard let entries else { return }
        for (url, entry) in entries {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                self.entries?.removeValue(forKey: url)
                used -= entry.size
            } catch {}
        }
    }

    private mutating func trim() {
        guard used > limit else { return }
        reconcileMissingEntries()
        guard used > limit, let entries else { return }
        for (url, entry) in entries.sorted(by: { $0.value.modified < $1.value.modified }) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                // A previously indexed file was already removed by the system.
            } catch {
                continue
            }
            self.entries?.removeValue(forKey: url)
            used -= entry.size
            if used <= limit { return }
        }
    }
}
