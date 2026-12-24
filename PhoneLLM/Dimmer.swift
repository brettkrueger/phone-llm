import SwiftUI

/// Blacks out the screen when nobody has touched it for a while, to keep the phone cooler. A tap brings it back.
@MainActor
final class Dimmer: ObservableObject {
    private static let delay = 60.0
    private static let key = "brightnessBeforeDimming"  // saved, so that it survives the app being closed while dimmed
    @Published private(set) var isDimmed = false
    var isHeld = false { didSet { wake() } }  // the model list is open
    private var timer: Timer?

    /// Call on every touch, and when the app comes to the front.
    func wake() {
        restore()
        timer?.invalidate()
        guard !isHeld else { return }
        timer = .scheduledTimer(withTimeInterval: Self.delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.dim() }
        }
    }

    /// Call when the app leaves the front: the brightness set here applies to the whole phone.
    func stop() {
        timer?.invalidate()
        restore()
    }

    private func dim() {
        guard !isDimmed, !isHeld else { return }
        UserDefaults.standard.set(Double(UIScreen.main.brightness), forKey: Self.key)
        UIScreen.main.brightness = 0
        isDimmed = true
    }

    private func restore() {
        if let brightness = UserDefaults.standard.object(forKey: Self.key) as? Double {
            UIScreen.main.brightness = brightness
            UserDefaults.standard.removeObject(forKey: Self.key)
        }
        isDimmed = false
    }
}
