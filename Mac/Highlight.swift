import AppKit

/// A thin outline drawn over the element being chosen.
final class Highlight {
    private var window: NSWindow?

    func show(_ axFrame: CGRect) {
        guard let screenH = NSScreen.screens.first?.frame.height else { return }
        let rect = NSRect(x: axFrame.minX, y: screenH - axFrame.maxY, width: axFrame.width, height: axFrame.height)
        if window == nil {
            let w = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false; w.backgroundColor = .clear; w.ignoresMouseEvents = true
            w.level = .screenSaver; w.hasShadow = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary]
            w.contentView = Outline()
            window = w
        }
        window?.setFrame(rect, display: true)
        window?.orderFrontRegardless()
    }

    func hide() { window?.orderOut(nil) }

    private final class Outline: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.systemYellow.setStroke()
            NSColor.systemYellow.withAlphaComponent(0.12).setFill()
            let p = NSBezierPath(rect: bounds.insetBy(dx: 2, dy: 2))
            p.lineWidth = 4
            p.fill(); p.stroke()
        }
    }
}
