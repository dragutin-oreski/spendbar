import AppKit
import SpendBarCore
import SwiftUI
import WidgetKit

/// Owns the poller for the life of the app. Built once, on the main actor, at first access.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let poller: Poller
    let loadError: String?

    private init() {
        var config = AccountsConfig(accounts: [])
        var loadError: String?
        do {
            config = try AccountsStore.load()
        } catch {
            loadError = "accounts.json: \(error)"
        }
        self.loadError = loadError
        let poller = Poller(accounts: config.accounts, fetcher: LiveUsageFetcher(config: config), history: HistoryStore())
        let seconds = UserDefaults.standard.integer(forKey: "refreshIntervalSeconds")
        if seconds >= 60 { poller.setInterval(TimeInterval(seconds)) }
        self.poller = poller
        poller.onUpdate = { [publisher = WidgetPublisher()] poller in publisher.publish(poller) }
        poller.start()
    }
}

/// Writes the widget snapshot after each poll and asks WidgetKit to redraw, throttled to respect
/// the reload budget: at once when a severity band changes, otherwise at most every 10 minutes.
@MainActor
final class WidgetPublisher {
    private var lastReload: Date = .distantPast
    private var lastBands: [String: UsageLevel] = [:]

    func publish(_ poller: Poller) {
        let now = Date()
        let snapshot = WidgetSnapshot.make(from: poller.orderedStates, at: now)
        do {
            try WidgetSnapshotStore.write(snapshot, to: WidgetSnapshotStore.appSideURL())
        } catch {
            NSLog("SpendBar: widget snapshot not written: \(error)")
            return
        }
        var bands: [String: UsageLevel] = [:]
        for a in snapshot.accounts {
            if let p = a.tightestPercent { bands[a.id] = UsageLevel(percent: p, thresholds: a.tightestIsScoped ? .scoped : .standard) }
        }
        let bandChanged = bands != lastBands
        if bandChanged || now.timeIntervalSince(lastReload) >= 600 {
            WidgetCenter.shared.reloadAllTimelines()
            lastReload = now
            lastBands = bands
        }
    }
}

@main
struct SpendBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            PanelView(poller: AppModel.shared.poller)
        } label: {
            MenuBarLabel(poller: AppModel.shared.poller)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Belt and braces with LSUIElement: keeps the Dock icon away even when run as a bare binary.
        NSApplication.shared.setActivationPolicy(.accessory)

        // Dev aid: `SpendBar --snapshot out.png` polls once, renders the panel to a PNG, and exits.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let path = args[i + 1]
            Task { @MainActor in
                let model = AppModel.shared
                model.poller.stop()
                await model.poller.refreshAll()
                let ok = PanelSnapshot.write(PanelView(poller: model.poller), to: path)
                    && PanelSnapshot.write(MenuBarLabel(poller: model.poller).padding(4), to: path.replacingOccurrences(of: ".png", with: "-label.png"), width: nil)
                FileHandle.standardError.write(Data("snapshot \(ok ? "written" : "FAILED"): \(path)\n".utf8))
                exit(ok ? 0 : 1)
            }
        }
    }
}

@MainActor
enum PanelSnapshot {
    static func write<V: View>(_ view: V, to path: String, width: CGFloat? = Theme.panelWidth) -> Bool {
        let renderer = ImageRenderer(content: view.frame(width: width).background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        guard let cg = renderer.cgImage else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return FileManager.default.createFile(atPath: path, contents: png)
    }
}
