import CryptoKit
import Darwin
import Foundation

/// Shell quoting for hook commands that embed the Pulse executable path.
enum ShellQuote {
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Splits `'<path>' <rest>` produced by `quote`; nil for any other shape.
    static func splitQuotedPrefix(_ command: String) -> (path: String, rest: String)? {
        guard command.hasPrefix("'") else { return nil }
        var path = ""
        var index = command.index(after: command.startIndex)
        while index < command.endIndex {
            if command[index...].hasPrefix("'\\''") {
                path.append("'")
                index = command.index(index, offsetBy: 4)
            } else if command[index] == "'" {
                let rest = command[command.index(after: index)...]
                return path.isEmpty ? nil : (path, String(rest))
            } else {
                path.append(command[index])
                index = command.index(after: index)
            }
        }
        return nil
    }

    /// True when `command` is exactly a quoted absolute path followed by `suffix`.
    static func isPulseCommand(_ command: String, suffix: String) -> Bool {
        guard let parts = splitQuotedPrefix(command) else { return false }
        return parts.path.hasPrefix("/") && parts.rest == suffix
    }
}

/// Writes user-owned configuration files all-or-nothing, preserving permissions,
/// and restores the exact original bytes when Pulse's own change is undone unedited.
public struct UserConfigWriter {
    public typealias Transform = (Data?) throws -> Data?
    let root: URL
    let backups: URL

    public init(root: URL, backups: URL) {
        self.root = root
        self.backups = backups
    }

    public static func defaultBackups(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Bamboo Pulse/config-backups")
    }

    func conflict(_ path: String) -> NSError {
        NSError(domain: "PulseConfig", code: 1, userInfo: [NSLocalizedDescriptionKey:
            "Pulse could not safely update " + path + ". Check its permissions, JSON and existing Pulse entries, then retry."])
    }

    private func directory(_ url: URL, create: Bool) throws {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            guard errno == ENOENT else { throw conflict(url.path) }
            guard create else { return }
            guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw conflict(url.path) }
            guard lstat(url.path, &st) == 0 else { throw conflict(url.path) }
        }
        guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(), st.st_mode & 0o022 == 0 else { throw conflict(url.path) }
    }

    /// Ancestors between `root` and the file must be safe; missing ones are created on write.
    private func parents(of file: URL, create: Bool) throws {
        var chain: [URL] = []
        var cursor = file.deletingLastPathComponent().standardizedFileURL
        let top = root.standardizedFileURL.path
        while cursor.path.hasPrefix(top) {
            chain.insert(cursor, at: 0)
            guard cursor.path != top else { break }
            cursor = cursor.deletingLastPathComponent()
        }
        for url in chain { try directory(url, create: create) }
    }

    private func readNode(_ file: URL) throws -> (data: Data, mode: mode_t)? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw conflict(file.path)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_mode & 0o022 == 0, st.st_size <= 1_048_576 else { throw conflict(file.path) }
        return (try handle.read(upToCount: 1_048_577) ?? Data(), st.st_mode & 0o777)
    }

    public func read(_ file: URL) throws -> Data? {
        try parents(of: file, create: false)
        return try readNode(file)?.data
    }

    // MARK: Exact-restore records

    private struct Record: Codable {
        let path: String
        let original: Data?
        let written: String
    }

    private static func digest(_ data: Data?) -> String {
        guard let data else { return "absent" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func recordURL(_ file: URL) -> URL {
        backups.appendingPathComponent(Self.digest(Data(file.standardizedFileURL.path.utf8)) + ".json")
    }

    private func loadRecord(_ file: URL) -> Record? {
        guard let node = try? readNode(recordURL(file)),
              let record = try? JSONDecoder().decode(Record.self, from: node.data),
              record.path == file.standardizedFileURL.path else { return nil }
        return record
    }

    private func saveRecord(_ record: Record, for file: URL) throws {
        let parent = backups.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try directory(backups, create: true)
        let target = recordURL(file)
        let stage = backups.appendingPathComponent(".pulse-" + UUID().uuidString)
        let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw conflict(target.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: try JSONEncoder().encode(record))
            try handle.close()
            guard rename(stage.path, target.path) == 0 else { throw conflict(target.path) }
        } catch { try? FileManager.default.removeItem(at: stage); throw error }
    }

    private func dropRecord(_ file: URL) {
        try? FileManager.default.removeItem(at: recordURL(file))
    }

    // MARK: Apply

    /// Plans every file before writing any. With `restoring`, a file whose bytes are still
    /// exactly what Pulse wrote returns to its recorded original bytes.
    public func apply(_ changes: [(file: URL, transform: Transform)], restoring: Bool) throws {
        var plans: [(file: URL, before: Data?, after: Data?, mode: mode_t?, record: Record?)] = []
        for (file, transform) in changes {
            try parents(of: file, create: false)
            let node = try readNode(file)
            let before = node?.data
            let record = loadRecord(file)
            let unedited = record.map { $0.written == Self.digest(before) } ?? false
            var after = try transform(before)
            if restoring, unedited, let record, after != before { after = record.original }
            plans.append((file, before, after, node?.mode, record))
        }
        var applied: [(file: URL, before: Data?, after: Data?, mode: mode_t?)] = []
        var failure: Error?
        for plan in plans where plan.before != plan.after {
            do {
                if !restoring {
                    // Keep the first recorded original across repeated, unedited writes.
                    let unedited = plan.record.map { $0.written == Self.digest(plan.before) } ?? false
                    let original = unedited ? plan.record!.original : plan.before
                    try saveRecord(Record(path: plan.file.standardizedFileURL.path, original: original,
                                          written: Self.digest(plan.after)), for: plan.file)
                }
                try replace(plan.file, from: plan.before, to: plan.after, mode: plan.mode)
                applied.append((plan.file, plan.before, plan.after, plan.mode))
            } catch {
                failure = error
                break
            }
        }
        guard let failure else {
            if restoring { for plan in plans { dropRecord(plan.file) } }
            return
        }
        // Best effort: attempt every rollback and report the original failure.
        for step in applied.reversed() {
            try? replace(step.file, from: step.after, to: step.before, mode: step.mode)
        }
        throw failure
    }

    private func replace(_ file: URL, from before: Data?, to after: Data?, mode: mode_t?) throws {
        try parents(of: file, create: true)
        guard try readNode(file)?.data == before else { throw conflict(file.path) }
        let stage = file.deletingLastPathComponent().appendingPathComponent(".pulse-" + UUID().uuidString)
        if let after {
            // Keep the user's permissions; never widen beyond what read() accepts.
            let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            guard fd >= 0 else { throw conflict(file.path) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                if let mode { guard fchmod(fd, mode & 0o755) == 0 else { throw conflict(file.path) } }
                try handle.write(contentsOf: after)
                try handle.close()
            } catch { try? FileManager.default.removeItem(at: stage); throw error }
        }
        if before == nil {
            defer { try? FileManager.default.removeItem(at: stage) }
            guard renamex_np(stage.path, file.path, UInt32(RENAME_EXCL)) == 0 else { throw conflict(file.path) }
            return
        }
        let swapped = after != nil
        let result = swapped ? renamex_np(stage.path, file.path, UInt32(RENAME_SWAP))
                             : renamex_np(file.path, stage.path, UInt32(RENAME_EXCL))
        guard result == 0 else { try? FileManager.default.removeItem(at: stage); throw conflict(file.path) }
        guard (try? readNode(stage))?.data == before else {
            // A concurrent edit landed between the check and the swap. Put it back in place
            // so this file is unchanged; otherwise keep it at the recovery path.
            let restored = swapped ? renamex_np(stage.path, file.path, UInt32(RENAME_SWAP)) == 0
                                   : renamex_np(stage.path, file.path, UInt32(RENAME_EXCL)) == 0
            if restored {
                try? FileManager.default.removeItem(at: stage)
                throw conflict(file.path)
            }
            throw conflict(stage.path)
        }
        try FileManager.default.removeItem(at: stage)
    }
}
