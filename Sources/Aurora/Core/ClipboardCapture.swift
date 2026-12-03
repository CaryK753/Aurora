// The pasteboard stays on MainActor. Workers receive only owned, immutable data.
import AppKit
import CryptoKit
import ImageIO

struct ClipboardCapture: Sendable {
    enum Attachment: Sendable {
        case png(Data), tiff(Data), richText(ClipboardTextSnapshot)

        @MainActor static func image(from board: NSPasteboard) -> Self? {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            if let data = board.data(forType: .png),
               let src = CGImageSourceCreateWithData(data as CFData, options),
               CGImageSourceGetType(src) as String? == "public.png", CGImageSourceGetCount(src) > 0 {
                return .png(data)
            }
            if let data = board.data(forType: .tiff),
               let src = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(src) > 0 {
                return .tiff(data)
            }
            return nil
        }
    }

    var item: ClipItem
    var attachment: Attachment? = nil

    /// Called on the serial attachment queue. A failed image decode can fall back to the same copy's text.
    func prepare(imageDir: URL, rtfDir: URL) throws -> ClipItem? {
        guard let attachment else { return item }
        var result = item
        let bytes: Data
        switch attachment {
        case .richText(let snapshot):
            return try snapshot.prepareRichText(item: item, directory: rtfDir)
        case .png(let data):
            bytes = data // do not re-encode or strip metadata
        case .tiff(let data):
            guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { return nil }
            bytes = png
        }
        let name = item.id.uuidString + ".png"
        result.byteCount = bytes.count
        result.digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try bytes.write(to: imageDir.appendingPathComponent(name), options: .atomic)
        result.imageFile = name
        return result
    }
}

/// Snapshot representations and the ignore policy before the pasteboard changes ownership.
struct ClipboardTextSnapshot: Sendable {
    private var color: String?
    private var plain: String?
    private var rtf: Data?
    private var html: Data?
    private let ignoredPatterns: [String]

    @MainActor init?(from board: NSPasteboard, captureText: Bool, ignoring patterns: [String]) {
        ignoredPatterns = patterns
        if let colors = board.readObjects(forClasses: [NSColor.self]) as? [NSColor],
           let value = colors.first?.usingColorSpace(.sRGB) {
            color = value.hexString
            return
        }
        guard captureText else { return nil }
        plain = board.string(forType: .string)
        rtf = board.data(forType: .rtf)
        if rtf == nil { html = board.data(forType: .html) }
        if plain == nil && rtf == nil && html == nil { return nil }
    }

    @MainActor func capture(item seed: ClipItem) -> ClipboardCapture? {
        var item = seed
        if let color {
            item.kind = .color; item.colorHex = color; item.text = color
            return ClipboardCapture(item: item)
        }
        if rtf != nil || html != nil {
            return ClipboardCapture(item: item, attachment: .richText(self))
        }
        guard let text = plain.flatMap(acceptedText) else { return nil }
        return ClipboardCapture(item: textItem(item, text))
    }

    /// Runs in the same serial FIFO as image preparation. Never reread the pasteboard here.
    fileprivate func prepareRichText(item: ClipItem, directory: URL) throws -> ClipItem? {
        let preferred = plain.flatMap(acceptedText)
        if plain != nil, preferred == nil { return nil }
        let bytes = rtf ?? html.flatMap { ClipboardParagraphHTML.rtf($0) ?? ClipboardHTMLImport.rtf($0) }
        guard let text = preferred ?? bytes.flatMap({ NSAttributedString(rtf: $0, documentAttributes: nil)?.string })
            .flatMap(acceptedText) else { return nil }
        var result = textItem(item, text)
        // If import fails, the original plain representation is still a valid fallback.
        guard let bytes, !bytes.isEmpty else { return result }
        let name = item.id.uuidString + ".rtf"
        try bytes.write(to: directory.appendingPathComponent(name), options: .atomic)
        result.kind = .rich; result.rtfFile = name; result.byteCount += bytes.count
        return result
    }

    private func acceptedText(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for pattern in ignoredPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern), regex.firstMatch(in: text, range: range) != nil { return nil }
        }
        return text
    }

    private func textItem(_ seed: ClipItem, _ text: String) -> ClipItem {
        var item = seed
        item.text = text; item.byteCount = text.utf8.count
        item.kind = text.hasPrefix("http://") || text.hasPrefix("https://") ? .link : .text
        return item
    }
}

/// The AppKit HTML importer needs a main run loop. Use macOS's document converter on
/// its own process main thread, not Aurora's. No shell, document files or external resources.
private enum ClipboardHTMLImport {
    static func rtf(_ html: Data) -> Data? {
        guard !html.isEmpty else { return nil }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        process.arguments = ["-format", "html", "-convert", "rtf", "-stdin", "-stdout",
                             "-noload", "-nostore", "-strip"]
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { return nil }
        do { try process.run() } catch { return nil }
        // Drain stdout while feeding stdin: both can exceed a pipe's capacity.
        DispatchQueue.global(qos: .utility).async {
            defer { try? writer.close() }
            do { try writer.write(contentsOf: html) }
            catch { if process.isRunning { process.terminate() } }
        }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: timeout)
        defer { timeout.cancel(); try? reader.close() }
        let bytes = try? reader.readToEnd()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let bytes, !bytes.isEmpty else { return nil }
        return bytes
    }
}
