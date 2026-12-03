import AppKit

@MainActor
func checkRichCapture(in directory: URL) throws {
    let suite = "clipboard.rich." + UUID().uuidString
    let board = NSPasteboard.withUniqueName(), prefs = UserDefaults(suiteName: suite)!
    let dir = directory.appendingPathComponent("rich-test")
    prefs.set(false, forKey: "clipboard.enabled")
    let gate = DispatchQueue(label: "test.clipboard.rich-gate")
    let service = ClipboardService(pasteboard: board, defaults: prefs, supportDirectory: dir, captureTarget: gate)
    service.dedupe = false; service.setEnabled(true)
    defer {
        service.setEnabled(false); board.releaseGlobally()
        prefs.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
    func html(_ body: String) -> Data {
        Data(("<html><head><meta charset=\"utf-8\"></head><body>" + body + "</body></html>").utf8)
    }
    func copy(_ bytes: Data?, plain: String? = nil, rtf: Data? = nil, concealed: Bool = false) {
        board.clearContents()
        if let plain { board.setString(plain, forType: .string) }
        if let bytes { board.setData(bytes, forType: .html) }
        if let rtf { board.setData(rtf, forType: .rtf) }
        if concealed { board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) }
        service.poll()
    }
    func wait(_ condition: () -> Bool) {
        let end = ContinuousClock.now.advanced(by: .seconds(20))
        while !condition(), ContinuousClock.now < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
        precondition(condition() && !service.storageFailed, "rich capture FIFO did not finish")
    }
    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("clips-rtf").path) }
    let body = html("<p><b>加粗</b> <i>Italic</i> <a href='https://example.invalid/'>Link</a></p>")
    gate.suspend()
    copy(body); copy(body, plain: "  独立纯文本  "); copy(nil, plain: "barrier")
    check("rich imports and subsequent plain copies stay behind one writer", service.historyCount == 0)
    gate.resume(); wait { service.recentItems.first?.text == "barrier" }
    let rows = service.recentItems
    check("HTML-only and dual representations preserve FIFO and prefer the supplied plain text",
          rows.map(\.kind) == [.text, .rich, .rich] && rows[1].text == "独立纯文本" && rows[2].text.contains("加粗"))
    let bytes = service.rtfData(for: rows[2])!
    let a = NSAttributedString(rtf: bytes, documentAttributes: nil)!
    let plain = a.string as NSString
    func trait(_ word: String, _ flag: NSFontTraitMask) -> Bool {
        let pos = plain.range(of: word).location
        guard pos != NSNotFound, let font = a.attribute(.font, at: pos, effectiveRange: nil) as? NSFont else { return false }
        return NSFontManager.shared.traits(of: font).contains(flag)
    }
    let link = plain.range(of: "Link").location
    check("HTML becomes readable RTF with Unicode, bold, italic and links",
          trait("加粗", .boldFontMask) && trait("Italic", .italicFontMask)
          && link != NSNotFound && a.attribute(.link, at: link, effectiveRange: nil) != nil)
    check("copying a converted item restores RTF plus its plain representation",
          service.copy(rows[2]) && board.data(forType: .rtf) == bytes && board.string(forType: .string) == rows[2].text)
    let original = Data(#"{\rtf1\ansi given \b RTF\b0 .}"#.utf8)
    copy(body, rtf: original); wait { service.recentItems.first?.text == "given RTF." }
    check("existing RTF wins over HTML and is saved byte-for-byte without a plain flavor",
          service.rtfData(for: service.recentItems[0]) == original)

    let beforeMixed = service.historyCount
    gate.suspend()
    copy(html("<p><strong>fast</strong> <em>paragraph</em></p>"))
    copy(html("<p>before</p><p style='color:#ff0000'>red <a href='https://example.invalid/style'>link</a></p>"))
    copy(nil, plain: "mixed barrier")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    check("both paragraph and complex conversions wait for the attachment queue", service.historyCount == beforeMixed)
    gate.resume(); wait { service.recentItems.first?.text == "mixed barrier" }
    let mixed = service.recentItems
    let styled = NSAttributedString(rtf: service.rtfData(for: mixed[1])!, documentAttributes: nil)!
    let red = (styled.string as NSString).range(of: "red").location
    let url = (styled.string as NSString).range(of: "link").location
    let ink = (styled.attribute(.foregroundColor, at: red, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB)
    check("mixed fast/native/plain FIFO keeps the entire styled document, not just its supported prefix",
          mixed[2].text == "fast paragraph" && mixed[1].text == "before\nred link"
          && (ink?.redComponent ?? 0) > 0.98 && (ink?.greenComponent ?? 1) < 0.02
          && styled.attribute(.link, at: url, effectiveRange: nil) != nil)

    let startCount = service.historyCount, startFiles = try files().count
    gate.suspend()
    check("test ignore rule applies", service.addIgnorePattern("do-not-record"))
    copy(html("<b>do-not-record</b>")); copy(body, plain: "do-not-record")
    copy(body, concealed: true)
    service.ignoreNextCopy = true; copy(body)
    service.removeIgnorePattern("do-not-record")
    copy(Data(), plain: "https://example.invalid/fallback"); copy(Data()); copy(nil, plain: "after ignored")
    gate.resume(); wait { service.recentItems.first?.text == "after ignored" }
    try check("snapshot rules, confidential copies and ignore-next leave no hidden RTF or history",
              service.historyCount == startCount + 2 && files().count == startFiles)
    check("failed HTML import keeps a valid plain/link fallback and skips empty content",
          service.recentItems[1].kind == .link && service.recentItems[1].rtfFile == nil)

    gate.suspend()
    copy(body); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    check("clear succeeds with a pending rich conversion", service.clearAll())
    copy(nil, plain: "after clear"); gate.resume(); wait { service.recentItems.first?.text == "after clear" }
    try check("old rich jobs cannot resurrect cleared rows or leave attachments", service.historyCount == 1 && files().isEmpty)
    let large = html(String(repeating: "<p><b>正文：large pipe</b><i> and styles</i></p>", count: 4096) + "<p>large-end</p>")
    copy(large)
    wait { service.recentItems.first?.text.hasSuffix("large-end") == true }
    let largeBytes = service.rtfData(for: service.recentItems[0])!
    check("conversion drains large input and output without truncation",
          large.count > 128 * 1024 && largeBytes.count > 64 * 1024
          && NSAttributedString(rtf: largeBytes, documentAttributes: nil)?.string.contains("large-end") == true)
}
