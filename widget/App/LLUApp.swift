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
        SotaSessionState.shared.onTrayUpdate = { [weak self] in
            self?.applyTrayFromSession()
        }
        SotaPickerController.shared.onCountryChanged = { [weak self] _, _ in
            self?.applyTrayFromSession()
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
            btn.toolTip = "Sota VPN - клик для выбора страны"
        }
        self.statusItem = item
    }

    @objc private func handleTrayClick(_ sender: Any?) {
        let anchorRect = statusItem?.button?.window?.frame
        SotaPickerController.shared.toggle(below: anchorRect)
    }

    private func refreshSotaTray() {
        // Never overwrite tray while a live switch or probe transition is in flight
        if SotaSessionState.shared.isTransitioning {
            DispatchQueue.main.async { [weak self] in
                self?.applyTrayFromSession()
            }
            return
        }
        sotaQueue.async { [weak self] in
            let state = SotaClashClient.fetchState()
            let manualOff = SotaClashClient.isManualOff()
            let caps = ExitCapStore.loadMerged()
            DispatchQueue.main.async {
                let sess = SotaSessionState.shared
                guard !sess.isTransitioning else { return }
                sess.exitCaps = caps
                if let state {
                    sess.isOffline = false
                    sess.isManualOff = false
                    sess.activeTag = state.active
                    sess.resolvedTag = state.resolved
                } else if manualOff {
                    sess.isOffline = true
                    sess.isManualOff = true
                    sess.activeTag = "direct"
                    sess.resolvedTag = "direct"
                } else {
                    sess.isOffline = true
                    sess.isManualOff = false
                    sess.activeTag = ""
                    sess.resolvedTag = ""
                }
                self?.applyTrayFromSession()
            }
        }
    }

    private func shortTrayCode(_ raw: String) -> String {
        if raw == "direct" { return "off" }
        let up = raw.uppercased()
        if up.hasPrefix("BLANC-") {
            return "b-" + up.dropFirst(6).lowercased()
        }
        return raw.lowercased()
    }

    private func applyTrayFromSession() {
        guard let btn = statusItem?.button else { return }
        let sess = SotaSessionState.shared

        let label: String
        let color: NSColor
        let tooltip: String

        switch sess.phase {
        case .switching(_, let to, let stage):
            let code = shortTrayCode(to)
            label = "\(code)…"
            color = NSColor.secondaryLabelColor
            tooltip = stage
        case .probing(let tag):
            let code = shortTrayCode(tag)
            label = "\(code)·"
            color = NSColor.secondaryLabelColor
            tooltip = "Проверяю AGY · P2P · YT · AI на \(code.uppercased())..."
        case .idle:
            let effective = (sess.activeTag == "AUTO" && !sess.resolvedTag.isEmpty && sess.resolvedTag != "AUTO")
                ? sess.resolvedTag
                : sess.activeTag

            if sess.isManualOff || effective == "direct" {
                label = "off"
                color = NSColor.tertiaryLabelColor
                tooltip = "VPN выключен (utun98 снят) - клик для включения"
            } else if sess.isOffline || effective.isEmpty {
                label = "!"
                color = NSColor.tertiaryLabelColor
                tooltip = "vpn-tun не отвечает (:9090)"
            } else {
                let code = shortTrayCode(effective)
                let agyBad = (sess.activeCap?.agy == false)
                label = agyBad ? "\(code)!" : code
                color = NSColor.labelColor
                tooltip = agyBad
                    ? "VPN \(code.uppercased()) - Antigravity недоступен (клик для переключения)"
                    : "VPN \(code.uppercased()) - клик для выбора страны"
            }
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color,
        ]
        btn.attributedTitle = NSAttributedString(string: label, attributes: attrs)
        btn.toolTip = tooltip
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
                let caps = ExitCapStore.loadMerged()
                DispatchQueue.main.async {
                    if !SotaSessionState.shared.isTransitioning {
                        SotaSessionState.shared.exitCaps = caps
                        self.applyTrayFromSession()
                    }
                }
            } catch {
                NSLog("LLUWidget pump failed: \(error.localizedDescription)")
            }
        }
    }
}
