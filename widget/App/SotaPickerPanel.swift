import AppKit
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Sota Country Model, Capabilities & Clash API Client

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
        if tag == "direct" { return "OFF" }
        let up = tag.uppercased()
        if up.hasPrefix("BLANC-") {
            return "B-" + up.dropFirst(6)
        }
        return code
    }

    var shortName: String {
        if name.hasSuffix(" (резерв)") {
            return String(name.dropLast(" (резерв)".count))
        }
        return name
    }

    var capKey: String {
        SotaCountryItem.normalizedCapKey(provider: provider, tag: tag, code: code)
    }

    static func normalizedCapKey(provider: String?, tag: String, code: String? = nil) -> String {
        let raw = tag.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if raw.hasPrefix("BLANC-") {
            return "blanc:\(raw.dropFirst(6))"
        }
        if raw.hasPrefix("SOTA-") {
            return "sota:\(raw.dropFirst(5))"
        }
        let prov = (provider ?? "sota").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let c = (code ?? raw).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return "\(prov.isEmpty ? "sota" : prov):\(c)"
    }
}

enum ExitCapFilter: String, CaseIterable, Hashable, Identifiable {
    case agy
    case p2p
    case yt
    case ai

    var id: String { rawValue }

    var chipLabel: String {
        switch self {
        case .agy: return "AGY"
        case .p2p: return "P2P"
        case .yt:  return "YT"
        case .ai:  return "AI"
        }
    }

    var colLabel: String {
        switch self {
        case .agy: return "AG"
        case .p2p: return "BT"
        case .yt:  return "YT"
        case .ai:  return "AI"
        }
    }

    var symbol: String {
        switch self {
        case .agy: return "sparkles"
        case .p2p: return "arrow.up.arrow.down"
        case .yt:  return "play.fill"
        case .ai:  return "waveform"
        }
    }

    var helpText: String {
        switch self {
        case .agy: return "Antigravity + Gemini"
        case .p2p: return "Торренты / Stremio (BitTorrent DPI)"
        case .yt:  return "YouTube (не-RU геолокация)"
        case .ai:  return "Groq (VoiceInk) / OpenAI"
        }
    }

    func value(in cap: ExitCapability?) -> Bool? {
        guard let cap else { return nil }
        switch self {
        case .agy: return cap.agy
        case .p2p: return cap.p2p
        case .yt:  return cap.yt
        case .ai:  return cap.ai
        }
    }
}

private struct ExitCapFile: Codable {
    let version: Int?
    let updated_ts: Int?
    let entries: [String: ExitCapability]?
}

enum ExitCapStore {
    static var localPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/sota-heal/exit_caps.json")
    }

    static func merge(_ base: ExitCapability?, with incoming: ExitCapability) -> ExitCapability {
        guard let base else { return incoming }
        let newer = incoming.ts >= base.ts ? incoming : base
        let older = incoming.ts >= base.ts ? base : incoming
        return ExitCapability(
            provider: newer.provider,
            code: newer.code,
            ts: newer.ts,
            host: newer.host ?? older.host,
            agy: newer.agy ?? older.agy,
            agyMs: newer.agyMs ?? older.agyMs,
            agyDetail: (newer.agyDetail?.isEmpty == false ? newer.agyDetail : older.agyDetail),
            p2p: newer.p2p ?? older.p2p,
            p2pMs: newer.p2pMs ?? older.p2pMs,
            p2pDetail: (newer.p2pDetail?.isEmpty == false ? newer.p2pDetail : older.p2pDetail),
            yt: newer.yt ?? older.yt,
            ytGl: (newer.ytGl?.isEmpty == false ? newer.ytGl : older.ytGl),
            ytDetail: (newer.ytDetail?.isEmpty == false ? newer.ytDetail : older.ytDetail),
            ai: newer.ai ?? older.ai,
            aiDetail: (newer.aiDetail?.isEmpty == false ? newer.aiDetail : older.aiDetail)
        )
    }

    static func loadMerged() -> [String: ExitCapability] {
        var result: [String: ExitCapability] = [:]

        func absorb(_ map: [String: ExitCapability]?) {
            guard let map else { return }
            for (_, rec) in map {
                let key = SotaCountryItem.normalizedCapKey(provider: rec.provider, tag: rec.code, code: rec.code)
                result[key] = merge(result[key], with: rec)
            }
        }

        if let snapCaps = SnapshotStore.load()?.sota?.exitCaps {
            absorb(snapCaps)
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: localPath)),
           let file = try? JSONDecoder().decode(ExitCapFile.self, from: data) {
            absorb(file.entries)
        }
        return result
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

    private static let probeQueue = DispatchQueue(label: "ru.romanovgleb.llu.exitprobe", qos: .utility)
    private static var probeRunning = false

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

    /// Passive zero-Sota-API capability check on the already-active exit.
    /// Safe to invoke detached after switch (survives panel dismissal).
    static func probeActiveInBackground(
        delay: TimeInterval = 0.0,
        completion: (([String: ExitCapability]) -> Void)? = nil
    ) {
        probeQueue.asyncAfter(deadline: .now() + delay) {
            if probeRunning {
                let merged = ExitCapStore.loadMerged()
                DispatchQueue.main.async { completion?(merged) }
                return
            }
            probeRunning = true
            defer { probeRunning = false }
            _ = runTunCLI(["probe-active", "--json"], timeout: 18.0)
            let merged = ExitCapStore.loadMerged()
            DispatchQueue.main.async { completion?(merged) }
        }
    }

    static func ensureSeedIfNeeded(completion: @escaping ([String: ExitCapability]) -> Void) {
        probeQueue.async {
            if !FileManager.default.fileExists(atPath: ExitCapStore.localPath) {
                _ = runTunCLI(["probe-active", "--seed-only"], timeout: 6.0)
            }
            let merged = ExitCapStore.loadMerged()
            DispatchQueue.main.async { completion(merged) }
        }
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
    @Published var activeFilters: Set<ExitCapFilter> = [] {
        didSet { selectedIndex = 0 }
    }
    @Published var items: [SotaCountryItem] = []
    @Published var activeTag: String = ""
    @Published var resolvedTag: String = ""
    @Published var exitCaps: [String: ExitCapability] = [:]
    @Published var selectedIndex: Int = 0
    @Published var statusMessage: String? = nil
    @Published var isOffline: Bool = false
    @Published var isManualOff: Bool = false
    @Published var isSwitching: Bool = false
    @Published var isProbingActive: Bool = false

    var providerLabel: String {
        if let p = items.first(where: { $0.provider != nil && $0.tag != "direct" })?.provider?.uppercased() {
            return p
        }
        return "VPN"
    }

    var onDismiss: (() -> Void)?
    var onCountryChanged: ((String?, String?) -> Void)?

    var activeItem: SotaCountryItem? {
        let target = resolvedTag.isEmpty ? activeTag : resolvedTag
        guard !target.isEmpty, target != "direct" else { return nil }
        return items.first(where: { $0.tag == target })
    }

    var activeCap: ExitCapability? {
        if let item = activeItem {
            return cap(for: item)
        }
        let target = resolvedTag.isEmpty ? activeTag : resolvedTag
        guard !target.isEmpty, target != "direct" else { return nil }
        let key = SotaCountryItem.normalizedCapKey(provider: providerLabel.lowercased(), tag: target)
        return exitCaps[key]
    }

    var totalExitCount: Int {
        items.filter { $0.tag != "direct" }.count
    }

    func cap(for item: SotaCountryItem) -> ExitCapability? {
        guard item.tag != "direct" else { return nil }
        return exitCaps[item.capKey]
    }

    func toggleFilter(_ filter: ExitCapFilter) {
        if activeFilters.contains(filter) {
            activeFilters.remove(filter)
        } else {
            activeFilters.insert(filter)
        }
    }

    func clearFilters() {
        activeFilters.removeAll()
    }

    private func capabilitySearchKeywords(for item: SotaCountryItem) -> String {
        guard let c = cap(for: item) else { return "" }
        var parts: [String] = []
        if c.agy == true { parts.append("agy antigravity gemini") }
        if c.p2p == true { parts.append("p2p bt torrent торрент торренты stremio") }
        if c.yt == true  { parts.append("yt youtube ютуб") }
        if c.ai == true  { parts.append("ai groq openai voiceink") }
        return parts.joined(separator: " ")
    }

    var filteredItems: [SotaCountryItem] {
        var base = items
        if !activeFilters.isEmpty {
            base = base.filter { item in
                guard item.tag != "direct" else { return false }
                let c = cap(for: item)
                return activeFilters.allSatisfy { $0.value(in: c) == true }
            }
        }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return base }

        let tokens = q.split(separator: " ").map(String.init)
        let exact = base.filter {
            $0.tag.lowercased() == q || $0.code.lowercased() == q || $0.displayCode.lowercased() == q
        }
        let prefix = base.filter { item in
            !exact.contains(item) && (
                item.code.lowercased().hasPrefix(q)
                || item.displayCode.lowercased().hasPrefix(q)
                || item.name.lowercased().hasPrefix(q)
                || item.en_name.lowercased().hasPrefix(q)
            )
        }
        let contains = base.filter { item in
            guard !exact.contains(item) && !prefix.contains(item) else { return false }
            let hay = [
                item.tag,
                item.code,
                item.displayCode,
                item.name,
                item.en_name,
                capabilitySearchKeywords(for: item),
            ].joined(separator: " ").lowercased()
            return tokens.allSatisfy { hay.contains($0) }
        }
        return exact + prefix + contains
    }

    var footerLeftText: String {
        if isProbingActive {
            return "Проверяю активный выход..."
        }
        if !activeFilters.isEmpty || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let shown = filteredItems.filter { $0.tag != "direct" }.count
            return "\(shown) из \(totalExitCount) подходят под фильтр"
        }
        return "\(totalExitCount) стран · 0 сканов Sota API"
    }

    var footerRightText: String {
        guard let c = activeCap else {
            return isOffline || activeTag == "direct" ? "VPN выкл" : "кэш"
        }
        return "кэш · \(Self.formatAge(ts: c.ts, host: c.host))"
    }

    static func formatAge(ts: Int, host: String?) -> String {
        guard ts > 0 else { return "-" }
        let delta = max(0, Int(Date().timeIntervalSince1970) - ts)
        if delta < 90 { return "сейчас" }
        if delta < 3600 { return "\(delta / 60)м" }
        if delta < 86400 { return "\(delta / 3600)ч" }
        return "\(delta / 86400)д"
    }

    func tooltip(for item: SotaCountryItem) -> String {
        if item.tag == "direct" {
            return "Остановить демон com.gleb.sota-tun и снять utun98"
        }
        let prov = (item.provider ?? "sota").uppercased()
        guard let c = cap(for: item) else {
            return "\(item.flag) \(item.shortName) · \(prov)\nЕщё не проверялось - после переключения проверится автоматически"
        }
        let age = Self.formatAge(ts: c.ts, host: c.host)
        let src = (c.host == "seed") ? "базовый тест · \(age)" : "проверено \(age) назад"
        let agyTxt = Self.fmtLine(c.agy, detail: c.agyDetail)
        let p2pTxt = Self.fmtLine(c.p2p, detail: c.p2pDetail)
        let ytTxt  = Self.fmtLine(c.yt, detail: c.ytDetail)
        let aiTxt  = Self.fmtLine(c.ai, detail: c.aiDetail)
        return """
        \(item.flag) \(item.shortName) · \(prov) (\(src))
        AGY / Gemini: \(agyTxt)
        Торренты: \(p2pTxt)
        YouTube: \(ytTxt)
        Groq / OpenAI: \(aiTxt)
        """
    }

    private static func fmtLine(_ ok: Bool?, detail: String?) -> String {
        let d = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty { return d }
        guard let ok else { return "не проверялось" }
        return ok ? "OK" : "недоступно"
    }

    func reload() {
        query = ""
        selectedIndex = 0
        statusMessage = nil
        exitCaps = ExitCapStore.loadMerged()

        if exitCaps.isEmpty {
            SotaClashClient.ensureSeedIfNeeded { [weak self] merged in
                self?.exitCaps = merged
            }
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
                    self.maybeAutoProbeActive()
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

    private func maybeAutoProbeActive() {
        guard !isOffline, !isManualOff, activeTag != "direct", !activeTag.isEmpty else { return }
        let now = Int(Date().timeIntervalSince1970)
        if let c = activeCap, c.host != "seed", (now - c.ts) < 1800 {
            return
        }
        probeActiveNow()
    }

    func probeActiveNow() {
        guard !isProbingActive, !isOffline, !isManualOff, activeTag != "direct" else { return }
        isProbingActive = true
        SotaClashClient.probeActiveInBackground(delay: 0.0) { [weak self] merged in
            guard let self else { return }
            self.isProbingActive = false
            self.exitCaps = merged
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
                    SotaClashClient.probeActiveInBackground(delay: 1.5)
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
                SotaClashClient.probeActiveInBackground(delay: 1.5)
                self.onDismiss?()
            } else {
                self.statusMessage = err ?? "Ошибка переключения"
            }
        }
    }
}

// MARK: - Monochrome Capability Icon Slot

private struct CapIconSlot: View {
    let filter: ExitCapFilter
    let value: Bool?
    var compact: Bool = false

    private var iconSize: CGFloat { compact ? 8.5 : 10.0 }
    private var slotW: CGFloat { compact ? 13 : 20 }
    private var slotH: CGFloat { compact ? 13 : 18 }

    var body: some View {
        ZStack {
            if let ok = value {
                Image(systemName: filter.symbol)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundColor(Color.primary.opacity(ok ? 0.88 : 0.16))
                if !ok {
                    Rectangle()
                        .fill(Color.primary.opacity(0.32))
                        .frame(width: compact ? 9 : 11, height: 1.1)
                        .rotationEffect(.degrees(-42))
                }
            } else {
                Text("·")
                    .font(.system(size: compact ? 10 : 13, weight: .bold))
                    .foregroundColor(Color.primary.opacity(0.36))
            }
        }
        .frame(width: slotW, height: slotH)
    }
}

// MARK: - Monochrome SwiftUI Picker View (Variant A)

private struct SotaPickerView: View {
    @ObservedObject var model: SotaPickerModel
    @FocusState private var searchFocused: Bool

    private var activeBadgeText: String {
        if model.isManualOff || model.activeTag == "direct" { return "OFF" }
        if model.isOffline { return "DOWN" }
        let display = model.activeItem?.displayCode ?? model.activeTag
        if model.activeTag == "AUTO" && !model.resolvedTag.isEmpty && model.resolvedTag != "AUTO" {
            return "AUTO -> \(model.resolvedTag)"
        }
        return display.isEmpty ? "..." : display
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

                // Live status indicator for currently active exit
                if !model.isOffline && !model.isManualOff && model.activeTag != "direct",
                   let curCap = model.activeCap {
                    if curCap.agy == false {
                        Text("AGY!")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(Color(nsColor: .windowBackgroundColor))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.primary.opacity(0.86))
                            )
                            .help("Текущий выход не пускает Antigravity: \(curCap.agyDetail ?? "403 geo-block")")
                    } else {
                        HStack(spacing: 1) {
                            ForEach(ExitCapFilter.allCases) { f in
                                CapIconSlot(filter: f, value: f.value(in: curCap), compact: true)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                        .help(model.activeItem.map { model.tooltip(for: $0) } ?? "Статус текущего выхода")
                    }
                }

                Spacer()

                Button {
                    model.probeActiveNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color.primary.opacity(model.isProbingActive ? 0.90 : 0.55))
                        .rotationEffect(.degrees(model.isProbingActive ? 360 : 0))
                        .animation(
                            model.isProbingActive
                                ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                                : .default,
                            value: model.isProbingActive
                        )
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(model.isProbingActive || model.isOffline || model.activeTag == "direct")
                .help("Перепроверить текущий активный выход (0 запросов к Sota API)")

                Button {
                    model.toggleOnOff()
                } label: {
                    Text((model.isOffline || model.isManualOff || model.activeTag == "direct") ? "ON" : "OFF")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color.primary.opacity(0.78))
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
            .padding(.bottom, 7)

            // Search / input box
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Color.primary.opacity(0.40))
                TextField("Код, страна или agy / p2p...", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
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
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 7)

            // Filter chips bar
            HStack(spacing: 5) {
                ForEach(ExitCapFilter.allCases) { f in
                    let isOn = model.activeFilters.contains(f)
                    Button {
                        model.toggleFilter(f)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: f.symbol)
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(f.chipLabel)
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundColor(isOn ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.62))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isOn ? Color.primary.opacity(0.90) : Color.primary.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(Color.primary.opacity(isOn ? 0.92 : 0.14), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Фильтр: \(f.helpText)")
                }

                Spacer(minLength: 0)

                if !model.activeFilters.isEmpty {
                    Button {
                        model.clearFilters()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(Color.primary.opacity(0.45))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Сбросить фильтры")
                }
            }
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

            // Column mini-header aligned with the 4 capability columns
            HStack(spacing: 0) {
                Text("СТРАНА")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundColor(Color.primary.opacity(0.32))

                Spacer()

                HStack(spacing: 2) {
                    ForEach(ExitCapFilter.allCases) { f in
                        Text(f.colLabel)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(Color.primary.opacity(model.activeFilters.contains(f) ? 0.80 : 0.32))
                            .frame(width: 20, alignment: .center)
                            .help(f.helpText)
                    }
                }
                .padding(.trailing, 18) // matches gap(6) + checkmark(12)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4.5)
            .padding(.bottom, 3.5)

            Divider().opacity(0.16)

            // Country list
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        if model.filteredItems.isEmpty {
                            Text("Нет стран под этот фильтр")
                                .font(.system(size: 11))
                                .foregroundColor(Color.primary.opacity(0.45))
                                .padding(.vertical, 24)
                        } else {
                            ForEach(Array(model.filteredItems.enumerated()), id: \.element.id) { idx, item in
                                let isCur = (item.tag == model.activeTag)
                                let isSel = (idx == model.selectedIndex)
                                let itemCap = model.cap(for: item)

                                Button {
                                    model.pick(item)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(item.flag.isEmpty ? "·" : item.flag)
                                            .font(.system(size: 12.5))
                                            .frame(width: 18, alignment: .center)

                                        Text(item.displayCode)
                                            .font(.system(size: 11, weight: .semibold))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .foregroundColor(Color.primary.opacity(isCur ? 1.0 : 0.86))
                                            .frame(width: 36, alignment: .leading)

                                        Text(item.shortName)
                                            .font(.system(size: 11, weight: isCur ? .semibold : .regular))
                                            .foregroundColor(Color.primary.opacity(isCur ? 0.96 : 0.72))
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Spacer(minLength: 4)

                                        if item.tag != "direct" {
                                            HStack(spacing: 2) {
                                                ForEach(ExitCapFilter.allCases) { f in
                                                    CapIconSlot(filter: f, value: f.value(in: itemCap))
                                                }
                                            }
                                        }

                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundColor(Color.primary.opacity(isCur ? 0.92 : 0.0))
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
                                .help(model.tooltip(for: item))
                                .id(item.id)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                }
                .onChange(of: model.selectedIndex) { _, newIdx in
                    let list = model.filteredItems
                    if newIdx >= 0 && newIdx < list.count {
                        proxy.scrollTo(list[newIdx].id, anchor: .center)
                    }
                }
            }

            Divider().opacity(0.25)

            // Footer strip
            HStack {
                Text(model.footerLeftText)
                    .font(.system(size: 9.5))
                    .foregroundColor(Color.primary.opacity(0.42))
                    .lineLimit(1)
                Spacer()
                Text(model.footerRightText)
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundColor(Color.primary.opacity(0.42))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.12))
        }
        .frame(width: 312, height: 434)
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

        let w: CGFloat = 312
        let h: CGFloat = 434
        let p = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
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

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x: CGFloat
        var y: CGFloat
        if let anchor = anchorRect, anchor.width > 0 {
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
