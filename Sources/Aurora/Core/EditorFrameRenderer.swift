// Only immutable pixels and frame metadata leave the editor's main actor.
import CoreGraphics
import Foundation

@MainActor
final class EditorFrameRenderer {
    private struct Input: Sendable {
        let image: CGImage
        let frame: DeviceFrame
    }
    private let worker: BackgroundSnapshot<Input, CGImage?>
    private var generation: UInt64 = 0

    init(compose: @escaping @Sendable (CGImage, DeviceFrame) -> CGImage? = { ScreenshotService.compose(image: $0, frame: $1) }) {
        worker = BackgroundSnapshot(label: "aurora.screenshot.frame") { input in
            autoreleasepool { compose(input.image, input.frame) }
        }
    }

    func invalidate() {
        generation &+= 1
        worker.discardPending()
    }

    func begin() -> UInt64 { invalidate(); return generation }
    func isCurrent(_ ticket: UInt64) -> Bool { ticket == generation }

    func submit(_ image: CGImage, frame: DeviceFrame, ticket: UInt64, publish: @escaping @MainActor (CGImage) -> Void) {
        guard isCurrent(ticket) else { return }
        worker.requestLatest(Input(image: image, frame: frame)) { [weak self] result in
            if self?.isCurrent(ticket) == true, let result { publish(result) }
        }
    }
}
