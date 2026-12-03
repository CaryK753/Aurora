import AppKit

@MainActor
func checkSearchPaging(in parent: URL) throws {
    var gate = ClipboardSearchDebounce()
    let start = ContinuousClock.now
    func t(_ ms: Int) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(ms)) }
    check("initial empty search reads immediately", gate.deadline(for: "", now: t(0)) == nil)
    check("first nonempty edit is debounced", gate.deadline(for: "a", now: t(0)) == t(140))
    check("page or history changes during typing do not extend the deadline",
          gate.deadline(for: "a", now: t(85)) == t(140))
    check("a further keystroke starts its own delay", gate.deadline(for: "ab", now: t(90)) == t(230))
    check("settled query can page, filter or refresh immediately",
          gate.deadline(for: "ab", now: t(230)) == nil && gate.deadline(for: "ab", now: t(280)) == nil)
    check("editing again starts a new delay", gate.deadline(for: "abc", now: t(290)) == t(430))
    check("clearing cancels the pending delay", gate.deadline(for: "", now: t(300)) == nil)
    check("retyping after clear debounces anew", gate.deadline(for: "abc", now: t(310)) == t(450))

    let dir = parent.appendingPathComponent("search-page")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let suite = "clipboard.paging." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.set(false, forKey: "clipboard.enabled")
    let board = NSPasteboard.withUniqueName()
    defer {
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
    var items = [ClipItem]()
    do {
        let store = try ClipboardHistoryStore(url: dir.appendingPathComponent("clipboard.sqlite3"))
        for i in 0..<72 {
            let kind: ClipKind = [.text, .rich, .link][i % 3]
            let text = String(repeating: "正文", count: 150) + (i % 7 == 0 ? "" : " Ömega")
                + (i >= 18 ? " unpinned-only" : "")
            let item = ClipItem(kind: kind, text: text, date: Date(timeIntervalSince1970: Double(i)),
                                pinned: i < 18, byteCount: text.utf8.count)
            _ = try store.record(item, dedupe: false, limit: 100)
            items.append(item)
        }
    }
    let service = ClipboardService(pasteboard: board, defaults: defaults, supportDirectory: dir)
    typealias Page = (rows: [ClipItem], pinned: [ClipItem])
    func read(_ query: String, _ filter: ClipFilter, _ offset: Int, includePins: Bool = true) -> Page {
        var result: Page?
        let task = Task { @MainActor in
            result = await service.summaries(query: query, filter: filter, pinnedFirst: false,
                                             limit: 31, offset: offset, includePinned: includePins)
        }
        let timeout = ContinuousClock.now.advanced(by: .seconds(4))
        while result == nil, ContinuousClock.now < timeout {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        defer { task.cancel() }
        precondition(result != nil && !service.storageFailed, "timed out or failed to load search results")
        return result!
    }
    let matches = items.reversed().filter { $0.text.contains("Ömega") }
    let second = read("öMEGA", .all, 30)
    check("pinned shortcuts do not narrow or reorder the main page",
          second.rows.map(\.id) == matches.dropFirst(30).prefix(31).map(\.id))
    let expectedPins = matches.filter(\.pinned)
    check("up to nine newest Unicode tail matches supply shortcuts across pages",
          expectedPins.count > 9 && second.pinned.map(\.id) == expectedPins.prefix(9).map(\.id))
    let text = matches.filter { $0.kind == .text || $0.kind == .rich }
    let filtered = read("öMEGA", .text, 30)
    check("text and rich rows and shortcuts both respect the selected filter",
          filtered.rows.map(\.id) == text.dropFirst(30).prefix(31).map(\.id)
          && filtered.pinned.map(\.id) == text.filter(\.pinned).prefix(9).map(\.id))
    let none = read("unpinned-only", .all, 30)
    check("no matching pins yields no shortcuts despite a populated second page",
          !none.rows.isEmpty && none.pinned.isEmpty)
    check("a request without shortcuts does not return any", read("öMEGA", .all, 0, includePins: false).pinned.isEmpty)
}
