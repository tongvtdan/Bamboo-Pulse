import CryptoKit
import Darwin
import Foundation

/// Local metadata lookup for opted-in Claude Code sessions.
public enum ClaudeTitleLookup {
    public static let preferenceKey = "monitoring.claudeAutomaticTitles"

    public static var projects: URL {
        let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        let root = config.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        return root.appendingPathComponent("projects")
    }

    static func hookID(_ uuid: UUID) -> String {
        let bytes = SHA256.hash(data: Data(("claude-code/" + uuid.uuidString).utf8))
        return "claude-" + bytes.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func session(in path: String) -> UUID? {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.utf8.contains(0), let filename = path.split(separator: "/").last,
              filename.hasSuffix(".jsonl") else { return nil }
        let value = String(filename.dropLast(6))
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return nil }
        return uuid
    }

    static func projectDirectory(for path: String, under projects: URL) -> String? {
        let prefix = projects.path + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0] != ".", parts[0] != "..",
              parts[0].utf8.count <= 255, !path.utf8.contains(0) else { return nil }
        return String(parts[0])
    }

    private static func openOwned(_ fd: Int32, name: String, directory: Bool) -> Int32? {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let child = openat(fd, name, flags)
        guard child >= 0 else { return nil }
        var info = stat()
        guard fstat(child, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1 else { close(child); return nil }
        return child
    }

    struct TitleRecord: Equatable, Sendable {
        let title: String
        let isCustom: Bool
        let offset: Int64
    }

    struct Snapshot: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let changeSeconds: Int
        let changeNanos: Int
        var record: TitleRecord?
        var title: String? { record?.title }
    }

    static func lookup(_ path: String, under projects: URL, cached: Snapshot? = nil) -> Snapshot? {
        guard let uuid = session(in: path), let project = projectDirectory(for: path, under: projects),
              let config = openOwned(AT_FDCWD, name: projects.deletingLastPathComponent().path, directory: true)
        else { return nil }
        defer { close(config) }
        guard let root = openOwned(config, name: projects.lastPathComponent, directory: true) else { return nil }
        defer { close(root) }
        guard let folder = openOwned(root, name: project, directory: true) else { return nil }
        defer { close(folder) }
        guard let file = openOwned(folder, name: uuid.uuidString.lowercased() + ".jsonl", directory: false)
        else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_size > 0 else { return nil }

        var snapshot = Snapshot(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                                changeSeconds: info.st_ctimespec.tv_sec, changeNanos: info.st_ctimespec.tv_nsec,
                                record: cached?.record)
        if snapshot == cached { return cached }
        if cached?.device != info.st_dev || cached?.inode != info.st_ino || info.st_size <= (cached?.size ?? 0) {
            snapshot.record = nil
        }

        // Claude's SDK looks in the head and tail. Parse complete top-level title records only.
        let limit = 65536
        let end = info.st_size
        let tail = max(0, end - Int64(limit))
        let offsets: [Int64] = end <= limit ? [0] : [0, tail]
        let customKey = Data(#""customTitle""#.utf8)
        let generatedKey = Data(#""aiTitle""#.utf8)
        for offset in offsets {
            // Include the preceding delimiter when a record starts exactly at the tail boundary.
            let start = max(0, offset - 1)
            let length = Int(min(Int64(limit), end - offset) + offset - start)
            var bytes = [UInt8](repeating: 0, count: length)
            guard pread(file, &bytes, length, start) == length else { return nil }
            // Every JSONL record ends in a newline. Skip a partial first/last line at a window edge.
            var lines = bytes.split(separator: 10, omittingEmptySubsequences: false).dropLast()
            if offset > 0 { lines = lines.dropFirst() }
            for line in lines where !line.isEmpty && line.count <= 8192 {
                let data = Data(line)
                guard data.range(of: generatedKey) != nil || data.range(of: customKey) != nil,
                      let record = try? StrictJSON.object(data, byteLimit: 8192) as? [String: Any],
                      let id = record["sessionId"] as? String, UUID(uuidString: id) == uuid,
                      let type = record["type"] as? String else { continue }
                let key: String
                switch type {
                case "ai-title": key = "aiTitle"
                case "custom-title": key = "customTitle"
                default: continue
                }
                guard let title = record[key] as? String, HookEvent.displayableTitle(title) else { continue }
                let isCustom = type == "custom-title"
                let position = start + Int64(line.startIndex)
                if let prior = snapshot.record {
                    if prior.isCustom && !isCustom { continue }
                    if prior.isCustom == isCustom && prior.offset > position { continue }
                }
                snapshot.record = TitleRecord(title: title, isCustom: isCustom, offset: position)
            }
        }
        return snapshot
    }
}

actor ClaudeTitleReader {
    let projects: URL
    init(projects: URL) { self.projects = projects }

    func read(_ paths: Set<String>, cached: [String: ClaudeTitleLookup.Snapshot]) -> [String: ClaudeTitleLookup.Snapshot] {
        var result = [String: ClaudeTitleLookup.Snapshot]()
        for path in paths {
            if Task.isCancelled { break }
            result[path] = ClaudeTitleLookup.lookup(path, under: projects, cached: cached[path])
        }
        return result
    }
}
