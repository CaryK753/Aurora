import Foundation

enum CursorUsageScanner {
    /// Cursor 的 Agent 会话日志没有 token 数，只能给出会话数量；配额需靠 CodexBar CLI 等方式获取。
    nonisolated static func scanAccount(now: Date = Date()) -> AIAccountUsage {
        let manager = FileManager.default
        let root = manager.homeDirectoryForCurrentUser.appendingPathComponent(".cursor/projects")
        let appPath = "/Applications/Cursor.app"
        var account = AIAccountUsage(id: "cursor|local", providerID: "cursor", label: T("本机"),
                                     configDir: root.path, isDefault: true)
        guard manager.fileExists(atPath: appPath) || manager.fileExists(atPath: root.path) else { return account }

        let cutoff = now.addingTimeInterval(-8 * 86_400)
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: keys,
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        let files = (enumerator?.allObjects as? [URL] ?? []).filter { url in
            guard url.pathExtension == "jsonl", url.path.contains("/agent-transcripts/"),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { return false }
            return (values.contentModificationDate ?? .distantPast) >= cutoff
        }
        account.sessions = files.count
        account.lastActive = files.compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max()
        account.localSourceNote = T("本地 Agent 会话日志")
        account.note = files.isEmpty
            ? T("尚未发现 Cursor Agent 会话")
            : TF("近 7 天 %d 个 Agent 会话 · 本地日志不含 token 数", files.count)
        return account
    }
}
