import AppKit

func checkParagraphHTML() throws {
    // Use the original converter as a rendering oracle, not a partial plain-text oracle.
    // These inputs/outputs are deliberately smaller than either pipe's capacity.
    func system(_ data: Data) throws -> NSAttributedString {
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        p.arguments = ["-format", "html", "-convert", "rtf", "-stdin", "-stdout", "-noload", "-nostore", "-strip"]
        p.standardInput = input; p.standardOutput = output
        try p.run(); try input.fileHandleForWriting.write(contentsOf: data); try input.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); precondition(p.terminationStatus == 0)
        return NSAttributedString(rtf: bytes, documentAttributes: nil)!
    }
    let cases = [
        "<p>  nested <b>bold<em> + italic</em></b> <u>underline<br>line</u> <s>strike<br>two</s> </p><p>next</p>",
        "<p><span>\t a \n </span> <strong> b </strong> c<br>   d <BR/>e</p><p></p>",
        "<meta charset=utf-8><p>片段 <strong>nested <i>样式</i></strong></p>",
        "<!DOCTYPE html><HTML><head><meta charset='UTF-8'></head><body><!--StartFragment--><p>👩🏽‍💻 汉字 עברית {} \\ &amp; &lt; &gt; &quot; &apos; &nbsp;</p><!--EndFragment--></body></HTML>"
    ]
    for (i, html) in cases.enumerated() {
        let data = Data(html.utf8), reference = try system(data)
        let fast = ClipboardParagraphHTML.rtf(data).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) }
        check("fast paragraphs match system text, font runs, decorations and paragraph attributes (\(i + 1))",
              fast?.isEqual(to: reference) == true)
    }
    let rejected = ["<p>ok</p><p style='color:red'>red</p>", "<p><a href='https://example.invalid'>link</a></p>",
        "<p class='a'>css</p>", "<table><tr><td>cell</td></tr></table>", "<p>x &copy;</p>", "<p><b/>x</p>",
        "<p><b>broken</p>", "<pre>  code  </pre>", "<p dir='rtl'>rtl</p>", "<p>无编码</p>",
        "<!doctype html SYSTEM 'fixture'><p>dtd</p>", "<p>before</p>loose text",
        "<p>" + String(repeating: "<b>", count: 49) + "deep" + String(repeating: "</b>", count: 49) + "</p>"]
    check("unsupported style, markup, encoding, entities or nesting declines the whole fast path",
          rejected.allSatisfy { ClipboardParagraphHTML.rtf(Data($0.utf8)) == nil }
          && ClipboardParagraphHTML.rtf(Data([0xff, 0xfe, 0x00])) == nil
          && ClipboardParagraphHTML.rtf(Data(repeating: 65, count: ClipboardParagraphHTML.maximumBytes + 1)) == nil)

    let medium = "<html><head><meta charset=utf-8></head><body>" +
        (0..<250).map { "<p><b>段\($0)</b> <i>copy</i> \($0)</p>" }.joined() + "</body></html>"
    let decoded = ClipboardParagraphHTML.rtf(Data(medium.utf8)).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) }
    check("250 distinct paragraphs complete on the fast path with the full body",
          decoded?.string == (0..<250).map { "段\($0) copy \($0)\n" }.joined())
}
