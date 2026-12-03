import AppKit
import Combine

/// A confirmed Save owns its immutable snapshot and finishes even if the editor closes.
@MainActor
final class EditorPNGSaver: ObservableObject {
    @Published private(set) var isSaving = false
    private static let writes = DispatchQueue(label: "aurora.screenshot.png-save", qos: .userInitiated)
    private let queue: DispatchQueue

    init(queue: DispatchQueue? = nil) { self.queue = queue ?? Self.writes }

    @discardableResult
    func save(_ image: CGImage, to url: URL, completion: @escaping @MainActor (Result<Void, Error>) -> Void) -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        queue.async {
            let result = Result<Void, Error> {
                try autoreleasepool {
                    guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    try png.write(to: url, options: .atomic)
                }
            }
            DispatchQueue.main.async {
                self.isSaving = false
                completion(result)
            }
        }
        return true
    }
}
