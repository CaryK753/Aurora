import AppKit

@MainActor
func checkEditorPNGSaves() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("png-save-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let output = dir.appendingPathComponent("existing.png"), original = Data("prior contents".utf8)
    try original.write(to: output)
    let cg = CGContext(data: nil, width: 96, height: 48, bitsPerComponent: 8, bytesPerRow: 96 * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    cg.setFillColor(red: 0.3, green: 0.6, blue: 1, alpha: 0.7)
    cg.fill(CGRect(x: 5, y: 3, width: 28, height: 25))
    let snapshot = cg.makeImage()!
    func png(_ image: CGImage) -> Data { NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])! }
    let expected = png(snapshot)
    let gate = DispatchQueue(label: "test.png.gate")
    var owner: EditorPNGSaver? = EditorPNGSaver(queue: gate)
    var completions = 0
    gate.suspend()
    precondition(owner!.save(snapshot, to: output) { result in
        precondition(Thread.isMainThread && (try? result.get()) != nil)
        completions += 1
    })
    precondition(owner!.isSaving && !owner!.save(snapshot, to: output) { _ in preconditionFailure("duplicate save") })
    precondition(completions == 0 && (try? Data(contentsOf: output)) == original)
    print("PASS: an admitted PNG save returns before I/O, preserves the destination, and ignores a duplicate")
    cg.clear(CGRect(x: 0, y: 0, width: 96, height: 48))
    let edited = cg.makeImage()!
    precondition(png(edited) != expected)
    owner = nil // the view/window may disappear after the user has confirmed the destination
    gate.resume()
    waitUntil { completions == 1 }
    precondition((try? Data(contentsOf: output)) == expected)
    print("PASS: releasing the editor owner and changing the canvas cannot cancel or alter the confirmed PNG")

    let saver = EditorPNGSaver(queue: gate)
    var failed = false
    precondition(saver.save(snapshot, to: dir) { result in
        if case .failure = result { failed = true }
        precondition(Thread.isMainThread && !saver.isSaving)
    })
    waitUntil { failed }
    precondition((try? Data(contentsOf: output)) == expected)
    var retried = false
    precondition(saver.save(edited, to: output) { result in retried = (try? result.get()) != nil })
    waitUntil { retried }
    precondition(!saver.isSaving && (try? Data(contentsOf: output)) == png(edited))
    print("PASS: a failed PNG write reports failure, leaves prior contents intact, and enables retry")

    let other = EditorPNGSaver(queue: gate)
    var order = [Int]()
    gate.suspend()
    saver.save(snapshot, to: output) { result in precondition((try? result.get()) != nil); order.append(1) }
    other.save(edited, to: output) { result in precondition((try? result.get()) != nil); order.append(2) }
    gate.resume(); waitUntil { order.count == 2 }
    precondition(order == [1, 2] && (try? Data(contentsOf: output)) == png(edited))
    print("PASS: two editor saves on the serial writer complete in submission order")
}
