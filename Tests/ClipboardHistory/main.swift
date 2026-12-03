import SQLite3
import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sqlite = directory.appendingPathComponent("clipboard.sqlite3")
let legacy = directory.appendingPathComponent("clipboard.json")
func make(_ i: Int, pinned: Bool = false, image: String? = nil) -> ClipItem {
    let text = "item \(i) " + String(repeating: "数据", count: 500) + " Ömega-\(i)\0end"
    return ClipItem(kind: image == nil ? .text : .image, text: text, imageFile: image,
                    date: Date(timeIntervalSince1970: Double(i)), pinned: pinned, source: "fixture",
                    sourceBundle: "local.fixture", byteCount: text.utf8.count)
}
func check(_ message: String, _ assertion: @autoclosure () throws -> Bool) rethrows {
    let passed = try assertion()
    precondition(passed, message)
    print("PASS: \(message)")
}
let old = (1...9).reversed().map { make($0, pinned: $0 == 1, image: $0 == 2 ? "sample.png" : nil) }
let original = try JSONEncoder().encode(old)
try original.write(to: legacy)
do {
    let db = try ClipboardHistoryStore(url: sqlite)
    try db.migrateLegacy(from: legacy)
    try check("JSON migrates transactionally with attachment metadata",
              db.stats().count == 9 && !FileManager.default.fileExists(atPath: legacy.path)
                && db.item(id: old[7].id)?.imageFile == "sample.png")
    let recent = try db.recent()
    try check("five complete hot records in saved-time order", db.recent().map(\.id) == Array(old.prefix(5)).map(\.id)
              && recent[0].text == old[0].text)
    let page1 = try db.page(query: "", filter: .all, pinnedFirst: false, limit: 3, offset: 0)
    let page2 = try db.page(query: "", filter: .all, pinnedFirst: false, limit: 3, offset: 3)
    check("cold pages are disjoint and contain summaries, not bodies",
          page1.map(\.id) == Array(old.prefix(3)).map(\.id) && page2.map(\.id) == old[3...5].map(\.id)
              && (page1 + page2).allSatisfy { $0.text.isEmpty && !$0.preview.isEmpty })
    let reader = try ClipboardHistoryStore(url: sqlite, readOnly: true)
    try check("read-only background connection sees committed WAL and can search full text",
              reader.page(query: "öMEGA-3", filter: .text, pinnedFirst: true, limit: 9, offset: 0).map(\.id) == [old[6].id])
    let cancelled = ClipboardHistoryStore.ReadCancellation()
    cancelled.cancel()
    var entered = false
    do { try reader.withCancellableRead(cancelled) { entered = true } } catch is CancellationError {}
    check("a cancelled queued search never starts the read", !entered)
    let active = ClipboardHistoryStore.ReadCancellation()
    var interrupted = false
    do {
        try reader.withCancellableRead(active) {
            active.cancel() // after the progress handler was installed
            _ = try reader.page(query: "not present", filter: .all, pinnedFirst: true, limit: 30, offset: 0)
        }
    } catch let e as ClipboardHistoryStore.StorageError { interrupted = e.code == SQLITE_INTERRUPT }
    try check("SQLite interrupts an active read without poisoning later reads or the writer",
              interrupted && reader.page(query: "", filter: .all, pinnedFirst: false, limit: 1, offset: 0).count == 1 && db.stats().count == 9)
    var rejectedWrite = false
    do { _ = try reader.clear(keepPinned: false) } catch { rejectedWrite = true }
    try check("read-only connection rejects mutations", rejectedWrite && db.stats().count == 9)
    let hit = try db.page(query: "öMEGA-3", filter: .text, pinnedFirst: true, limit: 30, offset: 0)
    try check("search finds Unicode match past preview; cold item returns full body including NUL",
              hit.map(\.id) == [old[6].id] && db.item(id: old[6].id)?.text == old[6].text)
    try check("pins can be browsed independently of the hot five",
              db.page(query: "", filter: .pinned, pinnedFirst: true, limit: 9, offset: 0).map(\.id) == [old[8].id])
    var duplicate = old[6]
    duplicate.date = Date(timeIntervalSince1970: 10)
    duplicate.source = "recopied"
    let recorded = try db.record(duplicate, dedupe: true, limit: 20)
    try check("cold dedupe promotes same UUID and increments copies",
              recorded.duplicate && db.recent(keeping: recent).first?.id == duplicate.id
                && db.item(id: duplicate.id)?.copies == 2 && db.stats().count == 9)
    let removed = try db.record(make(11), dedupe: false, limit: 9)
    try check("one overflow evicts only oldest unpinned; committed attachment returned",
              removed.removed.count == 1 && removed.removed[0].image == "sample.png"
                && db.item(id: old[8].id) != nil && db.stats().count == 9)
    var edited = try db.item(id: old[5].id)!
    edited.text = "edited cold body"
    edited.byteCount = edited.text.utf8.count
    edited.date = Date(timeIntervalSince1970: 12)
    try db.update(edited)
    try check("editing cold record is durable, preserves identity and updates order", db.recent().first?.text == edited.text)
}
do {
    let db = try ClipboardHistoryStore(url: sqlite)
    try check("reopen keeps old dates and data; no TTL trimming", db.stats().count == 9 && db.stats().pinned == 1
              && db.recent().first?.text == "edited cold body")
    _ = try db.clear(keepPinned: true)
    try check("manual clear unpinned preserves pin", db.stats().count == 1 && db.stats().pinned == 1)
    _ = try db.clear(keepPinned: false)
    try original.write(to: legacy) // simulate an old source file left by failed cleanup after commit
    try db.migrateLegacy(from: legacy)
    try check("manual clear all survives restart/migration retry", db.stats().count == 0 && db.recent().isEmpty)
}
do {
    let db = try ClipboardHistoryStore(url: sqlite)
    for i in 1...6 { _ = try db.record(make(i, pinned: true), dedupe: false, limit: 5) }
    _ = try db.record(make(7), dedupe: false, limit: 5)
    try check("pinned overflow never evicts pinned entries", db.stats().count == 6 && db.stats().pinned == 6)
    let attrs = try FileManager.default.attributesOfItem(atPath: sqlite.path)
    check("private database permissions", attrs[.posixPermissions] as? Int == 0o600)
}
let broken = directory.appendingPathComponent("broken.json")
let bytes = Data("not-a-json-array".utf8)
try bytes.write(to: broken)
let failedDB = try ClipboardHistoryStore(url: directory.appendingPathComponent("failed.sqlite3"))
var migrationFailed = false
do { try failedDB.migrateLegacy(from: broken) } catch { migrationFailed = true }
try check("failed migration leaves original untouched", migrationFailed && Data(contentsOf: broken) == bytes
          && failedDB.stats().count == 0)

MainActor.assumeIsolated {
    let suite = "aurora-test-" + UUID().uuidString
    let board = NSPasteboard(name: .init(suite))
    let defaults = UserDefaults(suiteName: suite)!
    let support = directory.appendingPathComponent("capture-test")
    defer {
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: support)
    }
    let target = DispatchQueue(label: "test.clipboard.write-gate")
    let service = ClipboardService(pasteboard: board, defaults: defaults, supportDirectory: support, captureTarget: target)
    func waitFor(_ predicate: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 4)
        while !predicate(), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        precondition(predicate(), "timed out waiting for a FIFO clipboard commit")
    }
    service.setEnabled(false)
    board.clearContents()
    board.setString("paused copy", forType: .string)
    service.setEnabled(true)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.85))
    check("paused copy stays out of history after resume", service.historyCount == 0)
    board.clearContents()
    board.setString("new copy", forType: .string)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.85))
    check("first new copy after resume is captured", service.recentItems.first?.text == "new copy")
    service.setEnabled(false)

    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 16, bitsPerPixel: 32)!
    let png = bitmap.representation(using: .png, properties: [:])!
    service.setEnabled(true)
    check("start capture tests with empty history", service.clearAll())
    service.dedupe = false
    target.suspend()
    board.clearContents(); board.setData(png, forType: .png); service.poll()
    board.clearContents(); board.setString("middle", forType: .string); service.poll()
    board.clearContents(); board.setData(bitmap.tiffRepresentation!, forType: .tiff); service.poll()
    board.clearContents(); board.setString("latest", forType: .string); service.poll()
    check("no image write or overtaking text commit on main while worker is blocked", service.historyCount == 0)
    target.resume()
    waitFor { service.recentItems.first?.text == "latest" }
    let all = service.recentItems
    let pendingImage = all.first { $0.kind == .image }!
    let savedImage = try! Data(contentsOf: service.imageURL(for: pendingImage)!)
    check("TIFF-only capture becomes a readable PNG", savedImage.starts(with: [137, 80, 78, 71]) && NSBitmapImageRep(data: savedImage)?.pixelsWide == 4)
    let first = all.last!
    check("existing PNG bytes are preserved on disk", first.kind == .image && (try? Data(contentsOf: service.imageURL(for: first)!)) == png)
    check("mixed images and text preserve FIFO order", all.map(\.kind) == [.text, .image, .text, .image] && all[2].text == "middle")
    // When the encoder produces byte-identical PNGs, dedupe promotes the newer matching image.
    let digestMatch = all.first { $0.kind == .image && $0.digest == first.digest }!
    service.dedupe = true
    board.clearContents(); board.setData(png, forType: .png); service.poll()
    waitFor { service.recentItems.first?.copies == 2 }
    let names = try! FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("clips").path)
    check("PNG duplicate promotes the same record and discards the spare attachment", service.recentItems.first?.id == digestMatch.id && names.count == 2)

    target.suspend()
    board.clearContents(); board.setData(png, forType: .png); service.poll()
    let frontier = service.historyCount
    for n in 0..<7 {
        board.clearContents(); board.setString("queued-\(n)", forType: .string); service.poll()
    }
    target.resume()
    waitFor { service.recentItems.first?.text == "queued-6" }
    check("a burst behind a blocked image retains every observed copy", service.historyCount == frontier + 7)
    target.suspend()
    board.clearContents(); board.setData(bitmap.tiffRepresentation!, forType: .tiff); service.poll()
    // Allow the MainActor task to submit its attached work to the suspended queue.
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
    check("clear succeeds with unfinished capture", service.clearAll())
    board.clearContents(); board.setString("after clear", forType: .string); service.poll()
    target.resume()
    waitFor { service.recentItems.first?.text == "after clear" }
    let remaining = try! FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("clips").path)
    check("old work cannot resurrect a cleared image or leave an orphan", service.historyCount == 1 && remaining.isEmpty)

    board.clearContents(); board.setData(Data([1,2,3]), forType: .tiff); board.setString("fallback", forType: .string); service.poll()
    check("invalid TIFF falls back to text from the same copy", service.recentItems.first?.text == "fallback")
    board.clearContents(); board.setData(png, forType: .png); board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")); service.poll()
    service.ignoreNextCopy = true
    board.clearContents(); board.setData(png, forType: .png); service.poll()
    board.clearContents(); board.setString("sentinel", forType: .string); service.poll()
    waitFor { service.recentItems.first?.text == "sentinel" }
    check("confidential and ignored copies are excluded before creating attachment work", service.historyCount == 3 && service.recentItems.allSatisfy { $0.kind != .image })
    let rtf = Data(#"{\rtf1\ansi original rich text}"#.utf8)
    board.clearContents(); board.setData(rtf, forType: .rtf); board.setString("original rich text", forType: .string); service.poll()
    waitFor { service.recentItems.first?.kind == .rich }
    let rich = service.recentItems[0]
    check("rich-text fallback writes the original RTF bytes and plain text", service.rtfData(for: rich) == rtf && rich.text == "original rich text")
    service.togglePin(rich)
    target.suspend()
    board.clearContents(); board.setData(png, forType: .png); service.poll()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
    check("clear unpinned succeeds while attachment work is blocked", service.clearUnpinned())
    board.clearContents(); board.setString("after unpinned clear", forType: .string); service.poll()
    target.resume(); waitFor { service.recentItems.first?.text == "after unpinned clear" }
    check("clear unpinned keeps the pinned RTF, skips the older image, and admits later copies",
          service.historyCount == 2 && service.pinnedCount == 1 && service.rtfData(for: rich) == rtf)
    service.setEnabled(false)
}

try MainActor.assumeIsolated { try checkSearchPaging(in: directory) }
try MainActor.assumeIsolated { try checkRichCapture(in: directory) }

try checkParagraphHTML()
