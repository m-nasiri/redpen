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
    /// Which corner of the field the counter sits in: 0 top right, 1 bottom right,
    /// 2 bottom left, 3 top left.
    var corner = 0
}

/// How a card behaves once it is on screen.
enum PopupMode {
    case hover   // follows the mouse: leaves when the mouse leaves
    case pinned  // opened by keyboard or as a notice: stays until replaced or dismissed
    case modal   // a Rewrite result: stays until it is answered
}

private func color(_ kind: Issue.Kind) -> NSColor {
    switch kind {
    case .spelling: return .systemRed
    case .grammar: return .systemOrange
    case .style, .rewrite: return .systemBlue
    }
}

/// True when two issues are about the same words, even if one carries a longer explanation.
private func sameSpot(_ a: Issue, _ b: Issue) -> Bool { a.range == b.range && a.original == b.original }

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

/// Brings a panel to the front, with a short fade when it was hidden.
private func reveal(_ panel: NSPanel) {
    guard !panel.isVisible else { return panel.orderFrontRegardless() }
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.12
        panel.animator().alphaValue = 1
    }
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

private func label(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor, width: CGFloat = cardWidth) -> NSTextField {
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
    var lines: [(rect: CGRect, kind: Issue.Kind, active: Bool)] = []

    override func draw(_ dirtyRect: NSRect) {
        for line in lines {
            let tint = color(line.kind)
            // The issue under the mouse gets a soft highlight, so it is clear what the card is about.
            if line.active {
                tint.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: line.rect.insetBy(dx: -1, dy: -1), xRadius: 3, yRadius: 3).fill()
            }
            // The line style differs per type, so the types can be told apart without color:
            // solid = spelling, dotted = grammar, dashed = Claude.
            let path = NSBezierPath()
            path.lineWidth = 2
            path.lineCapStyle = .round
            path.move(to: NSPoint(x: line.rect.minX + 1, y: line.rect.minY - 1))
            path.line(to: NSPoint(x: line.rect.maxX - 1, y: line.rect.minY - 1))
            switch line.kind {
            case .spelling: break
            case .grammar: path.setLineDash([0.1, 4], count: 2, phase: 0)
            case .style, .rewrite: path.setLineDash([5, 4], count: 2, phase: 0)
            }
            tint.setStroke()
            path.stroke()
        }
    }
}

/// A transparent, click-through panel on top of the target app. It never belongs to that app:
/// we only draw over it and keep the positions in sync.
final class Overlay {
    var onApply: ((Issue, String) -> Void)?
    var onIgnore: ((Issue) -> Void)?
    var onAction: ((Issue, String) -> Void)?
    var onProofread: (() -> Void)?
    var onRewrite: ((String?) -> Void)?
    var onAllow: (() -> Void)?
    var onScroll: (() -> Void)?
    /// The card on screen now, if any.
    var current: Issue? { popup.issue }
    /// The pinned or modal card on screen now, if any.
    var presented: Issue? { popup.mode == .hover ? nil : popup.issue }

    private let panel = makePanel(shadow: false)
    private let view = MarksView()
    private let popup = Popup()
    private let badge = Badge()
    private var marks: [Mark] = []
    private var lastScroll = Date.distantPast
    private var hoverCandidate: Issue?

    init() {
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.contentView = view
        popup.onApply = { [weak self] issue, replacement in self?.onApply?(issue, replacement) }
        popup.onIgnore = { [weak self] issue in self?.onIgnore?(issue) }
        popup.onAction = { [weak self] issue, action in self?.onAction?(issue, action) }
        badge.onProofread = { [weak self] in self?.onProofread?() }
        badge.onRewrite = { [weak self] goal in self?.onRewrite?(goal) }
        badge.onAllow = { [weak self] in self?.onAllow?() }
        // The panel ignores the mouse, so hover is detected with a global monitor and our own hit test.
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in self?.hover() }
        // There is no reliable AX scroll notification. Hide while scrolling; the next poll redraws.
        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            self?.lastScroll = Date()
            self?.show([])
            self?.onScroll?()  // the engine redraws once the scrolling stops
        }
    }

    func show(_ newMarks: [Mark]) {
        let scrolling = Date().timeIntervalSince(lastScroll) < 0.2
        // Shortest range first, so hover picks the most specific issue when two overlap.
        marks = scrolling ? [] : newMarks.sorted { $0.issue.range.length < $1.issue.range.length }
        // A card about words that are no longer flagged has nothing to point at.
        if let shown = popup.issue, shown.kind != .rewrite, !marks.contains(where: { sameSpot($0.issue, shown) }) {
            popup.hide()
        }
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
                 kind: m.issue.kind, active: popup.issue.map { sameSpot($0, m.issue) } ?? false)
            }
        }
        view.needsDisplay = true
        panel.orderFrontRegardless()
    }

    func updateBadge(_ state: BadgeState?) { badge.update(state) }

    /// No text field has focus: remove everything from the screen.
    func clear() {
        show([])
        if !popup.floating { popup.hide() }  // a selection-mode card belongs to no field
        badge.update(nil)
    }

    func dismiss() {
        popup.hide()
        render()
    }

    /// Shows a Rewrite result, an explanation, or a notice. A card about flagged words opens at
    /// those words; the others open next to the button. A plain notice disappears by itself.
    func present(_ issue: Issue, mode: PopupMode, floating: Bool = false) {
        var anchor = badge.frame == .zero ? NSRect(origin: NSEvent.mouseLocation, size: .zero) : badge.frame
        if let mark = marks.first(where: { sameSpot($0.issue, issue) }) { anchor = toAppKit(mark.rects[0]) }
        popup.show(issue, below: anchor, mode: mode)
        popup.floating = floating
        render()
        if issue.replacements.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + (issue.actions.isEmpty ? 6 : 12)) { [weak self] in
                if self?.popup.issue == issue { self?.dismiss() }
            }
        }
    }

    /// Keyboard navigation: opens the card of the next issue in reading order.
    func showNext() {
        let ordered = marks.sorted { $0.issue.range.location < $1.issue.range.location }
        guard !ordered.isEmpty else { return }
        let index = ordered.firstIndex { m in popup.issue.map { sameSpot($0, m.issue) } ?? false }
        let next = ordered[((index ?? -1) + 1) % ordered.count]
        popup.show(next.issue, below: toAppKit(next.rects[0]), mode: .pinned)
        render()
    }

    /// Debug aid: shows cards and steps through the button's menus without the mouse, so their
    /// pictures are saved. Prefers one card with a tip and one without.
    func preview() {
        for mark in [marks.first { !$0.issue.tips.isEmpty }, marks.first { $0.issue.tips.isEmpty }].compactMap({ $0 }) {
            popup.show(mark.issue, below: toAppKit(mark.rects[0]), mode: .hover)
        }
        render()
        snapshot(panel, "marks")
        badge.previewNextMenu()
    }

    private func mark(at point: NSPoint) -> (mark: Mark, rect: NSRect)? {
        for m in marks {
            if let hit = m.rects.map(toAppKit).first(where: { $0.insetBy(dx: -2, dy: -3).contains(point) }) { return (m, hit) }
        }
        return nil
    }

    private func hover() {
        if popup.mode == .modal, popup.issue != nil { return }
        let point = NSEvent.mouseLocation
        if let (mark, rect) = mark(at: point) {
            let alreadyShown = popup.issue.map { sameSpot($0, mark.issue) } ?? false
            guard !alreadyShown, hoverCandidate != mark.issue else { return }
            hoverCandidate = mark.issue
            // A short delay, so the card does not open when the mouse only crosses the text.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.hoverCandidate == mark.issue else { return }
                self.hoverCandidate = nil
                guard self.mark(at: NSEvent.mouseLocation)?.mark.issue == mark.issue else { return }
                self.popup.show(mark.issue, below: rect, mode: .hover)
                self.render()
            }
            return
        }
        hoverCandidate = nil
        // Keep a hover card while the mouse travels from the word to the card.
        if popup.mode == .hover, popup.issue != nil, !popup.frame.insetBy(dx: -12, dy: -12).contains(point) {
            dismiss()
        }
    }
}

// MARK: - Suggestion card

/// The card for one issue: category, the flagged words, what is wrong, a tip to remember,
/// and the fixes.
private final class Popup: NSObject {
    var onApply: ((Issue, String) -> Void)?
    var onIgnore: ((Issue) -> Void)?
    var onAction: ((Issue, String) -> Void)?
    private(set) var issue: Issue?
    private(set) var mode = PopupMode.hover
    /// True for a card that is not tied to a text field (selection mode).
    var floating = false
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

    func show(_ issue: Issue, below rect: NSRect, mode: PopupMode) {
        self.issue = issue
        self.mode = mode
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

        let replacements = Array(issue.replacements.prefix(3))
        let flagged = issue.original.trimmingCharacters(in: .whitespacesAndNewlines)
        if issue.kind == .rewrite, let rewritten = replacements.first {
            // 2a. A Rewrite shows what changed: removed words struck through in red, new words in green.
            let text = NSMutableAttributedString()
            for (word, change) in wordDiff(issue.original, rewritten) {
                var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
                switch change {
                case .same: break
                case .removed:
                    attributes[.foregroundColor] = NSColor.systemRed
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                case .added:
                    attributes[.foregroundColor] = NSColor.systemGreen
                    attributes[.font] = NSFont.systemFont(ofSize: 13, weight: .semibold)
                }
                text.append(NSAttributedString(string: word, attributes: attributes))
                text.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
            }
            let changes = label("", width: cardWidth - 18)
            changes.attributedStringValue = text
            stack.addArrangedSubview(boxed(changes, NSColor.labelColor.withAlphaComponent(0.06)))
        } else {
            // 2b. The flagged words, struck through.
            if !flagged.isEmpty {
                let struck = NSTextField(labelWithAttributedString: NSAttributedString(string: flagged, attributes: [
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: accent,
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .font: NSFont.systemFont(ofSize: 13),
                ]))
                struck.lineBreakMode = .byTruncatingTail
                struck.widthAnchor.constraint(lessThanOrEqualToConstant: cardWidth).isActive = true
                stack.addArrangedSubview(struck)
            }
            // A long replacement does not fit in a button, so it is shown as text.
            for replacement in replacements where replacement.count > 40 {
                stack.addArrangedSubview(boxed(label(replacement, width: cardWidth - 18), NSColor.labelColor.withAlphaComponent(0.06)))
            }
        }

        // 3. What is wrong, then the rule to remember.
        if !issue.message.isEmpty { stack.addArrangedSubview(label(issue.message)) }
        for tip in issue.tips {
            stack.addArrangedSubview(boxed(label("💡 " + tip, size: 12, width: cardWidth - 18), NSColor.systemYellow.withAlphaComponent(0.20)))
        }

        // 4. The fixes, then Ignore.
        let buttons = NSStackView()
        buttons.spacing = 8
        buttons.alignment = .centerY
        let titles = replacements.map { $0.isEmpty ? "Remove" : $0.count > 40 || issue.kind == .rewrite ? "Apply" : $0 }
        for (i, title) in titles.enumerated() {
            let button = PillButton(title, fill: accent, target: self, action: #selector(apply(_:)))
            button.tag = i
            buttons.addArrangedSubview(button)
        }
        buttons.addArrangedSubview(textButton(issue.kind == .rewrite ? "Dismiss" : "Ignore", color: .secondaryLabelColor,
                                              target: self, action: #selector(ignore(_:))))
        // Several long fixes do not fit side by side.
        if titles.map(\.count).reduce(0, +) > 30 {
            buttons.orientation = .vertical
            buttons.alignment = .leading
        }
        stack.addArrangedSubview(buttons)

        // 5. Extra actions, as links.
        if !issue.actions.isEmpty {
            let links = NSStackView()
            links.spacing = 14
            for action in issue.actions {
                links.addArrangedSubview(textButton(action, color: .linkColor, target: self, action: #selector(act(_:))))
            }
            stack.addArrangedSubview(links)
        }

        let size = stack.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(rect.origin) } ?? NSScreen.screens[0]
        // Keep the whole card inside the usable screen area (not under the Dock or the menu bar).
        let area = screen.visibleFrame
        let x = max(area.minX + 8, min(rect.minX, area.maxX - size.width - 8))
        var y = rect.minY - 6 - size.height
        if y < area.minY + 8 { y = rect.maxY + 6 }  // no room below: show the card above
        y = min(y, area.maxY - size.height - 8)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        reveal(panel)
        snapshot(panel, "card-" + issue.category.lowercased().filter(\.isLetter))
    }

    func hide() {
        issue = nil
        mode = .hover
        floating = false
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

    @objc private func act(_ sender: NSButton) {
        guard let issue else { return }
        hide()
        onAction?(issue, sender.title)
    }
}

// MARK: - Button at the text field

/// Shows how many issues the field has. A click opens the Claude actions for this field.
/// Nothing is sent to Claude until one of them is clicked.
private final class Badge: NSObject {
    var onProofread: (() -> Void)?
    var onRewrite: ((String?) -> Void)?
    var onAllow: (() -> Void)?
    var frame: NSRect { panel.isVisible ? panel.frame : .zero }

    private enum Menu { case closed, actions, goals }

    private let panel = makePanel(shadow: true)
    private let stack = NSStackView()
    private var state: BadgeState?
    private var menu = Menu.closed

    override init() {
        super.init()
        panel.level = .statusBar
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        install(stack, in: panel, radius: 15)
    }

    func update(_ new: BadgeState?) {
        guard let new else {
            state = nil
            menu = .closed
            panel.orderOut(nil)
            return
        }
        if new != state {
            let moved = state.map { $0.anchor != new.anchor } ?? true
            let contentChanged = state.map {
                $0.busy != new.busy || $0.allowed != new.allowed || $0.appName != new.appName || $0.count != new.count
                    || $0.corner != new.corner
            } ?? true
            state = new
            if contentChanged { rebuild() } else if moved { place() }
        }
        reveal(panel)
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
            stack.edgeInsets.left = 8
            stack.edgeInsets.right = 10
        } else {
            // Green check: nothing found. Red number: how many issues are underlined.
            stack.addArrangedSubview(PillButton(state.count == 0 ? "✓" : "\(state.count)",
                                                fill: state.count == 0 ? .systemGreen : .systemRed,
                                                target: self, action: #selector(toggle)))
            switch menu {
            case .closed:
                break
            case .actions where state.allowed:
                stack.addArrangedSubview(textButton("Proofread", symbol: "text.magnifyingglass", target: self, action: #selector(proofread)))
                stack.addArrangedSubview(textButton("Rewrite", symbol: "wand.and.stars", target: self, action: #selector(showGoals)))
            case .actions:
                stack.addArrangedSubview(textButton("Allow Claude in \(state.appName)", symbol: "lock.open", target: self, action: #selector(allow)))
            case .goals:
                // What kind of rewrite? Each choice adds one instruction to the request.
                for (i, goal) in rewriteGoals.enumerated() {
                    let button = textButton(goal.title, target: self, action: #selector(rewrite(_:)))
                    button.tag = i
                    stack.addArrangedSubview(button)
                }
            }
            stack.edgeInsets.left = 3
            stack.edgeInsets.right = menu == .closed ? 3 : 12
        }
        place()
    }

    private func place() {
        guard let state else { return }
        let size = stack.fittingSize
        let field = toAppKit(state.anchor)
        // The counter sits inside one corner of the field. The corner is a per-app setting,
        // because each app keeps its own buttons in a different place.
        let right = state.corner == 0 || state.corner == 1
        let top = state.corner == 0 || state.corner == 3
        panel.setFrame(NSRect(x: right ? field.maxX - size.width - 6 : field.minX + 6,
                              y: top ? field.maxY - size.height - 4 : field.minY + 4,
                              width: size.width, height: size.height), display: true)
        let name = state.busy ? "busy" : menu == .actions ? "open" : menu == .goals ? "goals" : state.count == 0 ? "clean" : "count"
        snapshot(panel, "badge-\(name)")
    }

    /// Debug aid: steps through the menus as clicks would.
    func previewNextMenu() {
        menu = menu == .closed ? .actions : menu == .actions ? .goals : .closed
        rebuild()
    }

    @objc private func toggle() {
        menu = menu == .closed ? .actions : .closed
        rebuild()
    }

    @objc private func proofread() {
        menu = .closed
        rebuild()
        onProofread?()
    }

    @objc private func showGoals() {
        menu = .goals
        rebuild()
    }

    @objc private func rewrite(_ sender: NSButton) {
        menu = .closed
        rebuild()
        onRewrite?(rewriteGoals[sender.tag].instruction)
    }

    @objc private func allow() {
        // Stays open: the next poll sees the new setting and shows Proofread and Rewrite.
        onAllow?()
    }
}
