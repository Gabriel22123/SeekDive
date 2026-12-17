import Darwin
import Foundation

struct SavedSite: Equatable, Sendable {
    let title: String
    let url: URL
    var host: String { url.host?.lowercased() ?? "" }

    static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host(percentEncoded: true),
              !host.isEmpty, !host.contains("%"), url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return true
    }
}

/// A read-only title search. All matching destinations are peers, including subpages.
enum BookmarkStore {
    private struct Node: Decodable {
        let type: String
        let name: String?
        let url: String?
        let children: [Node]?
    }

    private struct Saved: Decodable { let roots: [String: Node] }

    private struct Search {
        let term: String
        var hits = [SavedSite]()
        var seen = Set<URL>()

        init(_ name: String) throws {
            term = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { throw Issue("请提供有效的书签名称。") }
        }

        mutating func add(_ data: Data) throws {
            guard let tree = try? JSONDecoder().decode(Saved.self, from: data)
            else { throw Issue("Chrome 书签文件格式异常，未返回不完整的匹配。") }
            for root in tree.roots.values { visit(root) }
        }

        mutating func visit(_ node: Node) {
            if node.type == "folder" {
                for child in node.children ?? [] { visit(child) }
                return
            }
            guard node.type == "url", let title = node.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  title.localizedCaseInsensitiveContains(term), let address = node.url,
                  let url = URL(string: address, encodingInvalidCharacters: false),
                  SavedSite.accepts(url), seen.insert(url).inserted else { return }
            hits.append(SavedSite(title: title, url: url))
        }
    }

    static func matches(_ name: String, in data: Data) throws -> [SavedSite] {
        try matches(name, in: [data])
    }

    static func matches(_ name: String, in files: [Data]) throws -> [SavedSite] {
        var search = try Search(name)
        for data in files { try search.add(data) }
        return search.hits
    }

    static func isProfile(_ name: String) -> Bool {
        name == "Default" || name.range(of: #"\AProfile [0-9]+\z"#, options: .regularExpression) != nil
    }

    static func lookup(_ name: String) throws -> [SavedSite] {
        var search = try Search(name)
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: false)
            .appendingPathComponent("Google/Chrome", isDirectory: true)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Issue("无法读取 Chrome 配置目录。") }
        guard let stream = fdopendir(fd) else {
            close(fd)
            throw Issue("无法枚举 Chrome 配置目录。")
        }
        defer { closedir(stream) }
        var found = false
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Issue("未能完整读取 Chrome 配置目录。") }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let name, isProfile(name), let data = try bookmarks(in: name, parent: fd) else { continue }
            try search.add(data)
            found = true
        }
        guard found else { throw Issue("没有可读的 Chrome 书签文件。") }
        return search.hits
    }

    // Keep each directory pinned. Never follow a symlink or read a different profile file.
    private static func bookmarks(in profile: String, parent: Int32) throws -> Data? {
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        let directory = openat(parent, profile, flags | O_DIRECTORY)
        guard directory >= 0 else { throw Issue("Chrome 配置目录不可用或包含符号链接。") }
        defer { close(directory) }
        let file = openat(directory, "Bookmarks", flags | O_NONBLOCK)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw Issue("书签文件不可用或包含符号链接。") }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_size > 0,
              info.st_size <= 32 * 1024 * 1024 else { throw Issue("书签文件类型、归属或大小异常。") }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size
        else { throw Issue("Chrome 书签读取不完整，请重试。") }
        return data
    }
}
