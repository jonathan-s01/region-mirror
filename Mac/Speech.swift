import AppKit
import AVFoundation

enum Speech {
    private static let synth = AVSpeechSynthesizer()

    static func say(_ text: String) {
        if NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        } else {
            synth.stopSpeaking(at: .immediate)
            synth.speak(AVSpeechUtterance(string: text))
        }
    }
}
