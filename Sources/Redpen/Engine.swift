import AppKit
import ApplicationServices

/// Per-app switches and word lists, stored in UserDefaults as string lists.
enum Settings {
    static let claudeApps = "claudeApps"      // bundle ids where Claude actions may send text to Claude
    static let excludedApps = "excludedApps"  // bundle ids where Redpen does nothing at all
    static let ignored = "ignored"            // exact words and phrases the user chose to ignore
    static let dictionary = "dictionary"      // lowercase words that are never spelling mistakes
    static let welcomed = "welcomed"
    static let british = "britishEnglish"     // Bool: British instead of American English
    static let corners = "counterCorners"     // [bundle id: corner number], see BadgeState.corner

    static var isBritish: Bool { UserDefaults.standard.bool(forKey: british) }
    static func corner(for bundle: String) -> Int {
        (UserDefaults.standard.dictionary(forKey: corners) as? [String: Int])?[bundle] ?? 0
    }
    static func moveCounter(in bundle: String) {
        var all = UserDefaults.standard.dictionary(forKey: corners) as? [String: Int] ?? [:]
        all[bundle] = (corner(for: bundle) + 1) % 4
        UserDefaults.standard.set(all, forKey: corners)
    }

    static func list(_ key: String) -> [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func contains(_ key: String, _ value: String) -> Bool { list(key).contains(value) }
    static func add(_ key: String, _ value: String) {
        if !contains(key, value) { UserDefaults.standard.set(list(key) + [value], forKey: key) }
    }
    static func toggle(_ key: String, _ value: String) {
        var values = list(key)
        if let i = values.firstIndex(of: value) { values.remove(at: i) } else { values.append(value) }
        UserDefaults.standard.set(values, forKey: key)
    }
}

/// Counts the fixes the user accepts, per day and category, so they can see which mistakes
/// they make most often. Stored on this Mac only.
enum LearningLog {
    struct Row: Identifiable {
        let category: String
        let count: Int
        let examples: [String]
        var id: String { category }
    }

    private static let countsKey = "logCounts"      // ["2026-11-11|Grammar": 3]
    private static let examplesKey = "logExamples"  // ["Grammar": ["has went → went"]]

    private static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func record(_ issue: Issue, _ replacement: String, on date: Date = Date()) {
        let category = issue.category.replacingOccurrences(of: "Claude · ", with: "")
        var counts = UserDefaults.standard.dictionary(forKey: countsKey) as? [String: Int] ?? [:]
        counts["\(day(date))|\(category)", default: 0] += 1
        UserDefaults.standard.set(counts, forKey: countsKey)
        var examples = UserDefaults.standard.dictionary(forKey: examplesKey) as? [String: [String]] ?? [:]
        let example = "\(issue.original.trimmingCharacters(in: .whitespacesAndNewlines)) → \(replacement.isEmpty ? "(removed)" : replacement)"
        examples[category] = Array(([example] + (examples[category] ?? []).filter { $0 != example }).prefix(3))
        UserDefaults.standard.set(examples, forKey: examplesKey)
    }

    /// Fixes in the last `days` days, most frequent category first.
    static func summary(days: Int, now: Date = Date()) -> [Row] {
        let counts = UserDefaults.standard.dictionary(forKey: countsKey) as? [String: Int] ?? [:]
        let examples = UserDefaults.standard.dictionary(forKey: examplesKey) as? [String: [String]] ?? [:]
        let cutoff = day(now.addingTimeInterval(-Double(days - 1) * 86_400))
        var totals: [String: Int] = [:]
        for (key, count) in counts {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] >= cutoff { totals[parts[1], default: 0] += count }
        }
        return totals.map { Row(category: $0.key, count: $0.value, examples: examples[$0.key] ?? []) }
            .sorted { ($0.count, $1.category) > ($1.count, $0.category) }
    }
}

/// Titles of the extra buttons on a card.
enum Action {
    static let explain = "Explain"
    static let addToDictionary = "Add to dictionary"
    static let fixAllSpelling = "Fix all spelling"
    static let applyAll = "Apply all"
    static let copy = "Copy"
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
    private var lastEdit = Date.distantPast
    /// In a terminal: the typing box of a chat tool, the only part that is checked. nil when
    /// the cursor is not in such a box.
    private var scope: NSRange?
    private var isTerminal = false

    /// The text of the typing box, or nil when there is none. The range is checked against the
    /// current text: a result from a background checker can arrive after the text has changed,
    /// and a range that is out of bounds must never reach `substring`.
    private var scopedText: String? {
        guard let scope, NSMaxRange(scope) <= (text as NSString).length else { return nil }
        return (text as NSString).substring(with: scope)
    }

    private var claudeAllowed: Bool { Settings.contains(Settings.claudeApps, app?.bundleIdentifier ?? "") }

    func start() {
        harper.onUpdate = { [weak self] in self?.recompute() }
        overlay.onApply = { [weak self] issue, replacement in self?.apply(issue, replacement) }
        overlay.onIgnore = { [weak self] issue in
            guard issue.kind != .rewrite else { return }  // "Dismiss" on a Rewrite result or notice
            Settings.add(Settings.ignored, issue.original)
            self?.recompute()
        }
        overlay.onAction = { [weak self] issue, action in self?.perform(action, on: issue) }
        overlay.onProofread = { [weak self] in self?.proofread() }
        overlay.onRewrite = { [weak self] goal in self?.rewrite(goal: goal) }
        overlay.onAllow = { [weak self] in
            if let id = self?.app?.bundleIdentifier { Settings.toggle(Settings.claudeApps, id) }
        }
        overlay.onScroll = { [weak self] in self?.scheduleUpdate(after: 0.25) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.scheduleUpdate() }
        // Safety net: some apps do not report every change, and nothing reports a layout shift.
        // ponytail: 1.5 s is a guess. Lengthen it if idle CPU matters, shorten it if underlines
        // are seen out of place for too long.
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.scheduleUpdate() }
        scheduleUpdate()
        installStatusHook()
        if debug { installTestHooks() }
    }

    private let started = Date()
    private var statusSource: DispatchSourceSignal?

    // The last state changes, as numbers and app names only. The status report prints them, so a
    // failure can be traced after the user has left the field where it happened.
    private var history: [String] = []
    private var lastNote = ""
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private func note(_ state: String) {
        guard state != lastNote else { return }
        lastNote = state
        history.append(Self.clock.string(from: Date()) + " " + state)
        // ponytail: 400 lines cover some minutes of typing. Write to a file if that is too short.
        if history.count > 400 { history.removeFirst(100) }
    }

    /// `kill -URG <pid>` writes the engine's state to $TMPDIR/redpen-status.txt. It works without
    /// debug mode and holds numbers only, never text, so a process that has stopped showing
    /// underlines can be inspected before it is restarted. SIGURG is ignored by default, so the
    /// signal is harmless for a build without this hook.
    private func installStatusHook() {
        signal(SIGURG, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGURG, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let front = NSWorkspace.shared.frontmostApplication
            let focused = focusedElement()
            let lines = [
                "uptimeHours=\(Int(Date().timeIntervalSince(self.started) / 3600)) trusted=\(AXIsProcessTrusted())",
                "front=\(front?.bundleIdentifier ?? "?") observerAlive=\(self.observer != nil) observesFront=\(self.observedPid == front?.processIdentifier)",
                "focusRole=\(focused?.string(kAXRoleAttribute) ?? "none") editable=\(focused.map(isEditableText) ?? false)"
                    + " valueLength=\(focused?.string(kAXValueAttribute).map { ($0 as NSString).length } ?? -1)",
                "hasField=\(self.element != nil) textLength=\((self.text as NSString).length) terminal=\(self.isTerminal)"
                    + " box=\(self.scope.map { "\($0)" } ?? "nil") issues=\(self.issues.count) busy=\(self.busy)",
                "secondsSinceTick=\(Int(Date().timeIntervalSince(self.lastTick))) pendingUpdate=\(self.pendingUpdate != nil)"
                    + " harperInstalled=\(HarperChecker.isInstalled)",
                "windows: " + NSApp.windows.map { "visible=\($0.isVisible) frame=\($0.frame)" }.joined(separator: " | "),
                "screens: " + NSScreen.screens.map { "\($0.frame)" }.joined(separator: " | "),
                "history:",
            ] + self.history
            try? lines.joined(separator: "\n").write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("redpen-status.txt"), atomically: true, encoding: .utf8)
        }
        source.resume()
        statusSource = source
    }

    // MARK: - Updates
    //
    // Redpen does not poll. The target app tells us when something changes (focus, text,
    // selection, window position), and each notification schedules one update.

    private var observer: AXObserver?
    private var observedPid: pid_t = 0
    private var observedElement: AXUIElement?
    private var pendingUpdate: DispatchWorkItem?
    private var pendingUpdateTime = Date.distantFuture
    private var lastTick = Date.distantPast

    /// Runs `tick` soon. Requests are merged: there is at most one pending update, and at most
    /// ten updates per second, however fast the notifications arrive while the user types.
    func scheduleUpdate(after delay: TimeInterval = 0.03) {
        let time = max(Date().addingTimeInterval(delay), lastTick.addingTimeInterval(0.1))
        if pendingUpdate != nil, pendingUpdateTime <= time { return }
        pendingUpdate?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pendingUpdate = nil
            self?.tick()
        }
        pendingUpdate = item
        pendingUpdateTime = time
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time.timeIntervalSinceNow), execute: item)
    }

    /// Listens to the accessibility notifications of one app.
    private func observe(_ app: NSRunningApplication?) {
        if let old = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode)
        }
        observer = nil
        observedElement = nil
        observedPid = app?.processIdentifier ?? 0
        guard let app, app.processIdentifier != getpid(), AXIsProcessTrusted() else { return }
        // A C callback cannot capture `self`, so it arrives through the context pointer.
        let callback: AXObserverCallback = { _, _, _, context in
            if let context { Unmanaged<Engine>.fromOpaque(context).takeUnretainedValue().scheduleUpdate() }
        }
        var created: AXObserver?
        guard AXObserverCreate(app.processIdentifier, callback, &created) == .success, let created else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                     kAXWindowMovedNotification, kAXWindowResizedNotification,
                     kAXValueChangedNotification, kAXSelectedTextChangedNotification] {
            AXObserverAddNotification(created, appElement, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
    }

    /// Some apps report text changes only to observers of the text field itself.
    private func observeField(_ el: AXUIElement) {
        guard let observer else { return }
        let names = [kAXValueChangedNotification, kAXSelectedTextChangedNotification]
        if let old = observedElement { names.forEach { AXObserverRemoveNotification(observer, old, $0 as CFString) } }
        names.forEach { AXObserverAddNotification(observer, el, $0 as CFString, Unmanaged.passUnretained(self).toOpaque()) }
        observedElement = el
    }

    // MARK: - Commands (button, keyboard shortcuts)

    /// A setting that affects the checkers changed: check the current text again.
    func settingsChanged() {
        harper.reset()
        recompute()
        harper.check(isTerminal ? scopedText ?? "" : text)
    }

    func proofread() { askClaude(.proofread) }
    func rewrite(goal: String? = nil) { askClaude(.rewrite(goal: goal)) }
    func nextIssue() { overlay.showNext() }

    /// Applies the first fix of the card on screen. With no card, it opens the next one.
    func acceptCurrent() {
        guard let issue = overlay.current, let fix = issue.replacements.first else { return overlay.showNext() }
        overlay.dismiss()
        apply(issue, fix)
    }

    private func tick() {
        lastTick = Date()
        if debug {
            // One line per update, so the update rate can be measured.
            let stamp = String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
            lastLog = ""
            log("tick \(stamp)")
        }
        app = NSWorkspace.shared.frontmostApplication
        let bundle = app?.bundleIdentifier ?? ""
        if app?.processIdentifier != observedPid || (observer == nil && AXIsProcessTrusted()) { observe(app) }
        let excluded = Settings.contains(Settings.excludedApps, bundle)
        // Terminals and code editors get no live checking (see `selectionOnlyApps`).
        // Debug aid: `debugLiveAll` reads terminals and code editors as normal fields, to inspect them.
        let selectionOnly = selectionOnlyApps.contains(bundle) && !UserDefaults.standard.bool(forKey: "debugLiveAll")
        let live = AXIsProcessTrusted() && !excluded && !selectionOnly
        let focused = live ? focusedElement() : nil
        guard let el = focused, isEditableText(el),
              let raw = el.string(kAXValueAttribute),
              // ponytail: a terminal reports its whole screen, and possibly history lines too, so
              // its limit is higher. Only the typing box is checked there, and that is short.
              (raw as NSString).length <= (terminalApps.contains(bundle) ? 500_000 : 20_000) else {
            element = nil
            text = ""
            scope = nil
            isTerminal = false
            issues = []
            suggestions = []
            fixQueue = []
            overlay.clear()
            note("app=\(bundle) no field: trusted=\(AXIsProcessTrusted()) excluded=\(excluded) selectionOnly=\(selectionOnly)"
                + " focusRole=\(focused?.string(kAXRoleAttribute) ?? "none")")
            if debug {
                log("no text field (trusted=\(AXIsProcessTrusted()), excluded=\(excluded), app=\(app?.bundleIdentifier ?? "?"))"
                    + " focus: \(focused.map(describe) ?? "none")")
            }
            return
        }
        // A terminal reports empty cells as NUL characters. As spaces they keep every offset.
        let value = raw.replacingOccurrences(of: "\0", with: " ")
        isTerminal = terminalApps.contains(bundle)
        let newScope = isTerminal
            ? terminalInputRange(in: value, caret: el.range(kAXSelectedTextRangeAttribute)?.location ?? -1) : nil
        let sameElement = element.map { CFEqual($0, el) } ?? false
        if !sameElement {
            suggestions = []  // Proofread results belong to one field
            fixQueue = []
            observeField(el)
            if debug {
                // The last lines of the field with letters and digits masked: shows the layout
                // (prompts, borders) without showing what the user wrote.
                let masked = value.components(separatedBy: "\n").suffix(14).map { line in
                    String(line.map { $0.isLetter || $0.isNumber ? "x" : $0 }.prefix(110))
                }.joined(separator: "\n")
                log("field: " + describe(el) + "\n" + dumpTree(el) + "visible=\(el.range(kAXVisibleCharacterRangeAttribute).map { "\($0)" } ?? "nil")"
                    + " caret=\(el.range(kAXSelectedTextRangeAttribute).map { "\($0)" } ?? "nil") length=\((value as NSString).length)\nmasked tail:\n" + masked)
            }
        }
        if !sameElement || value != text || newScope != scope {
            let oldBox = scopedText
            let changed = value != text
            element = el
            text = value
            scope = newScope
            // In a terminal, only a change inside the typing box is an edit by the user.
            if sameElement, isTerminal ? scopedText != oldBox : changed { lastEdit = Date() }
            recompute()
            harper.check(isTerminal ? scopedText ?? "" : value)  // asynchronous; calls recompute() again when done
            segmentsStale = true
        }
        if segmentsStale { refreshGeometry(el) }
        layout()
        continueFixAll()
        // Two things happen without a notification: the next step of "Fix all", and the
        // counter coming back one second after the last keystroke.
        let sinceEdit = Date().timeIntervalSince(lastEdit)
        if !fixQueue.isEmpty {
            scheduleUpdate(after: 0.3)
        } else if sinceEdit < 1 {
            scheduleUpdate(after: 1.05 - sinceEdit)
        }
    }

    // MARK: - Issues

    /// Rebuilds the issue list for the current text.
    func recompute() {
        func overlaps(_ ranges: [NSRange], _ issue: Issue) -> Bool {
            ranges.contains { NSIntersectionRange($0, issue.range).length > 0 }
        }
        // In a terminal only the typing box is checked. The rest of the screen is commands and
        // output, and it changes all the time while a chat tool works.
        var checked = text
        var offset = 0
        if isTerminal {
            guard let scope, let box = scopedText else {
                issues = []
                return scheduleUpdate()
            }
            checked = box
            offset = scope.location
        }
        var all = localIssues(in: checked)
        let fromHarper = harper.cached(checked)
        // Where both checkers flag the same words: Harper wins for grammar, because the macOS
        // grammar advice is weak. macOS wins for spelling, because its guesses are better.
        let harperGrammar = fromHarper.filter { $0.kind != .spelling }.map(\.range)
        all.removeAll { $0.kind == .grammar && overlaps(harperGrammar, $0) }
        for issue in fromHarper where !overlaps(all.map(\.range), issue) { all.append(issue) }

        // Leave out what is not English prose, and the words the user added to the dictionary.
        let skipped = skippedRanges(in: checked)
        let dictionary = Set(Settings.list(Settings.dictionary).map { $0.lowercased() })
        all.removeAll { overlaps(skipped, $0) || ($0.kind == .spelling && dictionary.contains($0.original.lowercased())) }

        // Proofread results are text pairs. They are located again after every edit, so their
        // underlines survive edits elsewhere and disappear once the flagged words change.
        // The checkers saw the box alone. The rest of the engine works with screen offsets.
        if offset > 0 {
            all = all.map { var issue = $0; issue.range.location += offset; return issue }
        }
        let style = locate(suggestions, in: checked, at: offset)
        // One underline per problem: a Claude suggestion replaces the local findings it covers.
        all.removeAll { overlaps(style.map(\.range), $0) }

        // Extra buttons on the cards of local findings.
        let fixableSpelling = all.filter { $0.kind == .spelling && !$0.replacements.isEmpty }.count
        let allowed = claudeAllowed
        all = all.map { issue in
            var issue = issue
            if issue.kind == .spelling {
                issue.actions.append(Action.addToDictionary)
                if fixableSpelling > 1, !issue.replacements.isEmpty { issue.actions.append(Action.fixAllSpelling) }
            }
            if allowed { issue.actions.append(Action.explain) }
            return issue
        }
        let ignored = Set(Settings.list(Settings.ignored))
        issues = (all + style).filter { !ignored.contains($0.original) }
        if debug {
            // Numbers only, so a finding that disappears can be traced to the stage that removed it.
            let paragraphs = checked.components(separatedBy: "\n")
            let odd = checked.unicodeScalars.filter { $0.value == 0x200B || $0.value == 0xFEFF || $0.value == 0xFFFC || $0.value == 0xA0 }.count
            let tail = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(12).map { line in
                String(line.map { $0.isLetter || $0.isNumber ? "x" : $0 }.prefix(100))
            }.joined(separator: "\n")
            log("masked tail (letters and digits hidden):\n" + tail)
            log("stages: macOS=\(localIssues(in: checked).count) harper=\(fromHarper.count) skippedRanges=\(skipped.count)"
                + " english=\(paragraphs.map { isEnglish($0) }) lengths=\(paragraphs.map { ($0 as NSString).length })"
                + " specialCharacters=\(odd) afterFilters=\(all.count) claude=\(style.count) final=\(issues.count)")
        }
        scheduleUpdate()  // draw the new list
    }

    private func perform(_ action: String, on issue: Issue) {
        switch action {
        case Action.addToDictionary:
            Settings.add(Settings.dictionary, issue.original.lowercased())
            recompute()
        case Action.fixAllSpelling:
            fixQueue = issues.filter { $0.kind == .spelling && !$0.replacements.isEmpty }
        case Action.applyAll:
            fixQueue = issues.filter { $0.kind == .style }
        case Action.explain:
            askClaude(.explain(flagged: issue.original, note: issue.message), about: issue)
        case Action.copy:
            guard let text = issue.replacements.first else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            notify("Copied. Paste it where you need it.")
        default:
            break
        }
    }

    // "Fix all" applies one fix per step. Each fix moves the text, so the next one must be
    // found again in the new text. Replacing the whole field at once would be faster, but it
    // would destroy formatting and @mentions in rich editors such as Slack.
    private var fixQueue: [Issue] = []
    private var lastFix = Date.distantPast

    private func continueFixAll() {
        guard !fixQueue.isEmpty, Date().timeIntervalSince(lastFix) > 0.6 else { return }
        let next = fixQueue.removeFirst()
        guard let current = issues.first(where: {
            $0.kind == next.kind && $0.original == next.original && $0.replacements.first == next.replacements.first
        }), let fix = current.replacements.first else { return }
        lastFix = Date()
        apply(current, fix)
    }

    // MARK: - Claude, on demand

    /// Sends text to Claude: the sentence around `issue` for Explain, otherwise the selection,
    /// or the whole field when nothing is selected. This is the only place where text leaves
    /// the Mac, and it runs only after a click or a keyboard shortcut.
    private func askClaude(_ mode: ClaudeMode, about issue: Issue? = nil) {
        guard !busy else { return }
        guard let el = element else { return askClaudeAboutSelection(mode) }
        guard claudeAllowed else {
            return notify("Claude is not allowed in \(app?.localizedName ?? "this app"). Allow it from the Redpen button or the menu bar.")
        }
        let input: String
        if let issue {
            let ns = text as NSString
            guard NSMaxRange(issue.range) <= ns.length else { return }
            let sentence = ns.substring(with: ns.paragraphRange(for: issue.range))
            input = String(sentence.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        } else {
            let selection = el.string(kAXSelectedTextAttribute) ?? ""
            if !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                input = selection
            } else if isTerminal {
                guard let box = scopedText else { return notify("Type in the chat box first, or select the text.") }
                input = box
            } else {
                input = text
            }
        }
        guard (input as NSString).length <= 6000 else {
            return notify("This text is too long for one request. Select a part of it first.")
        }
        busy = true
        scheduleUpdate()  // show the spinner
        claude.run(mode, input) { [weak self] result in
            guard let self else { return }
            self.busy = false
            self.scheduleUpdate()
            // The answer belongs to the field it was requested for.
            guard let current = self.element, CFEqual(current, el) else { return }
            let found: [Suggestion]
            switch result {
            case .failure(let failure):
                self.lastClaudeError = failure.message
                return self.notify(failure.message)
            case .success(let suggestions):
                self.lastClaudeError = nil
                found = suggestions
            }
            switch mode {
            case .proofread:
                self.suggestions = found
                self.recompute()
                let count = self.issues.filter { $0.kind == .style }.count
                self.present(Issue(
                    kind: .rewrite, range: NSRange(), original: "", category: "Claude · Proofread",
                    message: count == 0
                        ? "Claude found nothing to improve. Nice work."
                        : "Claude has \(count) suggestion\(count == 1 ? "" : "s"). Point at a blue underline to see the fix and a tip.",
                    replacements: [], actions: count > 1 ? [Action.applyAll] : []), mode: .pinned)
            case .rewrite:
                guard let rewrite = found.first else { return }
                self.present(Issue(kind: .rewrite, range: NSRange(), original: input,
                                   category: "Claude · Rewrite", message: rewrite.reason,
                                   tips: rewrite.tip?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? [],
                                   replacements: [rewrite.replacement]), mode: .modal)
            case .explain:
                guard let issue, let answer = found.first else { return }
                // The same finding, now with a teacher's explanation and a rule to remember.
                self.present(Issue(kind: issue.kind, range: issue.range, original: issue.original,
                                   category: issue.category, message: answer.reason,
                                   tips: answer.tip.map { [$0] } ?? [], replacements: issue.replacements), mode: .pinned)
            }
        }
    }

    // MARK: - Selection mode
    //
    // Where Redpen cannot read a text field (a terminal, a code editor, or any app it does not
    // support), the keyboard shortcuts still work: they take the selected text through the
    // clipboard, and the answer can be pasted over the selection or copied.

    private var selectionTarget: pid_t = 0

    private func askClaudeAboutSelection(_ mode: ClaudeMode) {
        guard let target = app, target.processIdentifier != getpid() else { return }
        let name = target.localizedName ?? "this app"
        guard !Settings.contains(Settings.excludedApps, target.bundleIdentifier ?? "") else {
            return notify("Redpen is turned off in \(name).")
        }
        guard claudeAllowed else {
            return notify("Claude is not allowed in \(name). Allow it from the Redpen menu in the menu bar.")
        }
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        let before = pasteboard.changeCount
        busy = true
        // Wait until the shortcut's own keys are released, then copy the selection.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            press(8)  // Cmd+C
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                let copied = pasteboard.changeCount != before ? pasteboard.string(forType: .string) : nil
                pasteboard.clearContents()
                if let saved { pasteboard.setString(saved, forType: .string) }
                let input = copied?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !input.isEmpty, (input as NSString).length <= 6000 else {
                    self.busy = false
                    return self.notify(input.isEmpty ? "Select the text first, then press the shortcut again."
                                                     : "This text is too long for one request. Select a smaller part.")
                }
                self.notify("Asking Claude…")
                var proofreading = false
                if case .proofread = mode { proofreading = true }
                // There are no underlines here, so Proofread also returns the whole corrected text.
                let request = proofreading ? ClaudeMode.rewrite(goal: "correct only the mistakes and change as little as possible") : mode
                self.claude.run(request, input) { result in
                    self.busy = false
                    switch result {
                    case .failure(let failure):
                        self.lastClaudeError = failure.message
                        self.notify(failure.message)
                    case .success(let found):
                        self.lastClaudeError = nil
                        guard let answer = found.first else { return }
                        self.selectionTarget = target.processIdentifier
                        self.present(Issue(kind: .rewrite, range: NSRange(), original: input,
                                           category: proofreading ? "Claude · Proofread" : "Claude · Rewrite",
                                           message: answer.reason,
                                           tips: answer.tip?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? [],
                                           replacements: [answer.replacement], actions: [Action.copy]), mode: .modal)
                    }
                }
            }
        }
    }

    private func notify(_ message: String) {
        present(Issue(kind: .rewrite, range: NSRange(), original: "", category: "Redpen", message: message, replacements: []),
                mode: .pinned)
    }

    private func present(_ issue: Issue, mode: PopupMode) {
        // Without a text field, the card is not tied to one and must survive the next update.
        overlay.present(issue, mode: mode, floating: element == nil)
        if debug { log("presented: [\(issue.category)] \(issue.message.debugDescription) tips=\(issue.tips) actions=\(issue.actions) -> \(issue.replacements)") }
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

        // The button needs text to work on, and it stays out of the way while the user types.
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!isTerminal || scope != nil)
        let typing = !busy && Date().timeIntervalSince(lastEdit) < 1
        overlay.updateBadge(hasText && !typing && !clip.isInfinite && !clip.isEmpty
            ? BadgeState(anchor: clip, busy: busy, allowed: claudeAllowed, appName: app?.localizedName ?? "this app",
                         count: issues.count, corner: Settings.corner(for: app?.bundleIdentifier ?? ""))
            : nil)
        // A terminal's length changes with every line of program output, which would flood the history.
        note("app=\(app?.bundleIdentifier ?? "?") length=\(isTerminal ? "-" : "\((text as NSString).length)") box=\(scope.map { "\($0.length)" } ?? "-")"
            + " issues=\(issues.count) marks=\(marks.count)"
            + " counter=\(!hasText ? "noText" : typing ? "typing" : clip.isInfinite || clip.isEmpty ? "noClip" : "shown")"
            + " positions=\(useSegments ? "segments:\(segments.count)" : "native")")

        if debug {
            log("app=\(app?.bundleIdentifier ?? "?") claude=\(claudeAllowed) busy=\(busy)"
                + " segments=\(useSegments ? "\(segments.count)" : "native")\n"
                + "text=\(text.debugDescription)\nclip=\(clip) issues=\(issues.count)\n"
                + marks.map { "\($0.issue.kind) [\($0.issue.category)] \"\($0.issue.original)\" -> \($0.issue.replacements) tips=\($0.issue.tips) actions=\($0.issue.actions) \($0.rects)" }.joined(separator: "\n"))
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
        LearningLog.record(issue, replacement)
        if isTerminal { return applyInTerminal(issue, replacement, in: el) }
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
        guard let el = element else {
            // Selection mode: the text came through the clipboard, and it goes back the same way.
            // In an editor, pasting replaces the selection. In a terminal, it types at the prompt.
            if app?.processIdentifier == selectionTarget { paste(replacement) }
            return
        }
        if isTerminal { return replaceTerminalInput(issue, replacement, in: el) }
        guard let focused = focusedElement(), CFEqual(focused, el) else { return }
        if el.string(kAXSelectedTextAttribute) == issue.original {
            paste(replacement)  // the selection that was rewritten is still active
        } else if el.string(kAXValueAttribute) == issue.original {
            press(0)  // Cmd+A
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { paste(replacement) }
        } else {
            notify("The text changed after the request, so nothing was replaced.")
        }
    }

    // MARK: - Writing in a terminal
    //
    // A terminal's text cannot be changed through the Accessibility API. The only way in is the
    // keyboard, so a fix is typed: move the cursor, delete, paste.

    private func keys(_ code: CGKeyCode, _ count: Int) {
        for _ in 0..<count {
            press(code, flags: [])
            usleep(4_000)
        }
    }

    private func applyInTerminal(_ issue: Issue, _ replacement: String, in el: AXUIElement) {
        guard NSMaxRange(issue.range) <= (text as NSString).length else { return }
        let line = (text as NSString).lineRange(for: issue.range)
        // Cursor distance equals text distance only within one screen line.
        guard let caret = el.range(kAXSelectedTextRangeAttribute).map({ terminalCaret(in: text, reported: $0.location) }),
              caret.location >= line.location, caret.location <= NSMaxRange(line) else {
            return notify("Move the cursor to the line with these words, then apply the fix again.")
        }
        let distance = caret.location + caret.overshoot - NSMaxRange(issue.range)
        keys(distance >= 0 ? 123 : 124, abs(distance))  // left or right arrow, to the end of the words
        keys(51, issue.range.length)                    // delete them
        usleep(30_000)
        if !replacement.isEmpty { paste(replacement) }
        // Put the cursor back where the user was typing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { if distance > 0 { self.keys(124, distance) } }
    }

    private func replaceTerminalInput(_ issue: Issue, _ replacement: String, in el: AXUIElement) {
        guard let scope, let caret = el.range(kAXSelectedTextRangeAttribute).map({ terminalCaret(in: text, reported: $0.location) }),
              scopedText == issue.original,
              !issue.original.contains("\n"), caret.location == NSMaxRange(scope) else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(replacement, forType: .string)
            return notify("Redpen can replace the text only when it is on one line and the cursor is at its end. The new text is copied, so you can paste it.")
        }
        keys(51, scope.length + caret.overshoot)  // the trailing spaces too
        usleep(30_000)
        paste(replacement)
    }

    // MARK: - Debugging

    // `defaults write local.redpen debug -bool true` logs every state change to $TMPDIR/redpen.log,
    // saves pictures of the cards to $TMPDIR/redpen-*.png, and enables test hooks:
    //   kill -USR1  <pid>   apply the pinned or modal card on screen, or else the first available fix
    //   kill -USR2  <pid>   Proofread
    //   kill -HUP   <pid>   Rewrite
    //   kill -WINCH <pid>   show sample cards and step through the button's menus
    //   kill -INFO  <pid>   Explain the first local finding
    //   kill -ALRM  <pid>   Fix all spelling
    //   kill -PROF  <pid>   move the keyboard focus to the first text area of the front window
    private let debug = UserDefaults.standard.bool(forKey: "debug")
    private var signalSources: [DispatchSourceSignal] = []
    private var lastLog = ""

    private func installTestHooks() {
        let hooks: [(Int32, () -> Void)] = [
            (SIGUSR1, { [weak self] in
                guard let self else { return }
                if let shown = self.overlay.presented, let first = shown.replacements.first {
                    self.overlay.dismiss()
                    self.apply(shown, first)
                } else if let issue = self.issues.first(where: { !$0.replacements.isEmpty }) {
                    self.apply(issue, issue.replacements[0])
                }
            }),
            (SIGUSR2, { [weak self] in self?.proofread() }),
            (SIGHUP, { [weak self] in self?.rewrite() }),
            (SIGWINCH, { [weak self] in self?.overlay.preview() }),
            (SIGPROF, { [weak self] in
                // Moves the keyboard focus to the first text area of the front window, as a click would.
                guard let self, let pid = self.app?.processIdentifier else { return }
                func find(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
                    if el.string(kAXRoleAttribute) == kAXTextAreaRole { return el }
                    guard depth < 16 else { return nil }
                    for child in el.children.prefix(40) { if let found = find(child, depth + 1) { return found } }
                    return nil
                }
                let window = AXUIElementCreateApplication(pid).element(kAXFocusedWindowAttribute)
                if let area = window.flatMap({ find($0, 0) }) {
                    area.set(kAXFocusedAttribute, kCFBooleanTrue)
                    self.log("focus hook: " + describe(area) + "\n" + dumpTree(area)
                        + "selection settable: \(area.select(NSRange(location: 0, length: 3)))")
                } else {
                    self.log("focus hook: no text area in the front window")
                }
            }),
            (SIGXCPU, { [weak self] in
                // Types a sample sentence, as the keyboard would. Only into a terminal or code
                // editor, so a test can never type into a chat or a document by accident.
                let bundle = self?.app?.bundleIdentifier ?? ""
                let claudeApp = bundle.hasPrefix("com.anthropic")
                guard let self, selectionOnlyApps.contains(bundle) || terminalApps.contains(bundle) || claudeApp else { return }
                let source = CGEventSource(stateID: .combinedSessionState)
                let sample = "I has went to teh store and buyed three apple"
                if claudeApp {
                    // In the Claude app's prompt box the sample is removed again after 4 seconds.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        for _ in sample { press(51, flags: []); usleep(8_000) }
                    }
                }
                for character in sample {
                    for down in [true, false] {
                        let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                        var units = Array(String(character).utf16)
                        event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                        event?.post(tap: .cghidEventTap)
                    }
                    usleep(12_000)
                }
            }),
            (SIGVTALRM, { [weak self] in
                // Probe: what the terminals and the Claude app report, without bringing them to
                // the front. Numbers only, never the text.
                for running in NSWorkspace.shared.runningApplications {
                    let bundle = running.bundleIdentifier ?? ""
                    guard terminalApps.contains(bundle) || bundle.hasPrefix("com.anthropic") else { continue }
                    let appElement = AXUIElementCreateApplication(running.processIdentifier)
                    appElement.set("AXManualAccessibility", kCFBooleanTrue)
                    let started = Date()
                    let el = appElement.element(kAXFocusedUIElementAttribute)
                    let value = el?.string(kAXValueAttribute)?.replacingOccurrences(of: "\0", with: " ")
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    let caret = el?.range(kAXSelectedTextRangeAttribute)?.location ?? -1
                    let box = value.flatMap { terminalInputRange(in: $0, caret: caret) }
                    self?.log("probe \(bundle): role=\(el?.string(kAXRoleAttribute) ?? "none") length=\(value.map { "\(($0 as NSString).length)" } ?? "nil")"
                        + " lines=\(value?.components(separatedBy: "\n").count ?? 0) caret=\(caret) readMs=\(ms) box=\(box.map { "\($0)" } ?? "nil")")
                    if el == nil {
                        // A background web app reports no focus. Look for its text fields instead.
                        var nodes = 0
                        var found: [String] = []
                        func walk(_ node: AXUIElement, _ depth: Int) {
                            nodes += 1
                            let role = node.string(kAXRoleAttribute) ?? "?"
                            if role == kAXTextAreaRole || role == kAXTextFieldRole {
                                found.append("\(role) depth=\(depth) length=\(node.string(kAXValueAttribute).map { ($0 as NSString).length } ?? -1)"
                                    + " editableAncestor=\(node.element("AXHighestEditableAncestor") != nil) frame=\(node.frame.map { "\($0)" } ?? "nil")")
                            }
                            guard depth < 40, nodes < 4000 else { return }
                            for child in node.children { walk(child, depth + 1) }
                        }
                        let windows = appElement.raw(kAXWindowsAttribute) as? [AXUIElement] ?? []
                        windows.forEach { walk($0, 0) }
                        let walkMs = Int(Date().timeIntervalSince(started) * 1000)
                        self?.log("probe \(bundle) tree: windows=\(windows.count) nodes=\(nodes) walkMs=\(walkMs)\n" + found.joined(separator: "\n"))
                    }
                    // The lines around the cursor, with letters and digits masked.
                    guard let value, caret >= 0, caret <= (value as NSString).length else { continue }
                    let before = (value as NSString).substring(to: caret).components(separatedBy: "\n")
                    let all = value.components(separatedBy: "\n")
                    let row = before.count - 1
                    let context = all[max(0, row - 8)...min(all.count - 1, row + 5)].enumerated().map { i, line in
                        (max(0, row - 8) + i == row ? "→" : " ") + String(line.map { $0.isLetter || $0.isNumber ? "x" : $0 }.prefix(100))
                    }.joined(separator: "\n")
                    self?.log("probe context (cursor column \(before.last.map { ($0 as NSString).length } ?? -1)):\n" + context)
                }
            }),
            (SIGALRM, { [weak self] in
                guard let self, let issue = self.issues.first(where: { $0.actions.contains(Action.fixAllSpelling) }) else { return }
                self.perform(Action.fixAllSpelling, on: issue)
            }),
            (SIGINFO, { [weak self] in
                guard let self, let issue = self.issues.first(where: { $0.actions.contains(Action.explain) }) else { return }
                self.perform(Action.explain, on: issue)
            }),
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
