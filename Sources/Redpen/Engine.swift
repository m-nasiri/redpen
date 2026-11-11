import AppKit
import ApplicationServices

/// Per-app switches and the ignore list, stored in UserDefaults as string lists.
enum Settings {
    static let claudeApps = "claudeApps"      // bundle ids where Proofread and Rewrite may send text to Claude
    static let excludedApps = "excludedApps"  // bundle ids where Redpen does nothing at all
    static let ignored = "ignored"            // words and phrases the user chose to ignore

    static func list(_ key: String) -> [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func contains(_ key: String, _ value: String) -> Bool { list(key).contains(value) }
    static func toggle(_ key: String, _ value: String) {
        var values = list(key)
        if let i = values.firstIndex(of: value) { values.remove(at: i) } else { values.append(value) }
        UserDefaults.standard.set(values, forKey: key)
    }
}

/// The main loop: read the focused field, check it, draw underlines, apply fixes.
final class Engine {
    /// The last Claude failure, for the menu. nil after a successful request.
    private(set) var lastClaudeError: String?

    private let overlay = Overlay()
    private let claude = ClaudeChecker()
    private let harper = HarperChecker()
    private var app: NSRunningApplication?
    private var element: AXUIElement?
    private var text = ""
    private var issues: [Issue] = []
    /// The result of the last Proofread for the current field.
    private var suggestions: [Suggestion] = []
    private var busy = false

    func start() {
        harper.onUpdate = { [weak self] in self?.recompute() }
        overlay.onApply = { [weak self] issue, replacement in self?.apply(issue, replacement) }
        overlay.onIgnore = { [weak self] issue in
            guard issue.kind != .rewrite else { return }  // "Dismiss" on a Rewrite result or notice
            if !Settings.contains(Settings.ignored, issue.original) { Settings.toggle(Settings.ignored, issue.original) }
            self?.recompute()
        }
        overlay.onProofread = { [weak self] in self?.askClaude(.proofread) }
        overlay.onRewrite = { [weak self] in self?.askClaude(.rewrite) }
        overlay.onAllow = { [weak self] in
            if let id = self?.app?.bundleIdentifier { Settings.toggle(Settings.claudeApps, id) }
        }
        // ponytail: polling at 4 Hz handles typing, focus changes, window moves, and scrolling
        // with one code path. Underlines can lag by up to 250 ms. Switch to AXObserver
        // notifications if the lag or the idle CPU cost matters.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        if debug { installTestHooks() }
    }

    private func tick() {
        app = NSWorkspace.shared.frontmostApplication
        let excluded = Settings.contains(Settings.excludedApps, app?.bundleIdentifier ?? "")
        let focused = AXIsProcessTrusted() && !excluded ? focusedElement() : nil
        guard let el = focused, isEditableText(el),
              let value = el.string(kAXValueAttribute), (value as NSString).length <= 20_000 else {
            element = nil
            text = ""
            issues = []
            suggestions = []
            overlay.clear()
            if debug {
                log("no text field (trusted=\(AXIsProcessTrusted()), excluded=\(excluded), app=\(app?.bundleIdentifier ?? "?"))"
                    + " focus: \(focused.map(describe) ?? "none")")
            }
            return
        }
        let sameElement = element.map { CFEqual($0, el) } ?? false
        if !sameElement { suggestions = [] }  // Proofread results belong to one field
        if !sameElement || value != text {
            element = el
            text = value
            recompute()
            harper.check(value)  // asynchronous; calls recompute() again when done
            segmentsStale = true
        }
        if segmentsStale { refreshGeometry(el) }
        layout()
    }

    // MARK: - Issues

    /// Rebuilds the issue list for the current text.
    func recompute() {
        func overlaps(_ list: [Issue], _ issue: Issue) -> Bool {
            list.contains { NSIntersectionRange($0.range, issue.range).length > 0 }
        }
        var all = localIssues(in: text)
        let fromHarper = harper.cached(text)
        // Where both checkers flag the same words: Harper wins for grammar, because the macOS
        // grammar advice is weak. macOS wins for spelling, because its guesses are better.
        let harperGrammar = fromHarper.filter { $0.kind != .spelling }
        all.removeAll { $0.kind == .grammar && overlaps(harperGrammar, $0) }
        for issue in fromHarper where !overlaps(all, issue) { all.append(issue) }
        // Proofread results are text pairs. They are located again after every edit, so their
        // underlines survive edits elsewhere and disappear once the flagged words change.
        let style = locate(suggestions, in: text, at: 0)
        // One underline per problem: a Claude suggestion replaces the local findings it covers.
        all.removeAll { local in style.contains { NSIntersectionRange($0.range, local.range).length > 0 } }
        let ignored = Set(Settings.list(Settings.ignored))
        issues = (all + style).filter { !ignored.contains($0.original) }
    }

    // MARK: - Claude, on demand

    /// Sends the selection, or the whole field when nothing is selected, to Claude.
    /// This is the only place where text leaves the Mac, and it runs only after a click.
    private func askClaude(_ mode: ClaudeMode) {
        guard !busy, let el = element, let id = app?.bundleIdentifier,
              Settings.contains(Settings.claudeApps, id) else { return }
        let selection = el.string(kAXSelectedTextAttribute) ?? ""
        let input = selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : selection
        guard (input as NSString).length <= 6000 else {
            return notify("This text is too long for one request. Select a part of it first.")
        }
        busy = true
        claude.run(mode, input) { [weak self] result in
            guard let self else { return }
            self.busy = false
            // The answer belongs to the field it was requested for.
            guard let current = self.element, CFEqual(current, el) else { return }
            switch result {
            case .failure(let failure):
                self.lastClaudeError = failure.message
                self.notify(failure.message)
            case .success(let found):
                self.lastClaudeError = nil
                switch mode {
                case .proofread:
                    self.suggestions = found
                    self.recompute()
                    let count = self.issues.filter { $0.kind == .style }.count
                    self.notify(count == 0
                        ? "Claude found nothing to improve. Nice work."
                        : "Claude has \(count) suggestion\(count == 1 ? "" : "s"). Point at a blue underline to see the fix and a tip.",
                        category: "Claude · Proofread")
                case .rewrite:
                    guard let rewrite = found.first else { return }
                    self.present(Issue(kind: .rewrite, range: NSRange(), original: input,
                                       category: "Claude · Rewrite", message: rewrite.reason,
                                       tips: rewrite.tip?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? [],
                                       replacements: [rewrite.replacement]))
                }
            }
        }
    }

    private func notify(_ message: String, category: String = "Redpen") {
        present(Issue(kind: .rewrite, range: NSRange(), original: "", category: category, message: message, replacements: []))
    }

    private func present(_ issue: Issue) {
        overlay.present(issue)
        if debug { log("presented: [\(issue.category)] \(issue.message.debugDescription) tips=\(issue.tips) -> \(issue.replacements)") }
    }

    // MARK: - Positions

    // How to ask this field for text positions. Native apps answer on the field itself;
    // Chromium-based apps answer only on child text nodes (see `textSegments`).
    private var useSegments = false
    private var segments: [Segment] = []
    private var segmentsStale = false

    private func refreshGeometry(_ el: AXUIElement) {
        segmentsStale = false
        let ns = text as NSString
        // Probe a visible character: a newline has no width in any app.
        let first = ns.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted)
        guard first.location != NSNotFound else { useSegments = false; segments = []; return }
        let probe = el.bounds(of: first)
        useSegments = !(probe.map { $0.width > 0 && $0.height > 0 } ?? false)
        segments = useSegments ? textSegments(of: el, text: text) : []
    }

    private func bounds(_ el: AXUIElement, _ r: NSRange) -> CGRect? {
        guard useSegments else { return el.bounds(of: r) }
        // ponytail: a word that crosses two nodes (for example half bold) gets no underline.
        guard let s = segments.first(where: { $0.range.location <= r.location && NSMaxRange(r) <= NSMaxRange($0.range) }) else { return nil }
        let b = s.element.bounds(of: NSRange(location: r.location - s.range.location, length: r.length))
        // nil means the node no longer exists (the app re-rendered): rebuild the map on the next tick.
        if b == nil { segmentsStale = true }
        return b
    }

    /// Asks the target app where each issue is on screen. Runs on every tick, so underlines
    /// follow scrolling and window moves.
    private func layout() {
        guard let el = element else { return }
        let caret = el.range(kAXSelectedTextRangeAttribute)
        let visible = el.range(kAXVisibleCharacterRangeAttribute)
        var clip = el.frame ?? .infinite
        if let window = el.element(kAXWindowAttribute)?.frame { clip = clip.intersection(window) }

        var marks: [Mark] = []
        for issue in issues {
            if let visible, NSIntersectionRange(visible, issue.range).length == 0 { continue }
            // Do not flag the word that is still being typed.
            if issue.kind == .spelling, let caret, caret.length == 0, NSMaxRange(issue.range) == caret.location { continue }
            var lines: [CGRect] = []
            // One bounds query per word, merged per line: a single query for a multi-line range
            // returns one big box, which cannot be underlined.
            for r in wordRanges(of: issue) {
                guard let b = bounds(el, r), b.width > 0, b.height > 0, clip.contains(b) else { continue }
                if let last = lines.last, abs(last.minY - b.minY) < 3 {
                    lines[lines.count - 1] = last.union(b)
                } else {
                    lines.append(b)
                }
            }
            if !lines.isEmpty { marks.append(Mark(issue: issue, rects: lines)) }
        }
        overlay.show(marks)

        // The button appears only when there is text to work on.
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let allowed = Settings.contains(Settings.claudeApps, app?.bundleIdentifier ?? "")
        overlay.updateBadge(hasText && !clip.isInfinite && !clip.isEmpty
            ? BadgeState(anchor: clip, busy: busy, allowed: allowed, appName: app?.localizedName ?? "this app",
                         count: issues.count)
            : nil)

        if debug {
            log("app=\(app?.bundleIdentifier ?? "?") claude=\(allowed) busy=\(busy)"
                + " segments=\(useSegments ? "\(segments.count)" : "native")\n"
                + "text=\(text.debugDescription)\nclip=\(clip) issues=\(issues.count)\n"
                + marks.map { "\($0.issue.kind) [\($0.issue.category)] \"\($0.issue.original)\" -> \($0.issue.replacements) tips=\($0.issue.tips) \($0.rects)" }.joined(separator: "\n"))
        }
    }

    private func wordRanges(of issue: Issue) -> [NSRange] {
        var out: [NSRange] = []
        let ns = issue.original as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: [.byWords, .substringNotRequired]) { _, r, _, _ in
            out.append(NSRange(location: issue.range.location + r.location, length: r.length))
        }
        return out.isEmpty ? [issue.range] : out
    }

    // MARK: - Writing

    private func apply(_ issue: Issue, _ replacement: String) {
        if issue.kind == .rewrite { return applyRewrite(issue, replacement) }
        guard let el = element, let before = el.string(kAXValueAttribute) else { return }
        let ns = before as NSString
        // The text may have changed since the check. Never write to a stale range.
        guard NSMaxRange(issue.range) <= ns.length, ns.substring(with: issue.range) == issue.original else { return }
        // Chromium does not count paragraph breaks in selection offsets, but it does in the text.
        // So an offset that is right for the text can select the wrong characters. The expected
        // shift is one position back per line break before the issue; the other shifts are fallbacks.
        let breaks = min(ns.substring(to: issue.range.location).utf16.filter { $0 == 10 }.count, 10)
        let shifts = (0...breaks).map { -$0 }
        replace(issue, with: replacement, in: el, before: before, shifts: useSegments ? shifts.reversed() : shifts)
    }

    private func replace(_ issue: Issue, with replacement: String, in el: AXUIElement, before: String,
                         shifts: [Int], polls: Int = 0) {
        // No offset selected the right text: give up without writing anything.
        guard let shift = shifts.first else { return }
        let rest = Array(shifts.dropFirst())
        if polls == 0 {
            let range = NSRange(location: issue.range.location + shift, length: issue.range.length)
            guard range.location >= 0, el.select(range) else {
                return replace(issue, with: replacement, in: el, before: before, shifts: rest)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            // Write only after the app confirms that the selection contains exactly the flagged text.
            // Chromium applies a selection asynchronously, so ask a few times before moving on.
            guard el.string(kAXSelectedTextAttribute) == issue.original else {
                return polls < 3
                    ? self.replace(issue, with: replacement, in: el, before: before, shifts: shifts, polls: polls + 1)
                    : self.replace(issue, with: replacement, in: el, before: before, shifts: rest)
            }
            el.set(kAXSelectedTextAttribute, replacement as CFString)
            // Web and Electron editors accept the selection but ignore the write. Paste only if
            // nothing changed and the selection is still ours, so a slow app never gets the fix twice.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if el.string(kAXValueAttribute) == before, el.string(kAXSelectedTextAttribute) == issue.original {
                    // Pasting an empty string does nothing, so a "remove" fix presses Delete.
                    if replacement.isEmpty { press(51, flags: []) } else { paste(replacement) }
                }
            }
        }
    }

    /// Replaces the text that was sent for a Rewrite: the selection, or the whole field.
    /// Keystrokes behave the same in native and Chromium apps, also across paragraphs.
    private func applyRewrite(_ issue: Issue, _ replacement: String) {
        guard let el = element, let focused = focusedElement(), CFEqual(focused, el) else { return }
        if el.string(kAXSelectedTextAttribute) == issue.original {
            paste(replacement)  // the selection that was rewritten is still active
        } else if el.string(kAXValueAttribute) == issue.original {
            press(0)  // Cmd+A
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { paste(replacement) }
        } else {
            notify("The text changed after the request, so nothing was replaced.")
        }
    }

    // MARK: - Debugging

    // `defaults write local.redpen debug -bool true` logs every state change to $TMPDIR/redpen.log
    // and enables test hooks that work without the mouse:
    //   kill -USR1 <pid>   apply the Rewrite on screen, or else the first available fix
    //   kill -USR2 <pid>   Proofread
    //   kill -HUP  <pid>   Rewrite
    //   kill -WINCH <pid>  show the cards and the open button; their pictures go to $TMPDIR/redpen-*.png
    private let debug = UserDefaults.standard.bool(forKey: "debug")
    private var signalSources: [DispatchSourceSignal] = []
    private var lastLog = ""

    private func installTestHooks() {
        let hooks: [(Int32, () -> Void)] = [
            (SIGUSR1, { [weak self] in
                guard let self else { return }
                if let shown = self.overlay.presented, let first = shown.replacements.first {
                    self.apply(shown, first)
                } else if let issue = self.issues.first(where: { !$0.replacements.isEmpty }) {
                    self.apply(issue, issue.replacements[0])
                }
            }),
            (SIGUSR2, { [weak self] in self?.askClaude(.proofread) }),
            (SIGWINCH, { [weak self] in self?.overlay.preview() }),
            (SIGHUP, { [weak self] in self?.askClaude(.rewrite) }),
        ]
        for (number, handler) in hooks {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler(handler: handler)
            source.resume()
            signalSources.append(source)
        }
    }

    private func log(_ s: String) {
        guard debug, s != lastLog else { return }
        lastLog = s
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("redpen.log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        handle.seekToEndOfFile()
        handle.write(Data((s + "\n---\n").utf8))
        try? handle.close()
    }
}
