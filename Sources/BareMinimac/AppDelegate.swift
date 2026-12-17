import AppKit
import BareMinimacCore
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = AppModel()
    private var statusItem: NSStatusItem!
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "leaf", accessibilityDescription: "Bare Minimac")
            button.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        model.bringToFront = { [weak self] in self?.showWindow() }

        #if DEBUG
        DebugLaunch.handle(model: model, show: { [weak self] in self?.showWindow() }, window: { [weak self] in self?.window })
        #endif
    }

    // Rebuild the menu each time it opens so titles reflect the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let busy = model.isBusy
        let free = NSMenuItem(title: busy ? "Working…" : "Free Up Resources…", action: #selector(freeUp), keyEquivalent: "")
        free.isEnabled = !busy
        menu.addItem(free)
        if model.lastReport != nil {
            menu.addItem(NSMenuItem(title: "Show Last Results", action: #selector(showResults), keyEquivalent: ""))
        }
        if !model.restoreItems.isEmpty {
            let count = model.restoreItems.count
            menu.addItem(NSMenuItem(title: "Restart \(count) Stopped Item\(count == 1 ? "" : "s")", action: #selector(restore), keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem(title: "Keep List…", action: #selector(showHome), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Bare Minimac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) {
            item.target = self
        }
    }

    @objc private func freeUp() {
        showWindow()
        model.scan()
    }

    @objc private func showResults() {
        model.showLastResults()
        showWindow()
    }

    @objc private func showHome() {
        model.reset()
        showWindow()
    }

    @objc private func restore() {
        model.restoreAll()
    }

    private func showWindow() {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 680, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Bare Minimac"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MainView(model: model))
            window.center()
            window.setFrameAutosaveName("BareMinimacMain")
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

#if DEBUG
/// Developer hooks for exercising the UI without clicking:
///   --scan               open the window and scan
///   --stop id1,id2,...   scan, select only these group ids, and run (for testing against throwaway targets)
///   --snapshot-dir DIR   write a PNG of the window each time a review or results screen appears
@MainActor
enum DebugLaunch {
    private static var observation: AnyCancellable?

    static func handle(model: AppModel, show: @escaping () -> Void, window: @escaping () -> NSWindow?) {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--snapshot-dir"), index + 1 < args.count {
            let directory = URL(fileURLWithPath: args[index + 1])
            observation = model.$phase.sink { phase in
                let name: String
                switch phase {
                case .review: name = "review"
                case .results: name = "results"
                case .idle: name = "idle"
                default: return
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    guard let view = window()?.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    // The cached rep has no window background; composite onto it so text is legible.
                    let image = NSImage(size: view.bounds.size)
                    image.lockFocus()
                    NSColor.windowBackgroundColor.setFill()
                    view.bounds.fill()
                    rep.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    image.unlockFocus()
                    guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
                    try? png.write(to: directory.appendingPathComponent("\(name).png"))
                }
            }
        }
        if args.contains("--scan") {
            show()
            model.scan()
        }
        if let index = args.firstIndex(of: "--stop"), index + 1 < args.count {
            let ids = Set(args[index + 1].split(separator: ",").map(String.init))
            show()
            model.scan()
            Task {
                while true {
                    try? await Task.sleep(for: .milliseconds(200))
                    if case let .review(result) = model.phase {
                        model.selection = ids.intersection(result.groups.map(\.id))
                        model.run(result)
                        return
                    }
                }
            }
        }
    }
}
#endif
