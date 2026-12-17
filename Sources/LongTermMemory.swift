import Foundation
import Combine
import Darwin

// Only the preferences editor writes notes. No transcript, tool result,
// screen data or API credential belongs in this store.
@MainActor final class LongTermMemory: ObservableObject {
    static let shared = LongTermMemory()
    static let maxNotes = 20
    static let maxCharacters = 240

    struct Note: Identifiable, Codable, Equatable {
        let id: UUID
        let text: String
    }
    private struct Stored: Codable, Equatable {
        let notes: [Note]
        let sharing: Bool
    }
    @Published private(set) var notes = [Note]()
    @Published private(set) var sharing = false
    @Published private(set) var loadError: String?
    private let directory: URL?
    private static let filename = "notes.json"
    private static let byteLimit = 128 * 1024
    private static let storageError = "无法安全读写本机记忆。本次运行已停止共享，磁盘上的原设置可能仍然有效。请检查目录和权限，恢复后再确认共享状态。"

    private static func defaultDirectory() -> URL? {
        let name = Bundle.main.bundleIdentifier ?? "org.seekdive.desktop"
        guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil else {return nil}
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(name, isDirectory: true).appendingPathComponent("Memory", isDirectory: true)
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory()
        do {
            refresh(try read())
        } catch {
            loadError = Self.storageError
        }
    }

    private var cached: Stored {Stored(notes: notes, sharing: sharing)}
    private func refresh(_ saved: Stored) {
        if notes != saved.notes {notes = saved.notes}
        if sharing != saved.sharing {sharing = saved.sharing}
    }

    private func read() throws -> Stored {
        guard let folder = try openDirectory(create: false) else {return Stored(notes: [], sharing: false)}
        defer {close(folder)}
        return try read(folder)
    }

    private func read(_ folder: Int32) throws -> Stored {
        guard let info = try existingFile(folder) else {return Stored(notes: [], sharing: false)}
        guard info.st_size > 0, info.st_size <= Self.byteLimit else {throw Issue(Self.storageError)}
        let fd = openat(folder, Self.filename, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {throw Issue(Self.storageError)}
        defer {close(fd)}
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              current.st_nlink == 1, current.st_mode & 0o777 == 0o600,
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Self.byteLimit + 1),
              bytes.count == info.st_size else {throw Issue(Self.storageError)}
        let saved = try JSONDecoder().decode(Stored.self, from: bytes)
        guard saved.notes.count <= Self.maxNotes, Set(saved.notes.map(\.id)).count == saved.notes.count,
              saved.notes.allSatisfy({Self.valid($0.text)}) else {throw Issue(Self.storageError)}
        return saved
    }

    private static func valid(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 4096 && text.count <= maxCharacters &&
            text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !text.contains("\0") && ModelTextPrivacy.sanitized(text) == text
    }

    func save(_ text: String, id: UUID? = nil) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.valid(value) else {throw Issue("记忆须为 1–240 个字符，请移除凭据或敏感信息。")}
        var next = notes
        if let id {
            guard let i = next.firstIndex(where: {$0.id == id}) else {throw Issue("该条记忆已不存在。")}
            next[i] = Note(id: id, text: value)
        } else {
            guard next.count < Self.maxNotes else {throw Issue("最多保存 20 条记忆。")}
            next.append(Note(id: UUID(), text: value))
        }
        try persist(Stored(notes: next, sharing: sharing))
    }

    func delete(_ id: UUID) throws {
        let next = notes.filter {$0.id != id}
        guard next.count != notes.count else {throw Issue("该条记忆已不存在。")}
        if next.isEmpty {try clear()}
        else {try persist(Stored(notes: next, sharing: sharing))}
    }

    func clear() throws {try persist(nil)}

    func setSharing(_ enabled: Bool) throws {
        try persist(Stored(notes: notes, sharing: enabled), revoke: !enabled)
    }

    func modelNotes(key: String) -> [String] {
        guard sharing, loadError == nil else {return []}
        // Read the current file on every opt-in, including format retries.
        // Never send a cached copy after another instance revoked sharing.
        do {
            let disk = try read()
            guard cached == disk else {refresh(disk); return []}
        } catch {
            sharing = false
            loadError = Self.storageError
            return []
        }
        return notes.prefix(Self.maxNotes).compactMap { note in
            let safe = ModelTextPrivacy.sanitized(note.text, key: key)
            return safe == note.text && Self.valid(safe) ? safe : nil
        }
    }

    // Walk by descriptor, refusing links even in an intermediate component.
    // Opening settings on a fresh installation creates no files or directories.
    private func openDirectory(create: Bool, writing: Bool = false) throws -> Int32? {
        guard let directory, directory.isFileURL, (directory.host ?? "").isEmpty,
              directory.path.hasPrefix("/"), !directory.path.contains("\0") else {throw Issue(Self.storageError)}
        let parts = directory.path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else {throw Issue(Self.storageError)}
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var dir = open("/", flags)
        guard dir >= 0 else {throw Issue(Self.storageError)}
        defer {if dir >= 0 {close(dir)}}
        for part in parts {
            var child = openat(dir, part, flags)
            if child < 0 && errno == ENOENT {
                guard create else {return nil}
                guard mkdirat(dir, part, 0o700) == 0 || errno == EEXIST else {throw Issue(Self.storageError)}
                child = openat(dir, part, flags)
            }
            guard child >= 0 else {throw Issue(Self.storageError)}
            close(dir)
            dir = child
        }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700
        else {throw Issue(Self.storageError)}
        // Lock the stable directory, since an atomic save swaps the file inode.
        guard flock(dir, (writing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {throw Issue(Self.storageError)}
        let result = dir
        dir = -1
        return result
    }

    private func existingFile(_ folder: Int32) throws -> stat? {
        var info = stat()
        guard fstatat(folder, Self.filename, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT {return nil}
            throw Issue(Self.storageError)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else {throw Issue(Self.storageError)}
        return info
    }

    private struct Conflict: Error {}
    private func persist(_ change: Stored?, revoke: Bool = false) throws {
        var state = change
        if let loadError, state != nil {throw Issue(loadError)}
        do {
            if let folder = try openDirectory(create: state != nil, writing: true) {
                defer {close(folder)}
                let existing = try existingFile(folder)
                if loadError == nil {
                    let latest = try read(folder)
                    if revoke {
                        state = Stored(notes: latest.notes, sharing: false)
                    } else if cached != latest {
                        refresh(latest)
                        throw Conflict()
                    }
                }
                if let state {
                    let bytes = try JSONEncoder().encode(state)
                    guard bytes.count <= Self.byteLimit else {throw Issue(Self.storageError)}
                    let temp = ".notes-" + UUID().uuidString
                    let fd = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard fd >= 0 else {throw Issue(Self.storageError)}
                    defer {close(fd); unlinkat(folder, temp, 0)}
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    try file.write(contentsOf: bytes)
                    try file.synchronize()
                    guard renameat(folder, temp, folder, Self.filename) == 0 else {throw Issue(Self.storageError)}
                } else if existing != nil {
                    guard unlinkat(folder, Self.filename, 0) == 0 else {throw Issue(Self.storageError)}
                }
            }
            notes = state?.notes ?? []
            sharing = state?.sharing ?? false
            loadError = nil
        } catch is Conflict {
            throw Issue("其他窗口已修改记忆。已更新列表，本次修改未写入，请核对后重试。")
        } catch {
            sharing = false
            loadError = Self.storageError
            throw Issue(Self.storageError)
        }
    }
}
