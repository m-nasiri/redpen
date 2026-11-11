import AppKit
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let engine = Engine()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "✎"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        // Shows the system prompt for the Accessibility permission on first launch.
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        engine.start()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !AXIsProcessTrusted() {
            add("Grant Accessibility permission…", #selector(openSettings), to: menu)
        }
        // A status item menu does not activate Redpen, so the frontmost app is still the one
        // the user was working in.
        if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier {
            let name = app.localizedName ?? id
            add("Allow Claude in \(name)", #selector(toggleList(_:)), to: menu,
                on: Settings.contains(Settings.claudeApps, id), value: [Settings.claudeApps, id])
            add("Turn Redpen off in \(name)", #selector(toggleList(_:)), to: menu,
                on: Settings.contains(Settings.excludedApps, id), value: [Settings.excludedApps, id])
            menu.addItem(.separator())
        }
        // Problems are shown here, so "no underline" is never confused with "checker is broken".
        if !HarperChecker.isInstalled {
            menu.addItem(withTitle: "Harper is not installed: grammar checks are limited", action: nil, keyEquivalent: "")
        }
        if let error = engine.lastClaudeError {
            menu.addItem(withTitle: String(error.prefix(90)), action: nil, keyEquivalent: "")
        }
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

    @objc private func openSettings() {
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
