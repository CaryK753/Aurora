import UserNotifications

func T(_ text: String) -> String { text }

@MainActor
final class NotificationService {
    static let shared = NotificationService()
    var status: UNAuthorizationStatus = .notDetermined
    func refresh() {}
    func request() async -> Bool { false }
}

import CoreGraphics
struct DeviceFrame: Sendable { let id: String }
enum ScreenshotService {
    static func compose(image: CGImage, frame: DeviceFrame) -> CGImage? { image }
}
