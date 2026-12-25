import AppKit
import ScreenCaptureKit
import Vision

enum OCR {
    static func hasAccess() -> Bool { CGPreflightScreenCaptureAccess() }
    static func requestAccess() { CGRequestScreenCaptureAccess() }

    /// Captures the window (even if covered) and reads the text inside `rect` (screen coordinates).
    static func read(windowFrame: CGRect, pid: pid_t, rect: CGRect) async -> [String]? {
        guard hasAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
            guard let win = candidates.min(by: { dist($0.frame, windowFrame) < dist($1.frame, windowFrame) }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: win)
            // The filter knows the display's scale. NSScreen uses flipped coordinates, which picks the wrong screen.
            let scale = CGFloat(filter.pointPixelScale)
            let cfg = SCStreamConfiguration()
            cfg.width = Int(win.frame.width * scale)
            cfg.height = Int(win.frame.height * scale)
            cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                 configuration: cfg)
            let local = CGRect(x: (rect.minX - win.frame.minX) * scale, y: (rect.minY - win.frame.minY) * scale,
                               width: rect.width * scale, height: rect.height * scale)
                .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            guard !local.isEmpty, let crop = img.cropping(to: local) else { return nil }
            return try recognise(crop)
        } catch { return nil }
    }

    private static func dist(_ a: CGRect, _ b: CGRect) -> CGFloat {
        abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    static func recognise(_ image: CGImage) throws -> [String] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([req])
        let obs = (req.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        // Merge lines that sit close together into paragraphs, so wrapped text is one block.
        var out: [String] = []
        var lastBottom: CGFloat?
        var lastHeight: CGFloat = 0
        for o in obs {
            guard let t = o.topCandidates(1).first?.string else { continue }
            let box = o.boundingBox
            if let lb = lastBottom, lb - box.maxY < lastHeight * 0.6, !out.isEmpty {
                out[out.count - 1] += " " + t
            } else { out.append(t) }
            lastBottom = box.minY; lastHeight = box.height
        }
        return out
    }
}
