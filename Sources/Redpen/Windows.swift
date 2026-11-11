import SwiftUI

/// Opens the app's regular windows. Redpen is a menu bar app, so it must become active first.
enum Windows {
    private static var open: [String: NSWindow] = [:]

    static func show<Content: View>(_ title: String, _ content: Content) {
        let window = open[title] ?? {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = title
            w.isReleasedWhenClosed = false
            open[title] = w
            return w
        }()
        // New content on every open, so the numbers and lists are current.
        window.contentView = NSHostingView(rootView: content)
        window.setContentSize(window.contentView?.fittingSize ?? NSSize(width: 440, height: 400))
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Debug aid: save a picture of the window, so its design can be checked without screen recording.
        if UserDefaults.standard.bool(forKey: "debug") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let view = window.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: image)
                let name = "redpen-window-\(title.lowercased().filter(\.isLetter)).png"
                try? image.representation(using: .png, properties: [:])?
                    .write(to: FileManager.default.temporaryDirectory.appendingPathComponent(name))
            }
        }
    }
}

// MARK: - Settings

/// A list of words or app identifiers, edited as plain text with one entry per line.
private struct ListEditor: View {
    let title: String
    let hint: String
    let key: String
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 96)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
        }
        .onAppear { text = Settings.list(key).joined(separator: "\n") }
        .onChange(of: text) { new in
            let entries = new.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            UserDefaults.standard.set(entries, forKey: key)
        }
    }
}

private struct ShortcutList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Hotkeys.list, id: \.keys) { shortcut in
                HStack(spacing: 12) {
                    Text(shortcut.keys)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.15)))
                        .frame(width: 64, alignment: .leading)
                    Text(shortcut.action)
                }
            }
        }
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            VStack(alignment: .leading, spacing: 14) {
                ListEditor(title: "Dictionary",
                           hint: "Words that are never flagged as spelling mistakes, such as names and work terms. One per line.",
                           key: Settings.dictionary)
                ListEditor(title: "Ignored",
                           hint: "Words and phrases you chose to ignore. Delete a line to have it flagged again.",
                           key: Settings.ignored)
            }
            .padding(16)
            .tabItem { Label("Words", systemImage: "character.book.closed") }

            VStack(alignment: .leading, spacing: 14) {
                ListEditor(title: "Claude is allowed in",
                           hint: "Apps where Proofread, Rewrite, and Explain may send your text to Claude. One bundle identifier per line. The menu bar icon adds the app you are using.",
                           key: Settings.claudeApps)
                ListEditor(title: "Redpen is off in",
                           hint: "Apps where Redpen does not read or check anything.",
                           key: Settings.excludedApps)
            }
            .padding(16)
            .tabItem { Label("Apps", systemImage: "square.grid.2x2") }

            VStack(alignment: .leading, spacing: 14) {
                Text("Keyboard shortcuts").font(.headline)
                ShortcutList()
                Text("The shortcuts work in every app while a text field has focus.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .frame(width: 460, height: 400)
        .padding(8)
    }
}

// MARK: - Learning log

struct LearningView: View {
    @State private var days = 7

    var body: some View {
        let rows = LearningLog.summary(days: days)
        let most = rows.map(\.count).max() ?? 1
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $days) {
                Text("Last 7 days").tag(7)
                Text("Last 30 days").tag(30)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if rows.isEmpty {
                Text("No fixes yet. Each fix you accept is counted here, so you can see which mistakes you make most often and what to practice.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            } else {
                Text("\(rows.map(\.count).reduce(0, +)) fixes. Your most frequent mistake type is at the top.")
                    .font(.subheadline).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(rows) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(row.category).font(.headline)
                                    Spacer()
                                    Text("\(row.count)").font(.headline).monospacedDigit()
                                }
                                GeometryReader { geometry in
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color.accentColor)
                                        .frame(width: max(6, geometry.size.width * CGFloat(row.count) / CGFloat(most)))
                                }
                                .frame(height: 6)
                                ForEach(row.examples, id: \.self) { example in
                                    Text(example).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            Text("Counted on this Mac only. Nothing is sent anywhere.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 420, height: 440)
    }
}

// MARK: - Welcome guide

private struct Line: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

struct WelcomeView: View {
    @State private var trusted = AXIsProcessTrusted()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private func step(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundColor(.accentColor).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func legend(_ color: Color, _ dash: [CGFloat], _ text: String) -> some View {
        HStack(spacing: 8) {
            Line().stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dash)).frame(width: 34, height: 6)
            Text(text).font(.callout)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Welcome to Redpen").font(.largeTitle.bold())
            Text("Redpen checks your writing in any app and helps you improve your English.")
                .foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 12) {
                Image(systemName: trusted ? "checkmark.circle.fill" : "lock.circle")
                    .font(.title2).foregroundColor(trusted ? .green : .orange).frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(trusted ? "Accessibility permission is granted" : "Grant the Accessibility permission").font(.headline)
                    Text("Redpen needs it to read the text field you are typing in and to apply fixes.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !trusted {
                        Button("Open System Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                        }
                    }
                }
            }

            step("text.cursor", "Type as usual",
                 "Mistakes get an underline. Point at one to see what is wrong, the rule to remember, and the fix.")
            VStack(alignment: .leading, spacing: 5) {
                legend(.red, [], "Spelling")
                legend(.orange, [0.1, 5], "Grammar, word choice, punctuation")
                legend(.blue, [6, 4], "Suggestions from Claude")
            }
            .padding(.leading, 42)

            step("wand.and.stars", "Ask Claude when you want more",
                 "Click the round counter at the text field for Proofread and Rewrite. Your text goes to Claude only when you click, and only in apps you allow. All other checks run on this Mac.")
            step("chart.bar", "See what to practice",
                 "“Your progress” in the menu bar counts the fixes you accept, by mistake type.")

            HStack {
                Spacer()
                Button("Start writing") {
                    UserDefaults.standard.set(true, forKey: Settings.welcomed)
                    NSApp.keyWindow?.close()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(26)
        .frame(width: 500)
        .onReceive(timer) { _ in trusted = AXIsProcessTrusted() }
    }
}
