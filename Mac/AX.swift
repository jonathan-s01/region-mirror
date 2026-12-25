import AppKit
import ApplicationServices

enum AX {
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }
    static func string(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) as? String }
    static func role(_ el: AXUIElement) -> String { string(el, kAXRoleAttribute) ?? "" }
    static func children(_ el: AXUIElement) -> [AXUIElement] { (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    static func parent(_ el: AXUIElement) -> AXUIElement? {
        guard let p = attr(el, kAXParentAttribute) else { return nil }
        return (p as! AXUIElement)
    }
    static func pid(_ el: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(el, &p); return p }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let pv = attr(el, kAXPositionAttribute), let sv = attr(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    static func element(at point: CGPoint) -> AXUIElement? {
        var el: AXUIElement?
        let sys = AXUIElementCreateSystemWide()
        guard AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &el) == .success else { return nil }
        return el
    }

    static func focused() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        if let f = attr(sys, kAXFocusedUIElementAttribute) { return (f as! AXUIElement) }
        // Fall back to the frontmost app's focused element.
        if let app = NSWorkspace.shared.frontmostApplication {
            let a = AXUIElementCreateApplication(app.processIdentifier)
            if let f = attr(a, kAXFocusedUIElementAttribute) { return (f as! AXUIElement) }
        }
        return nil
    }

    static func window(of el: AXUIElement) -> AXUIElement? {
        guard let w = attr(el, kAXWindowAttribute) else { return nil }
        return (w as! AXUIElement)
    }

    /// Chromium and Electron only build their accessibility tree when asked.
    static func enableTree(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetMessagingTimeout(app, 1.0)
    }

    // MARK: text

    private static let skipRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXScrollBar", "AXToolbar", "AXImage",
        "AXMenu", "AXMenuBar", "AXSlider", "AXCheckBox", "AXRadioButton", "AXSplitter", "AXBusyIndicator",
    ]

    /// The text of an element as a list of blocks, one per paragraph or message line.
    static func blocks(_ el: AXUIElement, depth: Int = 0, budget: inout Int) -> [String] {
        guard depth < 40, budget > 0 else { return [] }
        budget -= 1
        let r = role(el)
        if skipRoles.contains(r) { return [] }
        if r == "AXStaticText" { return [textOf(el)].filter { !$0.isEmpty } }
        if r == "AXTextArea" || r == "AXTextField" {
            return (string(el, kAXValueAttribute) ?? "").split(separator: "\n").map(String.init)
        }
        let kids = children(el)
        if kids.isEmpty {
            let t = textOf(el)
            return t.isEmpty ? [] : [t]
        }
        if kids.allSatisfy({ isInline($0, depth: 0) }) {
            let joined = kids.map { inlineText($0) }.joined()
            return joined.isEmpty ? [] : [joined]
        }
        return kids.flatMap { blocks($0, depth: depth + 1, budget: &budget) }
    }

    static func blocks(_ el: AXUIElement) -> [String] {
        var budget = 6000
        return blocks(el, budget: &budget)
    }

    private static func textOf(_ el: AXUIElement) -> String {
        if let v = string(el, kAXValueAttribute), !v.isEmpty { return v }
        if let t = string(el, kAXTitleAttribute), !t.isEmpty { return t }
        if let d = string(el, kAXDescriptionAttribute), !d.isEmpty { return d }
        return ""
    }

    private static func isInline(_ el: AXUIElement, depth: Int) -> Bool {
        let r = role(el)
        if r == "AXStaticText" { return true }
        if r == "AXLink", depth < 3 { return children(el).allSatisfy { isInline($0, depth: depth + 1) } }
        return false
    }

    private static func inlineText(_ el: AXUIElement) -> String {
        if role(el) == "AXStaticText" { return textOf(el) }
        let k = children(el)
        if k.isEmpty { return textOf(el) }
        return k.map { inlineText($0) }.joined()
    }

    // MARK: descriptors

    struct PathStep: Codable, Equatable { var role: String; var index: Int; var identifier: String? }

    static func path(from window: AXUIElement, to el: AXUIElement) -> [PathStep]? {
        var steps: [PathStep] = []
        var cur = el
        var guardCount = 0
        while !CFEqual(cur, window) {
            guard guardCount < 80, let p = parent(cur) else { return nil }
            guardCount += 1
            let r = role(cur)
            let sibs = children(p)
            let same = sibs.filter { role($0) == r }
            guard let idx = same.firstIndex(where: { CFEqual($0, cur) }) else { return nil }
            steps.insert(PathStep(role: r, index: idx, identifier: string(cur, "AXIdentifier")), at: 0)
            cur = p
        }
        return steps
    }

    static func resolve(_ steps: [PathStep], in window: AXUIElement) -> AXUIElement? {
        var cur = window
        for s in steps {
            let same = children(cur).filter { role($0) == s.role }
            guard s.index < same.count else {
                // Try matching by identifier if the index shifted.
                if let id = s.identifier, let m = same.first(where: { string($0, "AXIdentifier") == id }) { cur = m; continue }
                return nil
            }
            if let id = s.identifier, string(same[s.index], "AXIdentifier") != id {
                // A different element now sits at this position. Better lost than wrong.
                guard let m = same.first(where: { string($0, "AXIdentifier") == id }) else { return nil }
                cur = m; continue
            }
            cur = same[s.index]
        }
        return cur
    }

    static func describe(_ el: AXUIElement) -> String {
        let r = (string(el, kAXRoleDescriptionAttribute) ?? role(el).replacingOccurrences(of: "AX", with: "")).lowercased()
        let b = blocks(el)
        let chars = b.reduce(0) { $0 + $1.count }
        let n = b.count
        return "\(r), \(n) \(n == 1 ? "block" : "blocks"), \(chars) characters"
    }
}
