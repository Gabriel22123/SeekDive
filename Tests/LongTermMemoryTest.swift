import Foundation

// A fresh local directory isolates this executable from the user's store.
@main @MainActor struct LongTermMemoryTest {
    private static func fails(_ work: () throws -> Void) {
        do {
            try work()
            preconditionFailure("Expected a rejected change")
        } catch {}
    }

    static func main() throws {
        let fm = FileManager.default
        // Foundation can shorten the canonical system temp path through a
        // symlink. Resolve only this trusted base, never the test inputs.
        guard let canonical = realpath(fm.temporaryDirectory.path, nil) else {throw Issue("Missing temporary root")}
        defer {free(canonical)}
        let root = URL(fileURLWithPath: String(cString: canonical)).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer {try? fm.removeItem(at: root)}
        let directory = root.appendingPathComponent("Memory")
        let url = directory.appendingPathComponent("notes.json")
        let memory = LongTermMemory(directory: directory)
        precondition(memory.loadError == nil && !memory.sharing && memory.notes.isEmpty)
        precondition(!fm.fileExists(atPath: directory.path))
        for invalid in ["  ", String(repeating: "字", count: 241), "验证码为 " + "123456",
                        "token" + "=test", "Bearer " + "synthetic", "密钥：" + "演示"] {
            fails {try memory.save(invalid)}
        }
        precondition(!fm.fileExists(atPath: directory.path))
        try memory.save(" 用短句回答。 ")
        let id = memory.notes[0].id
        precondition(memory.notes[0].text == "用短句回答。" && memory.modelNotes(key: "").isEmpty)
        let dirMode = try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        let fileMode = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        precondition(dirMode?.intValue == 0o700 && fileMode?.intValue == 0o600)
        try memory.save("优先用表格。", id: id)
        try memory.save("测试标记")
        fails {try memory.save("覆盖", id: UUID())}
        fails {try memory.delete(UUID())}
        fails {try memory.save("密码：演示", id: id)}
        precondition(memory.notes[0].id == id && memory.notes[0].text == "优先用表格。")
        try memory.setSharing(true)
        let restored = LongTermMemory(directory: directory)
        precondition(restored.sharing && restored.notes == memory.notes)
        precondition(restored.modelNotes(key: "测试标记") == ["优先用表格。"])
        try restored.delete(id)
        try restored.setSharing(false)
        precondition(!LongTermMemory(directory: directory).sharing && restored.modelNotes(key: "").isEmpty)
        try restored.delete(restored.notes[0].id)
        precondition(!fm.fileExists(atPath: url.path))
        print("OK manual preferences, private permissions, edit/delete/reload, sharing off by default and credential filtering")

        for n in 1...20 {try restored.save("偏好 \(n)")}
        try restored.save(String(repeating: "字", count: 240), id: restored.notes[0].id)
        fails {try restored.save("超出上限")}
        try restored.setSharing(true)
        precondition(restored.modelNotes(key: "").count == 20)
        try restored.clear()
        precondition(restored.notes.isEmpty && !restored.sharing && !fm.fileExists(atPath: url.path))
        let remaining = try fm.contentsOfDirectory(atPath: directory.path)
        precondition(remaining.isEmpty)
        try restored.save("本机")
        try Data("invalid".utf8).write(to: url)
        let bad = LongTermMemory(directory: directory)
        precondition(bad.loadError != nil && !bad.sharing && bad.modelNotes(key: "").isEmpty)
        fails {try bad.save("覆盖")}
        try bad.clear()
        precondition(bad.loadError == nil && !fm.fileExists(atPath: url.path))
        print("OK capacity, corrupt storage fails closed and explicit clear removes data")

        try bad.save("偏好甲")
        try bad.setSharing(true)
        let reader = LongTermMemory(directory: directory)
        let writer = LongTermMemory(directory: directory)
        precondition(reader.modelNotes(key: "") == ["偏好甲"])
        try bad.setSharing(false)
        precondition(reader.modelNotes(key: "").isEmpty && !reader.sharing)
        fails {try writer.save("偏好乙")}
        precondition(!writer.sharing && LongTermMemory(directory: directory).notes == bad.notes)
        try bad.setSharing(true)
        let old = LongTermMemory(directory: directory)
        let oldEditor = LongTermMemory(directory: directory)
        try bad.clear()
        precondition(old.modelNotes(key: "").isEmpty && old.notes.isEmpty && !old.sharing)
        fails {try oldEditor.setSharing(true)}
        precondition(!fm.fileExists(atPath: url.path))
        try bad.save("偏好丙")
        try bad.setSharing(true)
        let revoker = LongTermMemory(directory: directory)
        try bad.save("偏好丁")
        try revoker.setSharing(false)
        let current = LongTermMemory(directory: directory)
        precondition(current.notes == bad.notes && !current.sharing)
        try current.setSharing(true)
        try Data("invalid".utf8).write(to: url)
        precondition(current.modelNotes(key: "").isEmpty && !current.sharing && current.loadError != nil)
        try current.clear()
        print("OK cross-instance opt-out, clear, stale writer conflict, concurrent edit preservation and read failure")

        let other = root.appendingPathComponent("Elsewhere")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        for badPath in [link, link.appendingPathComponent("Nested"),
                        directory.appendingPathComponent("../Elsewhere")] {
            let unsafe = LongTermMemory(directory: badPath)
            precondition(unsafe.loadError != nil)
            fails {try unsafe.save("跳转")}
        }
        let sentinel = other.appendingPathComponent("keep")
        let original = Data("unchanged".utf8)
        try original.write(to: sentinel)
        try fm.createSymbolicLink(at: url, withDestinationURL: sentinel)
        precondition(LongTermMemory(directory: directory).loadError != nil)
        fails {try bad.save("跳转")}
        fails {try bad.clear()}
        let contents = try Data(contentsOf: sentinel)
        precondition(contents == original)
        print("OK directory, ancestor and file symlinks plus traversal rejected without modifying the destination")
    }
}
