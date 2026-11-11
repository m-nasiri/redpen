import AppKit

/// One issue plus the screen rectangles of its text (AX coordinates), one per line.
struct Mark {
    let issue: Issue
    let rects: [CGRect]
}

/// What the button next to the text field shows. `anchor` is the visible field area (AX coordinates).
struct BadgeState: Equatable {
    let anchor: CGRect
    let busy: Bool
    let allowed: Bool
    let appName: String
    let count: Int
}

private func color(_ kind: Issue.Kind) -> NSColor {
    switch kind {
    case .spelling: return .systemRed
    case .grammar: return .systemOrange
    case .style, .rewrite: return .systemBlue
    }
}

// MARK: - Building blocks

private func makePanel(shadow: Bool) -> NSPanel {
    // Non-activating: clicks reach our buttons, but the target app keeps keyboard focus.
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = shadow
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    return panel
}

/// Puts a stack view on a rounded, blurred background and makes it the panel's content.
private func install(_ stack: NSStackView, in panel: NSPanel, radius: CGFloat) {
    let background = NSVisualEffectView()
    background.material = .popover
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = radius
    background.layer?.borderWidth = 0.5
    background.layer?.borderColor = NSColor.separatorColor.cgColor
    stack.translatesAutoresizingMaskIntoConstraints = false
    background.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: background.topAnchor),
        stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
    ])
    panel.contentView = background
}

/// A rounded rectangle in one color. The color is resolved when drawing, so it follows
/// light and dark mode.
private final class Tinted: NSView {
    private let fill: NSColor
    private let radius: CGFloat

    init(_ fill: NSColor, radius: CGFloat) {
        self.fill = fill
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// Width of a card's content. A fixed width keeps every card and every box aligned.
private let cardWidth: CGFloat = 300

/// Wraps a view in a tinted, rounded box with padding.
private func boxed(_ content: NSView, _ fill: NSColor) -> NSView {
    let box = Tinted(fill, radius: 6)
    content.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(content)
    NSLayoutConstraint.activate([
        box.widthAnchor.constraint(equalToConstant: cardWidth),  // all boxes line up with the card edges
        content.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
        content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -7),
        content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9),
        content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9),
    ])
    return box
}

private func label(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor, width: CGFloat = 300) -> NSTextField {
    let l = NSTextField(wrappingLabelWithString: text)
    l.font = .systemFont(ofSize: size)
    l.textColor = color
    l.isSelectable = false
    l.preferredMaxLayoutWidth = width
    l.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
    return l
}

/// A filled, rounded button. A standard button looks disabled in a panel that is never the
/// key window, so this one draws itself.
private final class PillButton: NSButton {
    private var fill = NSColor.controlAccentColor

    convenience init(_ title: String, fill: NSColor, target: AnyObject, action: Selector) {
        self.init(title: title, target: target, action: action)
        self.fill = fill
        isBordered = false
        font = .systemFont(ofSize: 12, weight: .semibold)
    }

    private var attributes: [NSAttributedString.Key: Any] {
        [.font: font ?? .systemFont(ofSize: 12), .foregroundColor: NSColor.white]
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((title as NSString).size(withAttributes: attributes).width) + 22, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        (isHighlighted ? fill.blended(withFraction: 0.25, of: .black) ?? fill : fill).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }
}

private func textButton(_ title: String, symbol: String? = nil, color: NSColor = .labelColor,
                        target: AnyObject, action: Selector) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.isBordered = false
    // An explicit color: the default title color looks disabled in a panel that is never key.
    b.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: color,
    ])
    b.contentTintColor = color
    if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
        b.image = image
        b.imagePosition = .imageLeading
    }
    return b
}

/// Debug aid: saves a picture of a panel's content to $TMPDIR/redpen-<name>.png, so the design
/// can be checked without screen recording. The blurred background is not captured.
private func snapshot(_ panel: NSPanel, _ name: String) {
    guard UserDefaults.standard.bool(forKey: "debug"), let view = panel.contentView else { return }
    view.layoutSubtreeIfNeeded()
    guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: image)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("redpen-\(name).png")
    try? image.representation(using: .png, properties: [:])?.write(to: url)
}

// MARK: - Underlines

private final class MarksView: NSView {
    var lines: [(rect: CGRect, color: NSColor, active: Bool)] = []

    override func draw(_ dirtyRect: NSRect) {
        for line in lines {
            // The issue under the mouse gets a soft highlight, so it is clear what the card is about.
            if line.active {
                line.color.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: line.rect.insetBy(dx: -1, dy: -1), xRadius: 3, yRadius: 3).fill()
            }
            line.color.setFill()
            let underline = NSRect(x: line.rect.minX, y: line.rect.minY - 2, width: line.rect.width, height: 2)
            NSBezierPath(roundedRect: underline, xRadius: 1, yRadius: 1).fill()
        }
    }
}

/// A transparent, click-through panel on top of the target app. It never belongs to that app:
/// we only draw over it and keep the positions in sync.
final class Overlay {
    var onApply: ((Issue, String) -> Void)?
    var onIgnore: ((Issue) -> Void)?
    var onProofread: (() -> Void)?
    var onRewrite: (() -> Void)?
    var onAllow: (() -> Void)?
    /// The Rewrite result or notice that is on screen now, if any.
    var presented: Issue? { popup.sticky ? popup.issue : nil }

    private let panel = makePanel(shadow: false)
    private let view = MarksView()
    private let popup = Popup()
    private let badge = Badge()
    private var marks: [Mark] = []
    private var lastScroll = Date.distantPast

    init() {
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.contentView = view
        popup.onApply = { [weak self] issue, replacement in self?.onApply?(issue, replacement) }
        popup.onIgnore = { [weak self] issue in self?.onIgnore?(issue) }
        badge.onProofread = { [weak self] in self?.onProofread?() }
        badge.onRewrite = { [weak self] in self?.onRewrite?() }
        badge.onAllow = { [weak self] in self?.onAllow?() }
        // The panel ignores the mouse, so hover is detected with a global monitor and our own hit test.
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in self?.hover() }
        // There is no reliable AX scroll notification. Hide while scrolling; the next poll redraws.
        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            self?.lastScroll = Date()
            self?.show([])
        }
    }

    func show(_ newMarks: [Mark]) {
        let scrolling = Date().timeIntervalSince(lastScroll) < 0.2
        // Shortest range first, so hover picks the most specific issue when two overlap.
        marks = scrolling ? [] : newMarks.sorted { $0.issue.range.length < $1.issue.range.length }
        if let shown = popup.issue, !popup.sticky, !marks.contains(where: { $0.issue == shown }) { popup.hide() }
        render()
    }

    private func render() {
        guard let first = marks.first?.rects.first else {
            view.lines = []
            panel.orderOut(nil)
            return
        }
        let screen = NSScreen.screens.first { $0.frame.intersects(toAppKit(first)) } ?? NSScreen.screens[0]
        if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false) }
        view.lines = marks.flatMap { m in
            m.rects.map {
                (rect: toAppKit($0).offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY),
                 color: color(m.issue.kind), active: m.issue == popup.issue)
            }
        }
        view.needsDisplay = true
        panel.orderFrontRegardless()
    }

    func updateBadge(_ state: BadgeState?) { badge.update(state) }

    /// Debug aid: shows the cards and the open button without the mouse, so their pictures are
    /// saved. Prefers one card with a tip and one without.
    func preview() {
        for mark in [marks.first { !$0.issue.tips.isEmpty }, marks.first { $0.issue.tips.isEmpty }].compactMap({ $0 }) {
            popup.show(mark.issue, below: toAppKit(mark.rects[0]), sticky: false)
        }
        render()
        badge.previewExpanded()
    }

    /// No text field has focus: remove everything from the screen.
    func clear() {
        show([])
        popup.hide()
        badge.update(nil)
    }

    /// Shows a Rewrite result or a notice next to the button. A Rewrite result stays until it is
    /// answered; a notice disappears by itself.
    func present(_ issue: Issue) {
        let anchor = badge.frame == .zero ? NSRect(origin: NSEvent.mouseLocation, size: .zero) : badge.frame
        popup.show(issue, below: anchor, sticky: true)
        render()
        if issue.replacements.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                if self?.popup.issue == issue { self?.popup.hide() }
            }
        }
    }

    private func hover() {
        // A Rewrite result waits for an answer. A notice does not block the suggestion cards.
        if popup.sticky, !(popup.issue?.replacements.isEmpty ?? true) { return }
        let before = popup.issue
        defer { if popup.issue != before { render() } }
        let p = NSEvent.mouseLocation
        for m in marks {
            guard let hit = m.rects.map(toAppKit).first(where: { $0.insetBy(dx: -2, dy: -3).contains(p) }) else { continue }
            if popup.issue != m.issue { popup.show(m.issue, below: hit, sticky: false) }
            return
        }
        // Keep the card while the mouse travels from the word to the card.
        if !popup.sticky, !popup.frame.insetBy(dx: -12, dy: -12).contains(p) { popup.hide() }
    }
}

// MARK: - Suggestion card

/// The card for one issue: category, the flagged words, what is wrong, a tip to remember,
/// and the fixes.
private final class Popup: NSObject {
    var onApply: ((Issue, String) -> Void)?
    var onIgnore: ((Issue) -> Void)?
    private(set) var issue: Issue?
    /// A sticky card ignores mouse movement.
    private(set) var sticky = false
    var frame: NSRect { panel.isVisible ? panel.frame : .zero }

    private let panel = makePanel(shadow: true)
    private let stack = NSStackView()

    override init() {
        super.init()
        panel.level = .popUpMenu
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 13, left: 14, bottom: 12, right: 14)
        stack.widthAnchor.constraint(equalToConstant: cardWidth + 28).isActive = true
        install(stack, in: panel, radius: 11)
    }

    func show(_ issue: Issue, below rect: NSRect, sticky: Bool) {
        self.issue = issue
        self.sticky = sticky
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let accent = color(issue.kind)

        // 1. Heading: a colored dot and the category.
        let dot = Tinted(accent, radius: 4)
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let heading = NSTextField(labelWithString: issue.category.uppercased())
        heading.font = .systemFont(ofSize: 10, weight: .bold)
        heading.textColor = accent
        let header = NSStackView(views: [dot, heading])
        header.spacing = 6
        stack.addArrangedSubview(header)

        // 2. The flagged words, struck through. A Rewrite covers the whole text, so it has none.
        let flagged = issue.original.trimmingCharacters(in: .whitespacesAndNewlines)
        if issue.kind != .rewrite, !flagged.isEmpty {
            let struck = NSTextField(labelWithAttributedString: NSAttributedString(string: flagged, attributes: [
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: accent,
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: 13),
            ]))
            struck.lineBreakMode = .byTruncatingTail
            struck.widthAnchor.constraint(lessThanOrEqualToConstant: 300).isActive = true
            stack.addArrangedSubview(struck)
        }

        // 3. A long replacement does not fit in a button, so it is shown as text.
        let replacements = Array(issue.replacements.prefix(3))
        for replacement in replacements where replacement.count > 40 {
            stack.addArrangedSubview(boxed(label(replacement, width: 282), NSColor.labelColor.withAlphaComponent(0.06)))
        }

        // 4. What is wrong, then the rule to remember.
        if !issue.message.isEmpty { stack.addArrangedSubview(label(issue.message)) }
        for tip in issue.tips {
            stack.addArrangedSubview(boxed(label("💡 " + tip, size: 12, width: 282), NSColor.systemYellow.withAlphaComponent(0.20)))
        }

        // 5. The fixes, then Ignore.
        let buttons = NSStackView()
        buttons.spacing = 8
        buttons.alignment = .centerY
        let titles = replacements.map { $0.isEmpty ? "Remove" : $0.count > 40 ? "Apply" : $0 }
        for (i, title) in titles.enumerated() {
            let button = PillButton(title, fill: accent, target: self, action: #selector(apply(_:)))
            button.tag = i
            buttons.addArrangedSubview(button)
        }
        buttons.addArrangedSubview(textButton(sticky ? "Dismiss" : "Ignore", color: .secondaryLabelColor,
                                              target: self, action: #selector(ignore(_:))))
        // Several long fixes do not fit side by side.
        if titles.map(\.count).reduce(0, +) > 30 {
            buttons.orientation = .vertical
            buttons.alignment = .leading
        }
        stack.addArrangedSubview(buttons)

        let size = stack.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(rect.origin) } ?? NSScreen.screens[0]
        // Keep the whole card inside the usable screen area (not under the Dock or the menu bar).
        let area = screen.visibleFrame
        let x = max(area.minX + 8, min(rect.minX, area.maxX - size.width - 8))
        var y = rect.minY - 6 - size.height
        if y < area.minY + 8 { y = rect.maxY + 6 }  // no room below: show the card above
        y = min(y, area.maxY - size.height - 8)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        snapshot(panel, "card-" + issue.category.lowercased().filter(\.isLetter))
    }

    func hide() {
        issue = nil
        sticky = false
        panel.orderOut(nil)
    }

    @objc private func apply(_ sender: NSButton) {
        guard let issue, issue.replacements.indices.contains(sender.tag) else { return }
        hide()
        onApply?(issue, issue.replacements[sender.tag])
    }

    @objc private func ignore(_ sender: NSButton) {
        guard let issue else { return }
        hide()
        onIgnore?(issue)
    }
}

// MARK: - Button at the text field

/// Shows how many issues the field has. A click opens the Claude actions for this field.
/// Nothing is sent to Claude until one of them is clicked.
private final class Badge: NSObject {
    var onProofread: (() -> Void)?
    var onRewrite: (() -> Void)?
    var onAllow: (() -> Void)?
    var frame: NSRect { panel.isVisible ? panel.frame : .zero }

    private let panel = makePanel(shadow: true)
    private let stack = NSStackView()
    private var state: BadgeState?
    private var expanded = false

    override init() {
        super.init()
        panel.level = .statusBar
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        install(stack, in: panel, radius: 15)
    }

    func update(_ new: BadgeState?) {
        guard let new else {
            state = nil
            expanded = false
            panel.orderOut(nil)
            return
        }
        if new != state {
            let moved = state.map { $0.anchor != new.anchor } ?? true
            let contentChanged = state.map {
                $0.busy != new.busy || $0.allowed != new.allowed || $0.appName != new.appName || $0.count != new.count
            } ?? true
            state = new
            if contentChanged { rebuild() } else if moved { place() }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let state else { return }
        if state.busy {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            let text = NSTextField(labelWithString: "Asking Claude…")
            text.font = .systemFont(ofSize: 12)
            text.textColor = .secondaryLabelColor
            stack.addArrangedSubview(spinner)
            stack.addArrangedSubview(text)
            stack.edgeInsets.right = 10
            stack.edgeInsets.left = 8
        } else {
            stack.edgeInsets.left = 3
            // Green check: nothing found. Red number: how many issues are underlined.
            let main = PillButton(state.count == 0 ? "✓" : "\(state.count)",
                                  fill: state.count == 0 ? .systemGreen : .systemRed,
                                  target: self, action: #selector(toggle))
            stack.addArrangedSubview(main)
            if expanded {
                if state.allowed {
                    stack.addArrangedSubview(textButton("Proofread", symbol: "text.magnifyingglass", target: self, action: #selector(proofread)))
                    stack.addArrangedSubview(textButton("Rewrite", symbol: "wand.and.stars", target: self, action: #selector(rewrite)))
                } else {
                    stack.addArrangedSubview(textButton("Allow Claude in \(state.appName)", symbol: "lock.open", target: self, action: #selector(allow)))
                }
            }
            stack.edgeInsets.right = expanded ? 10 : 3
        }
        place()
    }

    private func place() {
        guard let state else { return }
        let size = stack.fittingSize
        let field = toAppKit(state.anchor)
        // ponytail: sits inside the field's top-right corner, so it can cover the end of the
        // first line. Make it draggable or per-app positioned if that gets in the way.
        panel.setFrame(NSRect(x: field.maxX - size.width - 6, y: field.maxY - size.height - 4,
                              width: size.width, height: size.height), display: true)
        snapshot(panel, "badge-\(state.busy ? "busy" : expanded ? "open" : state.count == 0 ? "clean" : "count")")
    }

    /// Debug aid: opens the actions as a click on the button would.
    func previewExpanded() {
        expanded = true
        rebuild()
    }

    @objc private func toggle() {
        expanded.toggle()
        rebuild()
    }

    @objc private func proofread() {
        expanded = false
        rebuild()
        onProofread?()
    }

    @objc private func rewrite() {
        expanded = false
        rebuild()
        onRewrite?()
    }

    @objc private func allow() {
        // Stays expanded: the next poll sees the new setting and shows Proofread and Rewrite.
        onAllow?()
    }
}
