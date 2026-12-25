import CryptoKit
import Foundation

struct CachedTranscript: Codable, Sendable {
    static let currentSchemaVersion = 3

    let messages: [ChatMessage]
    let deltaCursor: String?
    let olderPage: HistoryPage?
    let schemaVersion: Int?
    let forceReplaceWindow: Bool?

    init(
        messages: [ChatMessage],
        deltaCursor: String?,
        olderPage: HistoryPage?,
        schemaVersion: Int? = Self.currentSchemaVersion,
        forceReplaceWindow: Bool? = nil
    ) {
        self.messages = messages
        self.deltaCursor = deltaCursor
        self.olderPage = olderPage
        self.schemaVersion = schemaVersion
        self.forceReplaceWindow = forceReplaceWindow
    }
}

actor OfflineChatCache {
    struct Context: Equatable, Sendable {
        fileprivate let folder: URL
        fileprivate let generation = UUID()
    }

    private struct ExclusionStamp: Equatable {
        let inode: UInt64
        let modified: Date
        let size: UInt64
        let permissions: UInt16

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                let modified = attributes[.modificationDate] as? Date,
                let size = (attributes[.size] as? NSNumber)?.uint64Value,
                let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
            else { return nil }
            (self.inode, self.modified, self.size, self.permissions) = (inode, modified, size, permissions)
        }
    }

    private let root: URL
    private var active: Context?
    private var excludedKeys: Set<String> = []
    private var pendingExcludedByFolder: [URL: Set<String>] = [:]
    private var excludedStamp: ExclusionStamp?
    private var excludedLoadFailed = false
    private var needsExcludedSweep = false
    private let documentLimit: Int
    private let thumbnailLimit: Int
    private var budget: OfflineCacheFileBudget
    private static let excludedFileName = "excluded-sessions.json"

    init(
        root: URL = URL.cachesDirectory.appending(path: "OfflineChats-v1", directoryHint: .isDirectory),
        documentLimit: Int = 2 * 1_024 * 1_024,
        thumbnailLimit: Int = 1_024 * 1_024,
        totalLimit: Int = 32 * 1_024 * 1_024
    ) {
        self.root = root
        self.documentLimit = documentLimit
        self.thumbnailLimit = thumbnailLimit
        self.budget = OfflineCacheFileBudget(root: root, limit: totalLimit, excludedName: Self.excludedFileName)
    }

    func activate(_ endpoint: GatewayEndpoint, replacingCredentials: Bool) throws -> Context {
        if replacingCredentials { try forget(endpoint) }
        let folder = originFolder(endpoint).appending(path: Self.digest(endpoint.url.absoluteString))
        if active?.folder != folder {
            excludedKeys = pendingExcludedByFolder[folder] ?? []
            excludedLoadFailed = false
        }
        let context = Context(folder: folder)
        active = context
        excludedStamp = nil
        needsExcludedSweep = true
        reloadExcludedKeys(in: context)
        return context
    }

    func forget(_ endpoint: GatewayEndpoint) throws {
        let origin = originFolder(endpoint)
        do {
            try FileManager.default.removeItem(at: origin)
        } catch CocoaError.fileNoSuchFile {}
        let originPrefix = origin.path.hasSuffix("/") ? origin.path : origin.path + "/"
        let matchesOrigin: (URL) -> Bool = { $0.path == origin.path || $0.path.hasPrefix(originPrefix) }
        pendingExcludedByFolder = pendingExcludedByFolder.filter { !matchesOrigin($0.key) }
        budget.invalidate()
        if let current = active, matchesOrigin(current.folder) {
            active = nil
            excludedStamp = nil
            excludedKeys.removeAll()
            excludedLoadFailed = false
            needsExcludedSweep = false
        }
    }

    func sessions(in context: Context) -> [ChatSession] {
        guard active == context else { return [] }
        reloadExcludedKeys(in: context)
        guard !excludedLoadFailed else { return [] }
        let stored = read([ChatSession].self, from: context.folder.appending(path: "sessions.json"), in: context) ?? []
        return stored.filter { $0.incognito != true && isAllowed($0.key) }
    }

    func storeSessions(_ sessions: [ChatSession], in context: Context) {
        guard active == context else { return }
        let privateKeys = sessions.filter { $0.incognito == true || !Self.isCacheable($0.key) }.map(\.key)
        if privateKeys.isEmpty {
            reloadExcludedKeys(in: context)
        } else {
            markIncognito(privateKeys, in: context)
        }
        guard !excludedLoadFailed else { return }
        let eligible = sessions.filter { $0.incognito != true && isAllowed($0.key) }
        write(eligible, to: context.folder.appending(path: "sessions.json"), in: context)
    }

    func markIncognito(_ key: String, in context: Context) {
        markIncognito([key], in: context)
    }

    func markIncognito(_ keys: [String], in context: Context) {
        guard active == context, !keys.isEmpty else { return }
        for key in keys {
            let digest = Self.digest(key)
            if excludedKeys.insert(digest).inserted {
                pendingExcludedByFolder[context.folder, default: []].insert(digest)
                needsExcludedSweep = true
            }
        }
        reloadExcludedKeys(in: context)
    }

    func transcript(for key: String, in context: Context) -> CachedTranscript? {
        guard active == context else { return nil }
        reloadExcludedKeys(in: context)
        guard isAllowed(key) else { return nil }
        return read(CachedTranscript.self, from: transcriptURL(key, in: context), in: context)
    }

    func storeTranscript(_ transcript: CachedTranscript, for key: String, in context: Context) {
        guard active == context else { return }
        reloadExcludedKeys(in: context)
        guard isAllowed(key) else { return }
        let url = transcriptURL(key, in: context)
        var rows = transcript.messages.suffix(160)
        let encoder = JSONEncoder()
        while true {
            let complete = transcript.messages.count == rows.count
            let snapshot = CachedTranscript(
                messages: Array(rows),
                deltaCursor: complete ? transcript.deltaCursor : nil,
                olderPage: complete ? transcript.olderPage : nil,
                schemaVersion: CachedTranscript.currentSchemaVersion,
                forceReplaceWindow: (!complete || transcript.forceReplaceWindow == true) ? true : nil
            )
            guard let data = try? encoder.encode(snapshot) else { return }
            if data.count <= documentLimit || rows.count <= 1 {
                write(data, to: url, limit: documentLimit, in: context)
                return
            }
            rows = rows.suffix(rows.count / 2)
        }
    }

    func thumbnail(source: String, sessionKey: String, messageID: String, in context: Context) -> Data? {
        guard active == context else { return nil }
        reloadExcludedKeys(in: context)
        guard isAllowed(sessionKey) else { return nil }
        let url = thumbnailURL(source: source, sessionKey: sessionKey, messageID: messageID, in: context)
        return contents(of: url, limit: thumbnailLimit)
    }

    func storeThumbnail(
        _ bytes: Data, source: String, sessionKey: String, messageID: String, in context: Context
    ) {
        guard active == context else { return }
        reloadExcludedKeys(in: context)
        guard isAllowed(sessionKey) else { return }
        let url = thumbnailURL(source: source, sessionKey: sessionKey, messageID: messageID, in: context)
        write(bytes, to: url, limit: thumbnailLimit, in: context)
    }

    private func isAllowed(_ key: String) -> Bool {
        !excludedLoadFailed && !isKnownExcluded(key)
    }

    private func isKnownExcluded(_ key: String) -> Bool {
        !Self.isCacheable(key) || excludedKeys.contains(Self.digest(key))
    }

    private func excludedURL(in context: Context) -> URL {
        context.folder.appending(path: Self.excludedFileName)
    }

    private func reloadExcludedKeys(in context: Context) {
        let url = excludedURL(in: context)
        let stamp = ExclusionStamp(url)
        let pendingKeys = pendingExcludedByFolder[context.folder]
        if let stamp, stamp == excludedStamp, !excludedLoadFailed, pendingKeys == nil {
            if needsExcludedSweep { sweepExcludedFiles(in: context) }
            return
        }
        excludedStamp = nil
        if let pending = pendingKeys {
            excludedKeys.formUnion(pending)
        }
        do {
            let data = try Data(contentsOf: url)
            let diskSet = Set(try JSONDecoder().decode([String].self, from: data))
            excludedLoadFailed = false
            if !diskSet.isSubset(of: excludedKeys) { needsExcludedSweep = true }
            excludedKeys.formUnion(diskSet)
            if !excludedKeys.isSubset(of: diskSet) {
                persistExcludedKeys(in: context)
            } else {
                pendingExcludedByFolder.removeValue(forKey: context.folder)
                excludedStamp = stamp
            }
        } catch CocoaError.fileReadNoSuchFile {
            excludedLoadFailed = false
            if !excludedKeys.isEmpty { persistExcludedKeys(in: context) }
        } catch {
            excludedLoadFailed = true
        }
        if needsExcludedSweep { sweepExcludedFiles(in: context) }
    }

    private func persistExcludedKeys(in context: Context) {
        guard !excludedLoadFailed, let data = try? JSONEncoder().encode(Array(excludedKeys).sorted()) else {
            excludedLoadFailed = true
            try? FileManager.default.removeItem(at: context.folder.appending(path: "sessions.json"))
            return
        }
        do {
            try FileManager.default.createDirectory(at: context.folder, withIntermediateDirectories: true)
            let url = excludedURL(in: context)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            excludedStamp = ExclusionStamp(url)
            pendingExcludedByFolder.removeValue(forKey: context.folder)
        } catch {
            excludedLoadFailed = true
            try? FileManager.default.removeItem(at: context.folder.appending(path: "sessions.json"))
        }
    }

    nonisolated static func isCacheable(_ key: String) -> Bool {
        let parts = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(separator: ":")
        return !(parts.count == 4 && parts[0] == "agent" && parts[3].hasPrefix("incognito-"))
    }

    private func originFolder(_ endpoint: GatewayEndpoint) -> URL {
        root.appending(path: Self.digest(endpoint.origin))
    }

    private func transcriptURL(_ key: String, in context: Context) -> URL {
        context.folder.appending(path: Self.digest(key) + ".json")
    }

    private func thumbnailURL(source: String, sessionKey: String, messageID: String, in context: Context) -> URL {
        let prefix = Self.digest(sessionKey)
        let suffix = Self.digest(Self.digest(messageID) + Self.digest(source))
        return context.folder.appending(path: "\(prefix)-\(suffix).image")
    }

    private func sweepExcludedFiles(in context: Context) {
        let digests = Set(excludedKeys.filter(Self.isValidDigest))
        guard !digests.isEmpty else {
            needsExcludedSweep = false
            return
        }
        budget.invalidate()
        var allClean = sweepSessionsFile(in: context)
        do {
            let items = try FileManager.default.contentsOfDirectory(
                at: context.folder, includingPropertiesForKeys: nil
            )
            for url in items where shouldPurgeFile(url, digests: digests) {
                do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {} catch {
                    allClean = false
                }
            }
        } catch CocoaError.fileReadNoSuchFile {
            // Folder does not exist yet; nothing to purge.
        } catch {
            allClean = false
        }
        needsExcludedSweep = !allClean
    }

    private func sweepSessionsFile(in context: Context) -> Bool {
        let sessionsURL = context.folder.appending(path: "sessions.json")
        do {
            let data = try Data(contentsOf: sessionsURL)
            let stored = try JSONDecoder().decode([ChatSession].self, from: data)
            if stored.contains(where: { $0.incognito == true || isKnownExcluded($0.key) }) {
                let filtered = stored.filter { $0.incognito != true && !isKnownExcluded($0.key) }
                let encoded = try JSONEncoder().encode(filtered)
                try encoded.write(to: sessionsURL, options: [.atomic, .completeFileProtection])
            }
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return true
        } catch {
            do {
                try FileManager.default.removeItem(at: sessionsURL)
                return true
            } catch CocoaError.fileNoSuchFile {
                return true
            } catch {
                return false
            }
        }
    }

    private func shouldPurgeFile(_ url: URL, digests: Set<String>) -> Bool {
        let name = url.lastPathComponent
        if name == Self.excludedFileName || name == "sessions.json" { return false }
        if url.pathExtension == "json" {
            return digests.contains(url.deletingPathExtension().lastPathComponent)
        }
        if url.pathExtension == "image", let dash = name.firstIndex(of: "-") {
            return digests.contains(String(name[..<dash]))
        }
        return false
    }

    private static func isValidDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private func read<Value: Decodable>(_ type: Value.Type, from url: URL, in context: Context) -> Value? {
        guard active == context, let data = contents(of: url, limit: documentLimit) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func contents(of url: URL, limit: Int) -> Data? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL, in context: Context) {
        guard active == context, let data = try? JSONEncoder().encode(value) else { return }
        write(data, to: url, limit: documentLimit, in: context)
    }

    private func write(_ data: Data, to url: URL, limit: Int, in context: Context) {
        guard active == context else { return }
        guard data.count <= limit else {
            try? FileManager.default.removeItem(at: url)
            budget.invalidate()
            return
        }
        do {
            try FileManager.default.createDirectory(at: context.folder, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            budget.didWrite(url, size: data.count)
        } catch {
            // The chat remains available from the active connection when the cache is unwritable.
        }
    }

    nonisolated static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
