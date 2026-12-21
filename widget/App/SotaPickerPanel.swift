import AppKit
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Sota Country Model & Clash API Client

struct SotaCountryItem: Identifiable, Codable, Equatable {
    var id: String { tag }
    let tag: String
    let code: String
    let flag: String
    let name: String
    let en_name: String
    let proto: String?
    let provider: String?

    var displayCode: String {
        tag == "direct" ? "OFF" : code
    }
}

enum SotaClashClient {
    static let baseURL = "http://127.0.0.1:9090"
    static let countriesPath = "/usr/local/etc/sota-tun/countries.json"
    static let manualOffSystemPath = "/usr/local/etc/sota-tun/manual_off"
    static var manualOffUserPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/sota-heal/manual_off")
    }
    static var tunCliPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".agents/skills/network-setup/scripts/sota-mac-tun.py")
    }

    static func isManualOff() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: manualOffSystemPath) || fm.fileExists(atPath: manualOffUserPath)
    }

    static func runTunCLI(_ args: [String], timeout: TimeInterval = 12.0) -> (Bool, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [tunCliPath] + args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return (false, error.localizedDescription)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            return (false, "timeout")
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let msg = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let out = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (proc.terminationStatus == 0, msg.isEmpty ? out : msg)
    }

    struct ProxyState {
        let active: String
        let resolved: String
        let all: [String]
    }

    static func fetchState() -> ProxyState? {
        guard let url = URL(string: "\(baseURL)/proxies/proxy") else { return nil }
        guard let obj = syncGetJSON(url: url, timeout: 1.5),
              let now = obj["now"] as? String else { return nil }
        let all = (obj["all"] as? [String]) ?? []
        var resolved = now
        if now == "AUTO",
           let autoURL = URL(string: "\(baseURL)/proxies/AUTO"),
           let autoObj = syncGetJSON(url: autoURL, timeout: 1.5),
           let autoNow = autoObj["now"] as? String, !autoNow.isEmpty {
            resolved = autoNow
        }
        return ProxyState(active: now, resolved: resolved, all: all)
    }

    static func loadCountries(availableTags: [String]) -> [SotaCountryItem] {
        let availSet = Set(availableTags)
        if let data = try? Data(contentsOf: URL(fileURLWithPath: countriesPath)),
           let items = try? JSONDecoder().decode([SotaCountryItem].self, from: data) {
            if availSet.isEmpty { return items }
            let filtered = items.filter { availSet.contains($0.tag) || $0.proto == "on-demand" }
            if !filtered.isEmpty { return filtered }
        }
        return availableTags.map { tag in
            SotaCountryItem(
                tag: tag,
                code: tag == "direct" ? "OFF" : tag,
                flag: tag == "AUTO" ? "⚡" : (tag == "direct" ? "○" : ""),
                name: tag == "direct" ? "Выкл (реальный OFF)" : tag,
                en_name: tag,
                proto: nil,
                provider: nil
            )
        }
    }

    static func realOff(completion: @escaping (Bool, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (ok, msg) = runTunCLI(["off"])
            if ok {
                LLUPump.updateMacSotaInSnapshot(active: "direct", resolved: "direct")
                WidgetCenter.shared.reloadAllTimelines()
            }
            DispatchQueue.main.async {
                completion(ok, ok ? nil : (msg.isEmpty ? "Не удалось остановить демон" : msg))
            }
        }
    }

    static func realOn(tag: String?, completion: @escaping (Bool, String?, String?, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var cliArgs = ["on"]
            if let tag, !tag.isEmpty, tag != "direct" {
                cliArgs.append(tag)
            }
            let (ok, msg) = runTunCLI(cliArgs, timeout: 25.0)
            var finalActive: String? = nil
            var finalResolved: String? = nil
            if ok {
                let newState = fetchState()
                finalActive = newState?.active ?? tag ?? "AUTO"
                finalResolved = newState?.resolved ?? finalActive
                LLUPump.updateMacSotaInSnapshot(
                    active: finalActive ?? "AUTO",
                    resolved: finalResolved
                )
                WidgetCenter.shared.reloadAllTimelines()
            }
            DispatchQueue.main.async {
                completion(ok, ok ? nil : (msg.isEmpty ? "Не удалось запустить демон" : msg), finalActive, finalResolved)
            }
        }
    }

    static func switchTo(tag: String, completion: @escaping (Bool, String?, String?, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            // If tag is an on-demand Sota country not currently loaded in Clash, delegate to CLI (1 polite connect)
            if let cur = fetchState(), !cur.all.contains(tag) {
                let (cliOk, msg) = runTunCLI(["switch", tag], timeout: 25.0)
                var finalActive: String? = nil
                var finalResolved: String? = nil
                if cliOk {
                    let newState = fetchState()
                    finalActive = newState?.active ?? tag
                    finalResolved = newState?.resolved ?? finalActive
                    LLUPump.updateMacSotaInSnapshot(
                        active: finalActive ?? tag,
                        resolved: finalResolved
                    )
                    WidgetCenter.shared.reloadAllTimelines()
                }
                DispatchQueue.main.async {
                    completion(cliOk, cliOk ? nil : (msg.isEmpty ? "Не удалось переключить страну" : msg), finalActive, finalResolved)
                }
                return
            }

            guard let url = URL(string: "\(baseURL)/proxies/proxy") else {
                DispatchQueue.main.async { completion(false, "bad URL", nil, nil) }
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            req.timeoutInterval = 3.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": tag])

            let sem = DispatchSemaphore(value: 0)
            var ok = false
            var errMsg: String? = nil

            let task = URLSession.shared.dataTask(with: req) { _, resp, err in
                if let err {
                    errMsg = err.localizedDescription
                } else if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    ok = true
                } else {
                    errMsg = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)"
                }
                sem.signal()
            }
            task.resume()
            _ = sem.wait(timeout: .now() + 3.5)

            var finalActive: String? = nil
            var finalResolved: String? = nil
            if ok {
                if let connURL = URL(string: "\(baseURL)/connections") {
                    var delReq = URLRequest(url: connURL)
                    delReq.httpMethod = "DELETE"
                    delReq.timeoutInterval = 1.5
                    URLSession.shared.dataTask(with: delReq).resume()
                }
                let newState = fetchState()
                finalActive = newState?.active ?? tag
                finalResolved = newState?.resolved ?? finalActive
                LLUPump.updateMacSotaInSnapshot(
                    active: finalActive ?? tag,
                    resolved: finalResolved
                )
                WidgetCenter.shared.reloadAllTimelines()
            }

            DispatchQueue.main.async {
                completion(ok, errMsg, finalActive, finalResolved)
            }
        }
    }

    static func probeDelay(tag: String, completion: @escaping (Int?) -> Void) {
        let encTag = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        let testURL = "https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"
        guard let url = URL(string: "\(baseURL)/proxies/\(encTag)/delay?url=\(testURL)&timeout=2500") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var ms: Int? = nil
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = obj["delay"] as? Int, d > 0 {
                ms = d
            }
            DispatchQueue.main.async { completion(ms) }
        }.resume()
    }

    private static func syncGetJSON(url: URL, timeout: TimeInterval) -> [String: Any]? {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]? = nil
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.5)
        return result
    }
}

// MARK: - ViewModel

final class SotaPickerModel: ObservableObject {
    @Published var query: String = "" {
        didSet { selectedIndex = 0 }
    }
    @Published var items: [SotaCountryItem] = []
    @Published var activeTag: String = ""
    @Published var resolvedTag: String = ""
    @Published var pings: [String: Int] = [:]
    @Published var agyCodes: Set<String> = []
    @Published var selectedIndex: Int = 0
    @Published var statusMessage: String? = nil
    @Published var isOffline: Bool = false
    @Published var isManualOff: Bool = false
    @Published var isSwitching: Bool = false

    var providerLabel: String {
        if let p = items.first(where: { $0.provider != nil && $0.tag != "direct" })?.provider?.uppercased() {
            return p
        }
        return "VPN"
    }

    var onDismiss: (() -> Void)?
    var onCountryChanged: ((String?, String?) -> Void)?

    var filteredItems: [SotaCountryItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return items }
        let exact = items.filter {
            $0.tag.lowercased() == q || $0.code.lowercased() == q || $0.displayCode.lowercased() == q
        }
        let prefix = items.filter { item in
            !exact.contains(item) && (
                item.code.lowercased().hasPrefix(q)
                || item.name.lowercased().hasPrefix(q)
                || item.en_name.lowercased().hasPrefix(q)
            )
        }
        let contains = items.filter { item in
            !exact.contains(item) && !prefix.contains(item) && (
                item.name.lowercased().contains(q)
                || item.en_name.lowercased().contains(q)
                || item.tag.lowercased().contains(q)
            )
        }
        return exact + prefix + contains
    }

    func reload() {
        query = ""
        selectedIndex = 0
        statusMessage = nil

        if let snap = SnapshotStore.load(), let sota = snap.sota {
            agyCodes = Set(sota.agyNodes.map { $0.code.uppercased() })
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = SotaClashClient.fetchState()
            let manualOff = SotaClashClient.isManualOff()
            let countries = SotaClashClient.loadCountries(availableTags: state?.all ?? [])
            DispatchQueue.main.async {
                guard let self else { return }
                if let state {
                    self.isOffline = false
                    self.isManualOff = false
                    self.activeTag = state.active
                    self.resolvedTag = state.resolved
                    self.items = countries
                    if self.providerLabel != "SOTA" {
                        self.probeTopPings()
                    }
                } else {
                    self.isOffline = true
                    self.isManualOff = manualOff
                    self.activeTag = manualOff ? "direct" : ""
                    self.resolvedTag = manualOff ? "direct" : ""
                    self.items = countries
                    self.statusMessage = manualOff ? "Демон остановлен (utun98 снят)" : "vpn-tun не отвечает (:9090)"
                }
            }
        }
    }

    func probeTopPings() {
        let topTags = items.map(\.tag).filter { $0 != "AUTO" && $0 != "direct" }.prefix(10)
        for tag in topTags {
            SotaClashClient.probeDelay(tag: tag) { [weak self] ms in
                if let ms {
                    self?.pings[tag] = ms
                }
            }
        }
    }

    func moveSelection(_ delta: Int) {
        let count = filteredItems.count
        guard count > 0 else { return }
        selectedIndex = max(0, min(count - 1, selectedIndex + delta))
    }

    func pickSelected() {
        let list = filteredItems
        if !list.isEmpty {
            let idx = max(0, min(list.count - 1, selectedIndex))
            pick(list[idx])
            return
        }
        // Allow direct typed code fallback (e.g. user typed "off" or an exact code)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let target = ["off", "выкл", "direct"].contains(q.lowercased()) ? "direct" : q.uppercased()
        pickTag(target)
    }

    func pick(_ item: SotaCountryItem) {
        pickTag(item.tag)
    }

    func toggleOnOff() {
        if isOffline || isManualOff || activeTag == "direct" {
            let preferred = items.contains(where: { $0.tag == "AUTO" }) ? "AUTO" : (items.first(where: { $0.tag != "direct" })?.tag ?? "AUTO")
            pickTag(preferred)
        } else {
            pickTag("direct")
        }
    }

    func pickTag(_ tag: String) {
        guard !isSwitching else { return }
        isSwitching = true
        statusMessage = nil

        // Real OFF: bootout daemon and remove utun98 completely
        if tag == "direct" {
            SotaClashClient.realOff { [weak self] ok, err in
                guard let self else { return }
                self.isSwitching = false
                if ok {
                    self.isOffline = true
                    self.isManualOff = true
                    self.activeTag = "direct"
                    self.resolvedTag = "direct"
                    self.onCountryChanged?("direct", "direct")
                    self.onDismiss?()
                } else {
                    self.statusMessage = err ?? "Ошибка выключения"
                }
            }
            return
        }

        // Real ON if daemon is currently stopped
        if isOffline || isManualOff {
            SotaClashClient.realOn(tag: tag) { [weak self] ok, err, active, resolved in
                guard let self else { return }
                self.isSwitching = false
                if ok {
                    self.isOffline = false
                    self.isManualOff = false
                    self.activeTag = active ?? tag
                    self.resolvedTag = resolved ?? self.activeTag
                    self.onCountryChanged?(self.activeTag, self.resolvedTag)
                    self.onDismiss?()
                } else {
                    self.statusMessage = err ?? "Ошибка запуска"
                }
            }
            return
        }

        SotaClashClient.switchTo(tag: tag) { [weak self] ok, err, active, resolved in
            guard let self else { return }
            self.isSwitching = false
            if ok {
                self.activeTag = active ?? tag
                self.resolvedTag = resolved ?? self.activeTag
                self.onCountryChanged?(self.activeTag, self.resolvedTag)
                self.onDismiss?()
            } else {
                self.statusMessage = err ?? "Ошибка переключения"
            }
        }
    }
}

// MARK: - Monochrome SwiftUI Picker View

private struct SotaPickerView: View {
    @ObservedObject var model: SotaPickerModel
    @FocusState private var searchFocused: Bool

    private var activeBadgeText: String {
        if model.isManualOff || model.activeTag == "direct" { return "OFF" }
        if model.isOffline { return "DOWN" }
        if model.activeTag == "AUTO" && !model.resolvedTag.isEmpty && model.resolvedTag != "AUTO" {
            return "AUTO -> \(model.resolvedTag)"
        }
        return model.activeTag.isEmpty ? "..." : model.activeTag
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Text(model.providerLabel)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Color.primary.opacity(0.45))

                Text(activeBadgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(model.activeTag == "direct" || model.isOffline ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.92))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(model.activeTag == "direct" || model.isOffline ? Color.primary.opacity(0.88) : Color.primary.opacity(0.10))
                    )

                Spacer()

                Button {
                    model.probeTopPings()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color.primary.opacity(0.55))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Обновить пинг")

                Button {
                    model.toggleOnOff()
                } label: {
                    Text((model.isOffline || model.isManualOff || model.activeTag == "direct") ? "ON" : "OFF")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color.primary.opacity(0.75))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .stroke(Color.primary.opacity(0.22), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Search / input box
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Color.primary.opacity(0.40))
                TextField("Код или страна (FI, DE, NL...)", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($searchFocused)
                    .onSubmit {
                        model.pickSelected()
                    }
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Color.primary.opacity(0.35))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            if let msg = model.statusMessage {
                Text(msg)
                    .font(.system(size: 10))
                    .foregroundColor(Color.primary.opacity(0.65))
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            Divider().opacity(0.35)

            // Country list
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.filteredItems.enumerated()), id: \.element.id) { idx, item in
                            let isCur = (item.tag == model.activeTag)
                            let isSel = (idx == model.selectedIndex)
                            let isAgy = model.agyCodes.contains(item.code.uppercased())
                            let ping = model.pings[item.tag]

                            Button {
                                model.pick(item)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(item.flag.isEmpty ? "·" : item.flag)
                                        .font(.system(size: 12))
                                        .frame(width: 18, alignment: .center)

                                    Text(item.displayCode)
                                        .font(.system(size: 11, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundColor(Color.primary.opacity(isCur ? 1.0 : 0.86))
                                        .frame(width: 38, alignment: .leading)

                                    Text(item.name)
                                        .font(.system(size: 11, weight: isCur ? .semibold : .regular))
                                        .foregroundColor(Color.primary.opacity(isCur ? 0.96 : 0.72))
                                        .lineLimit(1)

                                    Spacer(minLength: 4)

                                    if isAgy {
                                        Text("AGY")
                                            .font(.system(size: 8, weight: .semibold))
                                            .foregroundColor(Color.primary.opacity(0.55))
                                            .padding(.horizontal, 3.5)
                                            .padding(.vertical, 1)
                                            .background(
                                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                                    .fill(Color.primary.opacity(0.08))
                                            )
                                    }

                                    if let ping {
                                        Text("\(ping)ms")
                                            .font(.system(size: 9.5))
                                            .monospacedDigit()
                                            .foregroundColor(Color.primary.opacity(0.42))
                                            .frame(width: 34, alignment: .trailing)
                                    }

                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundColor(Color.primary.opacity(isCur ? 0.90 : 0.0))
                                        .frame(width: 12)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(
                                            isSel ? Color.primary.opacity(0.14) :
                                            (isCur ? Color.primary.opacity(0.06) : Color.clear)
                                        )
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
                .onChange(of: model.selectedIndex) { _, newIdx in
                    let list = model.filteredItems
                    if newIdx >= 0 && newIdx < list.count {
                        proxy.scrollTo(list[newIdx].id, anchor: .center)
                    }
                }
            }
        }
        .frame(width: 268, height: 348)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.16), lineWidth: 0.75)
        )
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                searchFocused = true
            }
        }
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Keyable Floating Panel Controller

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class SotaPickerController: NSObject, NSWindowDelegate {
    static let shared = SotaPickerController()

    var onCountryChanged: ((String?, String?) -> Void)?

    private var panel: KeyablePanel?
    private var model: SotaPickerModel?
    private var keyMonitor: Any?

    func toggle(below anchorRect: NSRect? = nil) {
        DispatchQueue.main.async {
            if self.panel != nil {
                self.close()
            } else {
                self.openPanel(below: anchorRect)
            }
        }
    }

    func show(below anchorRect: NSRect? = nil) {
        DispatchQueue.main.async {
            self.openPanel(below: anchorRect)
        }
    }

    func close() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
        panel?.orderOut(nil)
        // Release SwiftUI view hierarchy so background footprint stays minimal (~10 MB)
        panel?.contentViewController = nil
        panel = nil
        model = nil
    }

    private func openPanel(below anchorRect: NSRect?) {
        if panel != nil {
            close()
        }

        let m = SotaPickerModel()
        m.onDismiss = { [weak self] in self?.close() }
        m.onCountryChanged = { [weak self] active, resolved in
            self?.onCountryChanged?(active, resolved)
        }
        m.reload()
        self.model = m

        let p = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 268, height: 348),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.delegate = self
        p.contentViewController = NSHostingController(rootView: SotaPickerView(model: m))

        let w: CGFloat = 268
        let h: CGFloat = 348
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x: CGFloat
        var y: CGFloat
        if let anchor = anchorRect, anchor.width > 0 {
            // Drop down neatly centered beneath the menu bar item
            x = anchor.midX - w / 2
            y = anchor.minY - h - 6
        } else {
            x = mouse.x - w / 2
            y = mouse.y - h / 2
        }
        x = max(vf.minX + 10, min(vf.maxX - w - 10, x))
        y = max(vf.minY + 10, min(vf.maxY - h - 10, y))
        p.setFrameOrigin(NSPoint(x: x, y: y))

        self.panel = p

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let m = self.model else { return event }
            switch event.keyCode {
            case 53: // Esc
                self.close()
                return nil
            case 125: // Down arrow
                m.moveSelection(1)
                return nil
            case 126: // Up arrow
                m.moveSelection(-1)
                return nil
            default:
                return event
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}
