import AppKit
import Foundation
import WidgetKit

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var timer: Timer?
    private var sotaTimer: Timer?
    private var statusItem: NSStatusItem?
    private let pumpQueue = DispatchQueue(label: "ru.romanovgleb.llu.pump", qos: .utility)
    private let sotaQueue = DispatchQueue(label: "ru.romanovgleb.llu.sota", qos: .utility)
    private var pumpRunning = false

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupSotaStatusItem()
        SotaPickerController.shared.onCountryChanged = { [weak self] active, resolved in
            self?.applyTrayTitle(active: active, resolved: resolved)
        }
        refreshSotaTray()
        refresh()

        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        sotaTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.refreshSotaTray()
        }
    }

    private func setupSotaStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.target = self
            btn.action = #selector(handleTrayClick(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
            btn.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
            btn.title = ".."
            btn.toolTip = "Sota VPN — клик для выбора страны"
        }
        self.statusItem = item
    }

    @objc private func handleTrayClick(_ sender: Any?) {
        let anchorRect = statusItem?.button?.window?.frame
        SotaPickerController.shared.toggle(below: anchorRect)
    }

    private func refreshSotaTray() {
        sotaQueue.async { [weak self] in
            let state = SotaClashClient.fetchState()
            let manualOff = SotaClashClient.isManualOff()
            DispatchQueue.main.async {
                if let state {
                    self?.applyTrayTitle(active: state.active, resolved: state.resolved)
                } else if manualOff {
                    self?.applyTrayTitle(active: "direct", resolved: "direct")
                } else {
                    self?.applyTrayTitle(active: nil, resolved: nil)
                }
            }
        }
    }

    private func applyTrayTitle(active: String?, resolved: String?) {
        guard let btn = statusItem?.button else { return }
        let label: String
        let dim: Bool
        if let active, !active.isEmpty {
            if active == "direct" {
                label = "off"
                dim = true
            } else if active == "AUTO", let resolved, !resolved.isEmpty, resolved != "AUTO" {
                label = resolved.lowercased()
                dim = false
            } else {
                label = active.lowercased()
                dim = false
            }
        } else {
            label = "!"
            dim = true
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: dim ? NSColor.tertiaryLabelColor : NSColor.labelColor,
        ]
        btn.attributedTitle = NSAttributedString(string: label, attributes: attrs)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "lluwidget" {
            let anchorRect = statusItem?.button?.window?.frame
            SotaPickerController.shared.show(below: anchorRect)
            return
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let anchorRect = statusItem?.button?.window?.frame
        SotaPickerController.shared.show(below: anchorRect)
        return true
    }

    func refresh() {
        pumpQueue.async { [weak self] in
            guard let self else { return }
            if self.pumpRunning { return }
            self.pumpRunning = true
            defer { self.pumpRunning = false }
            do {
                try LLUPump.refresh()
                WidgetCenter.shared.reloadAllTimelines()
            } catch {
                NSLog("LLUWidget pump failed: \(error.localizedDescription)")
            }
        }
    }
}
