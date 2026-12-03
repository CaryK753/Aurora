// Opt-in, end-to-end latency probe. No general pasteboard or real history is touched.
import AppKit

private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

private enum Format: String, CaseIterable {
    case html, htmlAndPlain, styledHTML, rtf, plain
}

private struct Sample: Encodable {
    let format: String, paragraphs: Int, round: Int
    let pollMS: Double, mainCallbackMS: Double, committedMS: Double, maxMainGapMS: Double
}

@MainActor private final class Probe {
    let board = NSPasteboard.withUniqueName()
    let service: ClipboardService, reader: ClipboardHistoryStore
    private var ticks: [Double] = []
    private var timer: Timer?

    init(home: URL) throws {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set(false, forKey: "clipboard.enabled")
        service = ClipboardService(pasteboard: board, defaults: prefs, supportDirectory: home)
        reader = try ClipboardHistoryStore(url: home.appendingPathComponent("clipboard.sqlite3"), readOnly: true)
        service.dedupe = false; service.setEnabled(true)
        let t = Timer(timeInterval: 0.008, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.ticks.append(now()) }
        }
        RunLoop.main.add(t, forMode: .common); timer = t
    }

    func stop() { timer?.invalidate(); service.setEnabled(false); board.releaseGlobally() }

    func capture(_ format: Format, count: Int, round: Int) async throws -> Sample {
        // Fixed-length, distinct content for every copy; fixture construction is outside the measurement.
        let token = String(format: "S%04d", (round + 1) * 10 + Format.allCases.firstIndex(of: format)!)
        let ids = (0..<count).map { String(format: "QA%04d", $0) }
        let suffix = "核查内容 42. \(token) Review the clipboard entry."
        let body = ids.map { "\($0) Project note: " + suffix }.joined(separator: "\n")
        let independentPlain = format == .htmlAndPlain ? "plain: " + body : body
        var original: Data?
        board.clearContents()
        switch format {
        case .html, .htmlAndPlain, .styledHTML:
            let rich = ids.map { "<p><b>\($0)</b> <i>Project note:</i> " + suffix + "</p>" }.joined()
            let markup = format == .styledHTML ? "<div style='color:#006699'>" + rich + "</div>" : rich
            let html = "<html><head><meta charset=\"utf-8\"></head><body>" + markup + "</body></html>"
            precondition(board.setData(Data(html.utf8), forType: .html))
            if format == .htmlAndPlain { precondition(board.setString(independentPlain, forType: .string)) }
        case .rtf:
            let value = NSAttributedString(string: body)
            original = value.rtf(from: NSRange(location: 0, length: value.length), documentAttributes: [:])!
            precondition(board.setData(original!, forType: .rtf))
        case .plain: precondition(board.setString(body, forType: .string))
        }

        let revision = service.historyRevision
        ticks.removeAll(keepingCapacity: true)
        let start = now(), callback = Task { @MainActor in now() }
        service.poll()
        let returned = now(), callbackAt = await callback.value
        while service.historyRevision == revision && now() - start < 10_000 {
            try await Task.sleep(for: .milliseconds(1))
        }
        let committed = now(), times = [start] + ticks.filter { $0 < committed } + [committed]
        // Reopen the committed row via a separate SQLite connection, then decode the attachment.
        // An early acknowledgement, partial RTF or cached previous copy must fail this probe.
        precondition(service.historyRevision > revision && !service.storageFailed)
        let row = try reader.item(id: service.recentItems.first!.id)!
        precondition(row.text == independentPlain && row.kind == (format == .plain ? .text : .rich))
        if format != .plain {
            let bytes = service.rtfData(for: row)!
            precondition(row.byteCount == row.text.utf8.count + bytes.count)
            let decoded = NSAttributedString(rtf: bytes, documentAttributes: nil)!
            precondition(decoded.string.trimmingCharacters(in: .newlines) == body)
            if let original { precondition(bytes == original) }
            else {
                let font = decoded.attribute(.font, at: 0, effectiveRange: nil) as! NSFont
                precondition(font.fontDescriptor.symbolicTraits.contains(.bold))
            }
        }
        return Sample(format: format.rawValue, paragraphs: count, round: round,
                      pollMS: returned - start, mainCallbackMS: callbackAt - start, committedMS: committed - start,
                      maxMainGapMS: zip(times, times.dropFirst()).map { $1 - $0 }.max()!)
    }
}

@main private struct Benchmark {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard args.count == 3, let rounds = Int(args[1]), (1...100).contains(rounds) else { exit(64) }
        let home = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
        guard home == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() else { exit(65) }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        DispatchQueue.main.async { Task { @MainActor in
            do {
                let probe = try Probe(home: home); defer { probe.stop() }
                try await Task.sleep(for: .milliseconds(30))
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                func emit(_ sample: Sample) throws {
                    print(String(decoding: try encoder.encode(sample), as: UTF8.self)); fflush(stdout)
                }
                try await emit(probe.capture(.html, count: 20, round: -1)) // cold, reported separately
                let formats = Format.allCases
                for round in 0...rounds {
                    for i in formats.indices {
                        let sample = try await probe.capture(formats[(i + round) % formats.count], count: 250, round: round)
                        if round != 0 { try emit(sample) } // omit one warm-up per format
                    }
                }
            } catch { fputs("rich capture benchmark: \(error)\n", stderr); exit(1) }
            exit(0)
        } }
        app.run()
    }
}
