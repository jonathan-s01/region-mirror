import AppKit
import ApplicationServices
import MirrorCore

struct RegionDescriptor: Codable, Identifiable {
    var id: String
    var name: String
    var bundleID: String
    var windowTitle: String
    var path: [AX.PathStep]
    var frame: CGRect
    var mode: RegionTracker.Mode
}

@MainActor
final class RegionTracker: ObservableObject, Identifiable {
    enum Mode: String, Codable, CaseIterable { case auto, ax, ocr
        var label: String { switch self { case .auto: "Automatic"; case .ax: "Accessibility only"; case .ocr: "Screen capture (OCR)" } }
    }

    let id: String
    @Published var name: String
    @Published private(set) var status: RegionStatus = .lost
    @Published var mode: Mode { didSet { emptyPolls = 0; detector.reset(); onChange?() } }
    @Published var paused = false { didSet { setStatus(paused ? .paused : (usingOCR ? .ocr : .tracking)) } }
    var descriptor: RegionDescriptor

    var onEvent: ((RegionTracker, ChangeDetector.Event) -> Void)?
    var onStatus: ((RegionTracker, RegionStatus) -> Void)?
    var onChange: (() -> Void)?

    private var element: AXUIElement?
    private var window: AXUIElement?
    private var observer: AXObserver?
    private var detector = ChangeDetector()
    private var emptyPolls = 0
    private var usingOCR = false
    private var ocrBusy = false
    private var lastOCR = Date.distantPast
    private var lastResolveTry = Date.distantPast
    private var debounce: DispatchWorkItem?

    init(descriptor: RegionDescriptor) {
        self.descriptor = descriptor
        id = descriptor.id; name = descriptor.name; mode = descriptor.mode
    }

    var stability: TimeInterval {
        get { detector.stability }
        set { detector.stability = newValue }
    }

    // MARK: attach

    func attach(element: AXUIElement, window: AXUIElement) {
        detach()
        self.element = element; self.window = window
        let pid = AX.pid(element)
        AX.enableTree(pid: pid)
        descriptor.frame = AX.frame(element) ?? descriptor.frame
        detector.reset()
        installObserver(pid: pid, element: element)
        usingOCR = false
        setStatus(paused ? .paused : .tracking)
    }

    func detach() {
        if let o = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
        }
        observer = nil; element = nil; window = nil
    }

    /// Finds the saved region again, for example after the app relaunched.
    private func tryResolve() {
        guard Date().timeIntervalSince(lastResolveTry) > 2 else { return }
        lastResolveTry = Date()
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: descriptor.bundleID).first else {
            setStatus(.lost); return
        }
        AX.enableTree(pid: app.processIdentifier)
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        let wins = (AX.attr(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let ordered = wins.sorted { a, b in
            (AX.string(a, kAXTitleAttribute) == descriptor.windowTitle ? 0 : 1) < (AX.string(b, kAXTitleAttribute) == descriptor.windowTitle ? 0 : 1)
        }
        for w in ordered {
            if let el = AX.resolve(descriptor.path, in: w), !AX.blocks(el).isEmpty {
                attach(element: el, window: w); return
            }
        }
        // Not found: say so rather than track the wrong thing.
        setStatus(.lost)
    }

    // MARK: observer

    private func installObserver(pid: pid_t, element: AXUIElement) {
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let t = Unmanaged<RegionTracker>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { t.scheduleSoon() } }
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXValueChangedNotification, kAXLayoutChangedNotification, kAXCreatedNotification,
                  kAXUIElementDestroyedNotification, kAXSelectedChildrenChangedNotification] {
            AXObserverAddNotification(obs, element, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    private func scheduleSoon() {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.poll() } }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: w)
    }

    // MARK: polling

    func poll() {
        if paused { return }
        guard let el = element else { tryResolve(); return }
        if AX.frame(el) == nil && AX.attr(el, kAXRoleAttribute) == nil {
            detach(); setStatus(.lost); return
        }
        let wantOCR = mode == .ocr || (mode == .auto && emptyPolls >= 8 && OCR.hasAccess() && UserDefaults.standard.object(forKey: "ocrEnabled") as? Bool ?? true)
        if wantOCR { pollOCR(el); return }
        usingOCR = false
        let blocks = AX.blocks(el)
        emptyPolls = blocks.isEmpty ? emptyPolls + 1 : 0
        if status != .tracking { setStatus(.tracking) }
        feed(blocks)
    }

    private func pollOCR(_ el: AXUIElement) {
        guard !ocrBusy, Date().timeIntervalSince(lastOCR) > 1.0 else { return }
        guard OCR.hasAccess() else {
            if mode == .ocr { setStatus(.lost) }
            return
        }
        guard let rect = AX.frame(el), let win = window, let wf = AX.frame(win) else { return }
        ocrBusy = true; lastOCR = Date()
        let pid = AX.pid(el)
        Task { [weak self] in
            let lines = await OCR.read(windowFrame: wf, pid: pid, rect: rect)
            await MainActor.run {
                guard let self else { return }
                self.ocrBusy = false
                guard let lines else { return }
                if !self.usingOCR { self.usingOCR = true; self.setStatus(.ocr) }
                self.feed(lines)
            }
        }
    }

    private func feed(_ blocks: [String]) {
        for e in detector.ingest(blocks) { onEvent?(self, e) }
        for e in detector.tick() { onEvent?(self, e) }
    }

    /// Sends the latest block again, if there is one.
    func resendLatest() {
        if let l = detector.latest { onEvent?(self, .init(kind: .final, messageID: l.messageID, text: l.text)) }
    }

    private func setStatus(_ s: RegionStatus) {
        guard s != status else { return }
        status = s
        onStatus?(self, s)
    }
}
