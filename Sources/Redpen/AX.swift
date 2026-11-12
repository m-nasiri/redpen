import AppKit
import ApplicationServices

// Thin helpers over the C Accessibility API. All ranges are UTF-16 offsets,
// all rectangles are AX screen coordinates (origin = top-left of the primary display).
extension AXUIElement {
    func raw(_ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, name as CFString, &v) == .success ? v : nil
    }

    func string(_ name: String) -> String? { raw(name) as? String }

    func element(_ name: String) -> AXUIElement? {
        guard let v = raw(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func value(_ name: String) -> AXValue? {
        guard let v = raw(name), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        return (v as! AXValue)
    }

    func range(_ name: String) -> NSRange? {
        guard let v = value(name) else { return nil }
        var r = CFRange()
        return AXValueGetValue(v, .cfRange, &r) ? NSRange(location: r.location, length: r.length) : nil
    }

    var frame: CGRect? {
        guard let p = value(kAXPositionAttribute), let s = value(kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &point)
        AXValueGetValue(s, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    func bounds(of range: NSRange) -> CGRect? {
        var r = CFRange(location: range.location, length: range.length)
        guard let arg = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
                self, kAXBoundsForRangeParameterizedAttribute as CFString, arg, &out) == .success,
              let o = out, CFGetTypeID(o) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(o as! AXValue, .cgRect, &rect) ? rect : nil
    }

    @discardableResult
    func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, name as CFString, value) == .success
    }

    func select(_ range: NSRange) -> Bool {
        var r = CFRange(location: range.location, length: range.length)
        guard let v = AXValueCreate(.cfRange, &r) else { return false }
        return set(kAXSelectedTextRangeAttribute, v)
    }
}

private var preparedApps = Set<pid_t>()

/// Debug aid: role and supported attributes of an element.
func describe(_ el: AXUIElement) -> String {
    var names: CFArray?
    var params: CFArray?
    AXUIElementCopyAttributeNames(el, &names)
    AXUIElementCopyParameterizedAttributeNames(el, &params)
    return "role=\(el.string(kAXRoleAttribute) ?? "?") subrole=\(el.string(kAXSubroleAttribute) ?? "-")"
        + " title=\(el.string(kAXTitleAttribute) ?? "-") description=\(el.string(kAXDescriptionAttribute) ?? "-")"
        + " attrs=\(names as? [String] ?? []) params=\(params as? [String] ?? [])"
}

extension AXUIElement {
    var children: [AXUIElement] { raw(kAXChildrenAttribute) as? [AXUIElement] ?? [] }
}

/// Debug aid: the subtree of an element, with text lengths (never the text itself).
func dumpTree(_ el: AXUIElement, depth: Int = 0) -> String {
    let length = el.string(kAXValueAttribute).map { ($0 as NSString).length } ?? -1
    let probe = el.bounds(of: NSRange(location: 0, length: max(0, min(3, length))))
    var s = String(repeating: "  ", count: depth)
        + "\(el.string(kAXRoleAttribute) ?? "?") len=\(length) frame=\(el.frame.map { "\($0)" } ?? "nil") bounds0=\(probe.map { "\($0)" } ?? "nil")\n"
    if depth < 5 { for child in el.children { s += dumpTree(child, depth: depth + 1) } }
    return s
}

/// One AXStaticText node inside a text field, and where its text sits in the field's text.
struct Segment {
    let element: AXUIElement
    let range: NSRange
}

/// Chromium-based apps (Slack, Chrome, VS Code) return an empty rectangle for position queries
/// on the text field itself. They answer only on the AXStaticText nodes below it, with offsets
/// local to each node. This maps the field's text onto those nodes.
func textSegments(of root: AXUIElement, text: String) -> [Segment] {
    var leaves: [AXUIElement] = []
    func walk(_ el: AXUIElement, _ depth: Int) {
        for child in el.children {
            if child.string(kAXRoleAttribute) == kAXStaticTextRole {
                leaves.append(child)
            } else if depth < 6 {
                walk(child, depth + 1)
            }
        }
    }
    walk(root, 0)
    // The field's text is the node texts in order, with separators between them (newlines between
    // paragraphs, U+FFFC for embedded objects). Searching forward handles any separator.
    let ns = text as NSString
    var cursor = 0
    var out: [Segment] = []
    for leaf in leaves {
        guard let value = leaf.string(kAXValueAttribute), !value.isEmpty, cursor < ns.length else { continue }
        let r = ns.range(of: value, range: NSRange(location: cursor, length: ns.length - cursor))
        guard r.location != NSNotFound else { continue }
        out.append(Segment(element: leaf, range: r))
        cursor = NSMaxRange(r)
    }
    return out
}

/// Apps without live checking. In a terminal, the text is commands and output, not prose, and
/// it cannot be edited in place. VS Code shows its editor text to accessibility clients only in
/// screen reader mode, which changes how the editor behaves, so Redpen does not switch that on.
/// In these apps the keyboard shortcuts work on the selected text instead.
let selectionOnlyApps: Set<String> = [
    "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
    "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
    "com.todesktop.230313mzl4w4u92",  // Cursor
]

/// Terminals that expose their screen text and the cursor position. Here Redpen checks live,
/// but only the typing box of a chat tool (see `terminalInputRange`), and it applies fixes
/// with keystrokes, because a terminal's text cannot be edited in place.
let terminalApps: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2"]

/// Apps that build the accessibility tree of their web content only for assistive clients:
/// Chromium browsers, and the WebKit apps Safari and Mail (the message editor is a web view).
private let webContentApps: Set<String> = [
    "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
    "com.apple.Safari", "com.apple.mail",
]

/// The element that has keyboard focus in the frontmost app, or nil.
func focusedElement() -> AXUIElement? {
    guard let app = NSWorkspace.shared.frontmostApplication,
          app.processIdentifier != getpid() else { return nil }
    let pid = app.processIdentifier
    let appElement = AXUIElementCreateApplication(pid)
    if preparedApps.insert(pid).inserted {
        // A hung target app must not freeze us: AX calls are synchronous IPC.
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        // Electron apps (Slack, VS Code) expose their accessibility tree only after this.
        appElement.set("AXManualAccessibility", kCFBooleanTrue)
        // These apps need this flag instead. It is the flag VoiceOver sets, and it can change
        // window animations in some window managers, so it is limited to the apps that need it.
        if webContentApps.contains(app.bundleIdentifier ?? "") {
            appElement.set("AXEnhancedUserInterface", kCFBooleanTrue)
        }
    }
    return appElement.element(kAXFocusedUIElementAttribute)
}

/// True for editable text fields. Password fields are never accepted.
func isEditableText(_ el: AXUIElement) -> Bool {
    let role = el.string(kAXRoleAttribute)
    return (role == kAXTextAreaRole || role == kAXTextFieldRole)
        && el.string(kAXSubroleAttribute) != kAXSecureTextFieldSubrole
}

/// AX coordinates have a top-left origin; AppKit has a bottom-left origin.
func toAppKit(_ r: CGRect) -> CGRect {
    let h = NSScreen.screens.first?.frame.height ?? 0
    return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
}

/// Fallback for editors that ignore AX writes: replace the current selection with Cmd+V.
func paste(_ s: String) {
    let pb = NSPasteboard.general
    // ponytail: restores plain text only. Save and restore all pasteboard items
    // if losing a copied image or rich text becomes a problem.
    let saved = pb.string(forType: .string)
    pb.clearContents()
    pb.setString(s, forType: .string)
    press(9)  // Cmd+V
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        pb.clearContents()
        if let saved { pb.setString(saved, forType: .string) }
    }
}

/// Sends a key to the frontmost app, with Cmd by default. Key codes: 0 = A, 9 = V, 51 = Delete.
func press(_ key: CGKeyCode, flags: CGEventFlags = .maskCommand) {
    let source = CGEventSource(stateID: .combinedSessionState)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }
}
