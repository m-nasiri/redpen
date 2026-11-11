import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let engine = Engine()
    private let hotkeys = Hotkeys()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var shortcutsFailed = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Debug aid: `defaults write local.redpen debugDark -bool true` forces dark mode,
        // so the saved pictures of the cards can be checked in both appearances.
        if UserDefaults.standard.bool(forKey: "debugDark") { NSApp.appearance = NSAppearance(named: .darkAqua) }

        // A template symbol follows the menu bar's light and dark appearance.
        statusItem.button?.image = NSImage(systemSymbolName: "pencil.and.outline", accessibilityDescription: "Redpen")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        installEditMenu()

        let registered = [
            hotkeys.register(kVK_ANSI_P) { [weak self] in self?.engine.proofread() },
            hotkeys.register(kVK_ANSI_R) { [weak self] in self?.engine.rewrite() },
            hotkeys.register(kVK_ANSI_N) { [weak self] in self?.engine.nextIssue() },
            hotkeys.register(kVK_ANSI_A) { [weak self] in self?.engine.acceptCurrent() },
        ]
        // Registration fails when another app already owns the shortcut. The menu says so.
        shortcutsFailed = registered.contains(false)

        engine.start()
        // Debug aid: `defaults write local.redpen debugWindows -bool true` opens every window at
        // launch, so their pictures are saved (see Windows.show).
        if UserDefaults.standard.bool(forKey: "debugWindows") {
            try? "shortcuts registered: \(registered)".write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("redpen-hotkeys.txt"), atomically: true, encoding: .utf8)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.showSettings() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { self.showProgress() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.showWelcome() }
            return
        }
        if UserDefaults.standard.bool(forKey: Settings.welcomed) {
            // Shows the system prompt for the Accessibility permission if it is missing.
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        } else {
            showWelcome()  // the guide explains the permission before the system asks for it
        }
    }

    /// Cut, copy, paste, and undo work in a text field only through a main menu's key equivalents.
    /// A menu bar app has no visible main menu, but the settings window still needs these.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(item)
        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !AXIsProcessTrusted() {
            add("Grant Accessibility permission…", #selector(openAccessibility), to: menu)
        }
        // A status item menu does not activate Redpen, so the frontmost app is still the one
        // the user was working in.
        if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
           id != Bundle.main.bundleIdentifier {
            let name = app.localizedName ?? id
            add("Allow Claude in \(name)", #selector(toggleList(_:)), to: menu,
                on: Settings.contains(Settings.claudeApps, id), value: [Settings.claudeApps, id])
            add("Turn Redpen off in \(name)", #selector(toggleList(_:)), to: menu,
                on: Settings.contains(Settings.excludedApps, id), value: [Settings.excludedApps, id])
            add("Move the counter to the next corner in \(name)", #selector(moveCounter(_:)), to: menu, value: [id])
            menu.addItem(.separator())
        }
        add("British English", #selector(toggleBritish), to: menu, on: Settings.isBritish)
        // Problems are shown here, so "no underline" is never confused with "checker is broken".
        if !HarperChecker.isInstalled {
            menu.addItem(withTitle: "Harper is not installed: grammar checks are limited", action: nil, keyEquivalent: "")
        }
        if shortcutsFailed {
            menu.addItem(withTitle: "A keyboard shortcut is already used by another app", action: nil, keyEquivalent: "")
        }
        if let error = engine.lastClaudeError {
            menu.addItem(withTitle: String(error.prefix(90)), action: nil, keyEquivalent: "")
        }
        add("Your progress…", #selector(showProgress), to: menu)
        add("Settings…", #selector(showSettings), to: menu)
        add("Welcome guide…", #selector(showWelcome), to: menu)
        add("Start at login", #selector(toggleLogin), to: menu, on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Redpen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private func add(_ title: String, _ action: Selector, to menu: NSMenu, on: Bool = false, value: [String]? = nil) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = on ? .on : .off
        item.representedObject = value
    }

    @objc private func toggleList(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        Settings.toggle(pair[0], pair[1])
    }

    @objc private func moveCounter(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? [String])?.first else { return }
        Settings.moveCounter(in: id)
        engine.scheduleUpdate()
    }

    @objc private func toggleBritish() {
        UserDefaults.standard.set(!Settings.isBritish, forKey: Settings.british)
        engine.settingsChanged()
    }

    @objc private func showProgress() { Windows.show("Your progress", LearningView()) }
    @objc private func showSettings() { Windows.show("Redpen Settings", SettingsView()) }
    @objc private func showWelcome() { Windows.show("Welcome", WelcomeView()) }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Redpen: could not change the login item: \(error)")
        }
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

let args = CommandLine.arguments
if args.contains("--selftest") {
    selftest()
    exit(0)
}
if let i = args.firstIndex(of: "--check"), args.indices.contains(i + 1) {
    // Debug aid: print what the local tier finds, without any Accessibility access.
    for issue in localIssues(in: args[i + 1]) {
        print("\(issue.kind) \(issue.range.location)+\(issue.range.length) \"\(issue.original)\" -> \(issue.replacements) (\(issue.message))")
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
let delegate = AppDelegate()
app.delegate = delegate
app.run()
