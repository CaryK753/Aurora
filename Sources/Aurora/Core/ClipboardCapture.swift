// The pasteboard stays on MainActor. Workers receive only owned, immutable data.
import AppKit
import CryptoKit
import ImageIO

struct ClipboardCapture: Sendable {
    enum Attachment: Sendable {
        case png(Data), tiff(Data), rtf(Data)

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
        case .rtf(let data):
            let name = item.id.uuidString + ".rtf"
            try data.write(to: rtfDir.appendingPathComponent(name), options: .atomic)
            result.rtfFile = name
            return result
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

/// Capture alternate representations while the pasteboard generation is valid. In particular,
/// don't import HTML on the main thread unless we actually need the TIFF's fallback.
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
        var rich = rtf
        if rich == nil, let html, let a = NSAttributedString(html: html, documentAttributes: nil), a.length > 0 {
            rich = a.rtf(from: NSRange(location: 0, length: a.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        }
        let text = (plain ?? rich.flatMap { NSAttributedString(rtf: $0, documentAttributes: nil)?.string } ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for pattern in ignoredPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern), regex.firstMatch(in: text, range: range) != nil { return nil }
        }
        item.text = text; item.byteCount = text.utf8.count
        if let rich, !rich.isEmpty {
            item.kind = .rich; item.byteCount += rich.count
            return ClipboardCapture(item: item, attachment: .rtf(rich))
        }
        item.kind = text.hasPrefix("http://") || text.hasPrefix("https://") ? .link : .text
        return ClipboardCapture(item: item)
    }
}
