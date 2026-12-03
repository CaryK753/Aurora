// A fast path for passive, balanced paragraphs and basic inline styles. On anything
// outside that grammar the caller converts the *original* HTML with offline textutil.
import AppKit

enum ClipboardParagraphHTML {
    // Do not speculatively parse large documents twice.
    static let maximumBytes = 128 * 1024
    // Only these declarations/comments and named entities have identical meaning in
    // this HTML subset and XML. In particular, never give a user-supplied DTD to XMLParser.
    private static let unsupported = try! NSRegularExpression(pattern: [
        #"<!(?!(?i:doctype html)>|--(?:StartFragment|EndFragment)-->)|<\?"#,
        #"<(?!(?i:br|meta)\b)[^<>]*/>"#, // e.g. HTML treats <b/> as an opening tag, not an empty one
        #"&(?!(?:amp|lt|gt|quot|apos|nbsp);)"#
    ].joined(separator: "|"))
    private static let doctype = try! NSRegularExpression(pattern: #"(?i)<!doctype html>"#)
    private static let charset = try! NSRegularExpression(pattern:
        #"(?i)<meta[ \t\r\n]+charset[ \t\r\n]*=[ \t\r\n]*(?:"utf-8"|'utf-8'|utf-8)[ \t\r\n]*/?>"#)
    private static let lineBreak = try! NSRegularExpression(pattern: #"(?i)<br[ \t\r\n]*/?>"#)

    static func rtf(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maximumBytes, !data.contains(0),
              var source = String(data: data, encoding: .utf8) else { return nil }
        func range() -> NSRange { NSRange(source.startIndex..., in: source) }
        guard unsupported.firstMatch(in: source, range: range()) == nil else { return nil }
        // Normalize only the supported HTML void elements and nbsp to XML spellings.
        // Explicit UTF-8 or pure ASCII only: otherwise let the native importer sniff the encoding.
        if charset.firstMatch(in: source, range: range()) != nil {
            source = charset.stringByReplacingMatches(in: source, range: range(), withTemplate: "<meta charset=\"utf-8\"/>")
        } else if !data.allSatisfy({ $0 < 128 }) { return nil }
        source = doctype.stringByReplacingMatches(in: source, range: range(), withTemplate: "")
        source = lineBreak.stringByReplacingMatches(in: source, range: range(), withTemplate: "<br/>")
        source = source.replacingOccurrences(of: "&nbsp;", with: "&#160;")
        let parser = XMLParser(data: Data(("<clips>" + source + "</clips>").utf8))
        guard let sink = Paragraphs(fontSize: 12) else { return nil }
        parser.shouldResolveExternalEntities = false; parser.externalEntityResolvingPolicy = .never
        parser.delegate = sink
        guard parser.parse(), sink.valid, sink.output.length > 0 else { return nil }
        return sink.output.rtf(from: NSRange(location: 0, length: sink.output.length),
                               documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    private struct Style: OptionSet {
        let rawValue: Int
        static let bold = Self(rawValue: 1), italic = Self(rawValue: 2)
        static let underline = Self(rawValue: 4), strike = Self(rawValue: 8)
    }
    private final class Paragraphs: NSObject, XMLParserDelegate {
        let output = NSMutableAttributedString(string: "")
        var valid = true
        private var stack: [(name: String, inline: Bool, style: Style)] = []
        private var skipSpace = true
        private let fonts: [NSFont]
        private let ink = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        private let paragraph: NSParagraphStyle
        private var attributes: [Int: [NSAttributedString.Key: Any]] = [:]

        init?(fontSize: CGFloat) {
            // textutil's unstyled HTML uses 12 pt Times and a 1em paragraph margin.
            fonts = ["Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic"].compactMap { NSFont(name: $0, size: fontSize) }
            guard fonts.count == 4 else { return nil }
            let p = NSMutableParagraphStyle(); p.paragraphSpacing = fontSize
            p.baseWritingDirection = .leftToRight; p.defaultTabInterval = 36; p.tabStops = []
            paragraph = p
            super.init()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes attrs: [String: String] = [:]) {
            let name = elementName.lowercased(), parent = stack.last
            guard stack.count < 48, attrs.isEmpty || (name == "meta" && attrs == ["charset": "utf-8"]) else {
                return reject(parser)
            }
            var style = parent?.style ?? [], inline = false
            switch (parent?.name, name) {
            case (nil, "clips"), ("clips", "html"), ("html", "head"), ("html", "body"), ("head", "meta"), ("clips", "meta"): break
            case ("clips", "p"), ("body", "p"): inline = true; skipSpace = true
            default:
                guard parent?.inline == true else { return reject(parser) }
                inline = true
                switch name {
                case "b", "strong": style.insert(.bold)
                case "i", "em": style.insert(.italic)
                case "u": style.insert(.underline)
                case "s", "strike": style.insert(.strike)
                case "span": break
                case "br":
                    // The break inherits the font, but textutil does not decorate the separator.
                    append("\u{2028}", style.subtracting([.underline, .strike]))
                    skipSpace = true; inline = false
                default: return reject(parser)
                }
            }
            stack.append((name, inline, style))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if stack.popLast()?.name == "p" { append("\n", []) }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let frame = stack.last, frame.inline else {
                if !string.utf8.allSatisfy(Self.isSpace) { reject(parser) }
                return
            }
            // Collapse only HTML whitespace, across text/inline element boundaries.
            var text: [UInt8] = []; text.reserveCapacity(string.utf8.count)
            for b in string.utf8 {
                if Self.isSpace(b) {
                    if !skipSpace { text.append(32) }
                    skipSpace = true
                } else { text.append(b); skipSpace = false }
            }
            if !text.isEmpty { append(String(decoding: text, as: UTF8.self), frame.style) }
        }
        private static func isSpace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 12 || b == 13 }
        func parser(_ parser: XMLParser, parseErrorOccurred error: Error) { valid = false }
        private func reject(_ parser: XMLParser) { valid = false; parser.abortParsing() }

        private func append(_ text: String, _ style: Style) {
            if attributes[style.rawValue] == nil {
                var a: [NSAttributedString.Key: Any] = [.font: fonts[style.rawValue & 3],
                    .foregroundColor: ink, .strokeColor: ink, .strokeWidth: 0, .kern: 0, .paragraphStyle: paragraph]
                if style.contains(.underline) { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if style.contains(.strike) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                attributes[style.rawValue] = a
            }
            output.append(NSAttributedString(string: text, attributes: attributes[style.rawValue]))
        }
    }
}
