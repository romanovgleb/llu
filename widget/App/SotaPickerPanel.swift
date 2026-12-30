import AppKit
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Sota Country Model, Capabilities & Persistent Session State

struct SotaCountryItem: Identifiable, Codable, Equatable {
    var id: String { tag }
    let tag: String
    let code: String
    let flag: String
    let name: String
    let en_name: String
    let proto: String?
    let provider: String?
    let bt_via: String?

    var displayCode: String {
        SotaCountryItem.shortDisplayCode(tag: tag, code: code)
    }

    static func shortDisplayCode(tag: String, code: String? = nil) -> String {
        if tag == "direct" { return "OFF" }
        let up = tag.uppercased()
        if up.hasPrefix("BLANC-") {
            return "B-" + up.dropFirst(6)
        }
        return (code?.isEmpty == false ? code! : tag)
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
        case .yt:  return "YouTube (воспроизведение видео, без bot-check)"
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

        // Mac routes BitTorrent P2P via BLANC-SK in sing-box; never let a ROG p2p=false overwrite Mac's p2p observation
        let macEntry: ExitCapability? = (incoming.host == "mac" && incoming.p2p != nil)
            ? incoming
            : ((base.host == "mac" && base.p2p != nil) ? base : nil)
        let p2pVal = macEntry?.p2p ?? newer.p2p ?? older.p2p
        let p2pMsVal = macEntry?.p2pMs ?? newer.p2pMs ?? older.p2pMs
        let p2pDetVal = (macEntry?.p2pDetail?.isEmpty == false ? macEntry?.p2pDetail : nil)
            ?? (newer.p2pDetail?.isEmpty == false ? newer.p2pDetail : older.p2pDetail)

        return ExitCapability(
            provider: newer.provider,
            code: newer.code,
            ts: newer.ts,
            host: newer.host ?? older.host,
            agy: newer.agy ?? older.agy,
            agyMs: newer.agyMs ?? older.agyMs,
            agyDetail: (newer.agyDetail?.isEmpty == false ? newer.agyDetail : older.agyDetail),
            p2p: p2pVal,
            p2pMs: p2pMsVal,
            p2pDetail: p2pDetVal,
            yt: newer.yt ?? older.yt,
            ytGl: (newer.ytGl?.isEmpty == false ? newer.ytGl : older.ytGl),
            ytDetail: (newer.ytDetail?.isEmpty == false ? newer.ytDetail : older.ytDetail),
            ai: newer.ai ?? older.ai,
            aiDetail: (newer.aiDetail?.isEmpty == false ? newer.aiDetail : older.aiDetail)
        )
    }

    static func loadMerged() -> [String: ExitCapability] {
        var result: [String: ExitCapability] = [:]

        func cleanLegacyYT(_ rec: ExitCapability) -> ExitCapability {
            let det = rec.ytDetail ?? ""
            let isLegacyGeo = det.contains("Google считает RU") || (det.hasPrefix("OK · GL=") && !det.contains("играет"))
            guard isLegacyGeo else { return rec }
            return ExitCapability(
                provider: rec.provider, code: rec.code, ts: rec.ts, host: rec.host,
                agy: rec.agy, agyMs: rec.agyMs, agyDetail: rec.agyDetail,
                p2p: rec.p2p, p2pMs: rec.p2pMs, p2pDetail: rec.p2pDetail,
                yt: nil, ytGl: rec.ytGl, ytDetail: nil,
                ai: rec.ai, aiDetail: rec.aiDetail
            )
        }

        func absorb(_ map: [String: ExitCapability]?) {
            guard let map else { return }
            for (_, rawRec) in map {
                let rec = cleanLegacyYT(rawRec)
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

enum SotaPhase: Equatable {
    case idle
    case switching(from: String?, to: String, stage: String)
    case probing(tag: String)
}

/// Process-lifetime state shared between menu bar tray and floating popover.
/// Keeps switch/probe progress alive even if the user closes and reopens the popover.
final class SotaSessionState: ObservableObject {
    static let shared = SotaSessionState()

    @Published var phase: SotaPhase = .idle
    @Published var activeTag: String = ""
    @Published var resolvedTag: String = ""
    @Published var isOffline: Bool = false
    @Published var isManualOff: Bool = false
    @Published var exitCaps: [String: ExitCapability] = [:]
    @Published var lastError: String? = nil
    @Published var providerName: String = "sota"

    var onTrayUpdate: (() -> Void)?
    var onSwitchSettled: ((Bool, Bool, Bool) -> Void)? // (ok, agyBroken, isOff)

    private var stageWorkItem: DispatchWorkItem?

    var isSwitching: Bool {
        if case .switching = phase { return true }
        return false
    }

    var isProbing: Bool {
        if case .probing = phase { return true }
        return false
    }

    var isTransitioning: Bool {
        isSwitching || isProbing
    }

    var switchingTargetTag: String? {
        if case .switching(_, let to, _) = phase { return to }
        return nil
    }

    var activeCap: ExitCapability? {
        let target = resolvedTag.isEmpty ? activeTag : resolvedTag
        guard !target.isEmpty, target != "direct" else { return nil }
        let key = SotaCountryItem.normalizedCapKey(provider: providerName, tag: target)
        return exitCaps[key]
    }

    func notifyTray() {
        onTrayUpdate?()
    }

    func startProbe(delay: TimeInterval = 0.0, notifySettled: Bool = false) {
        let target = resolvedTag.isEmpty ? activeTag : resolvedTag
        guard !target.isEmpty, target != "direct", !isOffline, !isManualOff else {
            if notifySettled {
                onSwitchSettled?(true, false, true)
            }
            return
        }
        phase = .probing(tag: target)
        notifyTray()

        SotaClashClient.probeActiveInBackground(delay: delay) { [weak self] merged in
            guard let self else { return }
            self.exitCaps = merged
            if case .probing = self.phase {
                self.phase = .idle
            }
            self.notifyTray()
            if notifySettled {
                let agyBroken = (self.activeCap?.agy == false)
                self.onSwitchSettled?(true, agyBroken, false)
            }
        }
    }

    func startSwitch(to tag: String, isOnDemand: Bool) {
        guard !isSwitching else { return }
        stageWorkItem?.cancel()
        stageWorkItem = nil
        lastError = nil

        let fromTag = (isOffline || isManualOff || activeTag == "direct" || activeTag.isEmpty) ? nil : activeTag
        let shortTo = SotaCountryItem.shortDisplayCode(tag: tag)

        let initialStage: String
        if tag == "direct" {
            initialStage = "Останавливаю демон (снимаю utun98)..."
        } else if isOffline || isManualOff {
            initialStage = "Запускаю туннель \(shortTo)..."
        } else if isOnDemand {
            initialStage = "Получаю узел \(shortTo)..."
        } else {
            initialStage = "Переключаю на \(shortTo)..."
        }

        phase = .switching(from: fromTag, to: tag, stage: initialStage)
        notifyTray()

        if tag != "direct" && (isOnDemand || isOffline || isManualOff) {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if case .switching(let f, let t, _) = self.phase, t == tag {
                    self.phase = .switching(from: f, to: t, stage: "Перезапускаю туннель utun98...")
                    self.notifyTray()
                }
            }
            stageWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: item)
        }

        let finishSwitch: (Bool, String?, String?, String?, Bool) -> Void = { [weak self] ok, err, newActive, newResolved, isOff in
            guard let self else { return }
            self.stageWorkItem?.cancel()
            self.stageWorkItem = nil

            if !ok {
                self.phase = .idle
                self.lastError = err ?? "Ошибка переключения"
                self.notifyTray()
                self.onSwitchSettled?(false, false, false)
                return
            }

            if isOff {
                self.isOffline = true
                self.isManualOff = true
                self.activeTag = "direct"
                self.resolvedTag = "direct"
                self.phase = .idle
                self.notifyTray()
                self.onSwitchSettled?(true, false, true)
                return
            }

            self.isOffline = false
            self.isManualOff = false
            self.activeTag = newActive ?? tag
            self.resolvedTag = newResolved ?? self.activeTag
            self.startProbe(delay: 0.7, notifySettled: true)
        }

        if tag == "direct" {
            SotaClashClient.realOff { ok, err in
                finishSwitch(ok, err, "direct", "direct", true)
            }
            return
        }

        if isOffline || isManualOff {
            SotaClashClient.realOn(tag: tag) { ok, err, active, resolved in
                finishSwitch(ok, err, active, resolved, false)
            }
            return
        }

        SotaClashClient.switchTo(tag: tag) { ok, err, active, resolved in
            finishSwitch(ok, err, active, resolved, false)
        }
    }
}

// MARK: - Clash & CLI Client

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
        let rawErr = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let out = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let msg: String
        if rawErr.contains("Traceback (") {
            let lines = rawErr.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            msg = lines.last ?? rawErr
        } else {
            msg = rawErr
        }
        return (proc.terminationStatus == 0, msg.isEmpty ? out : msg)
    }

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
                provider: nil,
                bt_via: nil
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
    @Published var loadedTags: Set<String> = []
    @Published var selectedIndex: Int = 0
    @Published var statusMessage: String? = nil

    let session = SotaSessionState.shared

    var onDismiss: (() -> Void)?
    var onCountryChanged: ((String?, String?) -> Void)?

    var providerLabel: String {
        if let p = activeItem?.provider?.uppercased(), !p.isEmpty {
            return p
        }
        if let p = items.first(where: { $0.provider != nil && $0.tag != "direct" && $0.tag != "BLANC-SK" })?.provider?.uppercased() {
            return p
        }
        return session.providerName.uppercased()
    }

    var activeItem: SotaCountryItem? {
        let target = session.resolvedTag.isEmpty ? session.activeTag : session.resolvedTag
        guard !target.isEmpty, target != "direct" else { return nil }
        return items.first(where: { $0.tag == target })
    }

    var totalExitCount: Int {
        items.filter { $0.tag != "direct" }.count
    }

    func cap(for item: SotaCountryItem) -> ExitCapability? {
        guard item.tag != "direct" else { return nil }
        let raw = session.exitCaps[item.capKey]
        // When Mac sing-box routes protocol:bittorrent -> BLANC-SK, any Sota country inherits working P2P
        if let via = item.bt_via, !via.isEmpty {
            let viaKey = SotaCountryItem.normalizedCapKey(provider: nil, tag: via)
            if let viaCap = session.exitCaps[viaKey], viaCap.p2p == true, raw?.p2p != true {
                let p2pDet = viaCap.p2pMs.map { "OK · авто-роут B-SK (\($0) ms)" } ?? "OK · авто-роут через B-SK"
                if let r = raw {
                    return ExitCapability(
                        provider: r.provider, code: r.code, ts: r.ts, host: r.host,
                        agy: r.agy, agyMs: r.agyMs, agyDetail: r.agyDetail,
                        p2p: true, p2pMs: viaCap.p2pMs, p2pDetail: p2pDet,
                        yt: r.yt, ytGl: r.ytGl, ytDetail: r.ytDetail,
                        ai: r.ai, aiDetail: r.aiDetail
                    )
                }
                return ExitCapability(
                    provider: (item.provider ?? "sota").lowercased(), code: item.code.uppercased(),
                    ts: viaCap.ts, host: "seed",
                    agy: nil, agyMs: nil, agyDetail: nil,
                    p2p: true, p2pMs: viaCap.p2pMs, p2pDetail: p2pDet,
                    yt: nil, ytGl: nil, ytDetail: nil,
                    ai: nil, aiDetail: nil
                )
            }
        }
        return raw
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
        switch session.phase {
        case .switching(_, _, let stage):
            return stage
        case .probing:
            return "Проверяю AGY · P2P · YT · AI..."
        case .idle:
            if !activeFilters.isEmpty || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let shown = filteredItems.filter { $0.tag != "direct" }.count
                return "\(shown) из \(totalExitCount) подходят под фильтр"
            }
            return "\(totalExitCount) стран · 0 сканов Sota API"
        }
    }

    var footerRightText: String {
        switch session.phase {
        case .switching:
            return "переключаю"
        case .probing:
            return "тест"
        case .idle:
            guard let c = session.activeCap else {
                return session.isOffline || session.activeTag == "direct" ? "VPN выкл" : "кэш"
            }
            return "кэш · \(Self.formatAge(ts: c.ts, host: c.host))"
        }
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
        statusMessage = session.lastError
        session.exitCaps = ExitCapStore.loadMerged()

        if session.exitCaps.isEmpty {
            SotaClashClient.ensureSeedIfNeeded { [weak self] merged in
                self?.session.exitCaps = merged
                self?.session.notifyTray()
            }
        }

        // Hook completion callback for this live popover instance
        session.onSwitchSettled = { [weak self] ok, agyBroken, isOff in
            guard let self else { return }
            self.onCountryChanged?(self.session.activeTag, self.session.resolvedTag)
            if !ok {
                self.statusMessage = self.session.lastError
                return
            }
            // Reload countries list so newly-built gate reflects live status
            DispatchQueue.global(qos: .userInitiated).async {
                let state = SotaClashClient.fetchState()
                let countries = SotaClashClient.loadCountries(availableTags: state?.all ?? [])
                DispatchQueue.main.async {
                    self.items = countries
                    self.loadedTags = Set(state?.all ?? [])
                }
            }
            // Keep popover open if AGY failed so user immediately sees the AGY! warning;
            // otherwise auto-dismiss cleanly after letting the checkmark + fresh icons settle.
            if !agyBroken {
                let wait: TimeInterval = isOff ? 0.35 : 0.65
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, !self.session.isTransitioning else { return }
                    self.onDismiss?()
                }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = SotaClashClient.fetchState()
            let manualOff = SotaClashClient.isManualOff()
            let countries = SotaClashClient.loadCountries(availableTags: state?.all ?? [])
            DispatchQueue.main.async {
                guard let self else { return }
                self.items = countries
                self.loadedTags = Set(state?.all ?? [])
                if let p = countries.first(where: { $0.provider != nil && $0.tag != "direct" && $0.tag != "BLANC-SK" })?.provider {
                    self.session.providerName = p.lowercased()
                }
                guard !self.session.isTransitioning else { return }
                if let state {
                    self.session.isOffline = false
                    self.session.isManualOff = false
                    self.session.activeTag = state.active
                    self.session.resolvedTag = state.resolved
                    self.statusMessage = self.session.lastError
                    self.session.notifyTray()
                    self.maybeAutoProbeActive()
                } else {
                    self.session.isOffline = true
                    self.session.isManualOff = manualOff
                    self.session.activeTag = manualOff ? "direct" : ""
                    self.session.resolvedTag = manualOff ? "direct" : ""
                    self.statusMessage = manualOff ? "Демон остановлен (utun98 снят)" : "vpn-tun не отвечает (:9090)"
                    self.session.notifyTray()
                }
            }
        }
    }

    private func maybeAutoProbeActive() {
        guard !session.isOffline, !session.isManualOff, session.activeTag != "direct", !session.activeTag.isEmpty else { return }
        let now = Int(Date().timeIntervalSince1970)
        if let c = session.activeCap, c.host != "seed", (now - c.ts) < 1800 {
            return
        }
        probeActiveNow()
    }

    func probeActiveNow() {
        guard !session.isTransitioning, !session.isOffline, !session.isManualOff, session.activeTag != "direct" else { return }
        session.startProbe(delay: 0.0, notifySettled: false)
    }

    func moveSelection(_ delta: Int) {
        guard !session.isSwitching else { return }
        let count = filteredItems.count
        guard count > 0 else { return }
        selectedIndex = max(0, min(count - 1, selectedIndex + delta))
    }

    func pickSelected() {
        guard !session.isSwitching else { return }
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
        guard !session.isSwitching else { return }
        if session.isOffline || session.isManualOff || session.activeTag == "direct" {
            let preferred = items.contains(where: { $0.tag == "AUTO" }) ? "AUTO" : (items.first(where: { $0.tag != "direct" })?.tag ?? "AUTO")
            pickTag(preferred)
        } else {
            pickTag("direct")
        }
    }

    func pickTag(_ tag: String) {
        guard !session.isSwitching else { return }
        statusMessage = nil
        let isOnDemand = (tag != "direct") && !loadedTags.contains(tag)
        session.startSwitch(to: tag, isOnDemand: isOnDemand)
    }
}

// MARK: - Monochrome UI Components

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

private struct PulsingCapIcons: View {
    let cap: ExitCapability?
    let isPulsing: Bool
    @State private var dim = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ExitCapFilter.allCases) { f in
                CapIconSlot(filter: f, value: f.value(in: cap))
            }
        }
        .opacity(isPulsing ? (dim ? 0.25 : 0.85) : 1.0)
        .onAppear { updateAnim(isPulsing) }
        .onChange(of: isPulsing) { _, active in updateAnim(active) }
    }

    private func updateAnim(_ active: Bool) {
        if active {
            withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                dim = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                dim = false
            }
        }
    }
}

private struct IndeterminateProgressLine: View {
    let active: Bool
    @State private var travel = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.primary.opacity(active ? 0.12 : 0.18))
                if active {
                    Capsule()
                        .fill(Color.primary.opacity(0.82))
                        .frame(width: max(64, geo.size.width * 0.30))
                        .offset(x: travel ? geo.size.width : -max(64, geo.size.width * 0.30))
                }
            }
        }
        .frame(height: active ? 1.75 : 0.75)
        .clipped()
        .onAppear {
            if active { startSlide() }
        }
        .onChange(of: active) { _, on in
            if on {
                travel = false
                DispatchQueue.main.async { startSlide() }
            } else {
                travel = false
            }
        }
    }

    private func startSlide() {
        withAnimation(.linear(duration: 1.05).repeatForever(autoreverses: false)) {
            travel = true
        }
    }
}

// MARK: - Monochrome SwiftUI Picker View (Variant A + Live Transition UX)

private struct SotaPickerView: View {
    @ObservedObject var model: SotaPickerModel
    @ObservedObject var session: SotaSessionState
    @FocusState private var searchFocused: Bool

    private var activeBadgeText: String {
        switch session.phase {
        case .switching(let from, let to, _):
            let toCode = SotaCountryItem.shortDisplayCode(tag: to)
            if let from, !from.isEmpty, from != "direct" {
                let fromCode = SotaCountryItem.shortDisplayCode(tag: from)
                return "\(fromCode) → \(toCode)"
            }
            return "→ \(toCode)"
        case .probing(let tag):
            return SotaCountryItem.shortDisplayCode(tag: tag)
        case .idle:
            if session.isManualOff || session.activeTag == "direct" { return "OFF" }
            if session.isOffline { return "DOWN" }
            let display = model.activeItem?.displayCode ?? SotaCountryItem.shortDisplayCode(tag: session.activeTag)
            if session.activeTag == "AUTO" && !session.resolvedTag.isEmpty && session.resolvedTag != "AUTO" {
                return "AUTO → \(session.resolvedTag)"
            }
            return display.isEmpty ? "..." : display
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Text(model.providerLabel)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Color.primary.opacity(0.45))

                HStack(spacing: 4) {
                    if session.isSwitching {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.55)
                            .frame(width: 10, height: 10)
                    }
                    Text(activeBadgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                }
                .foregroundColor(
                    (!session.isSwitching && (session.activeTag == "direct" || session.isOffline))
                        ? Color(nsColor: .windowBackgroundColor)
                        : Color.primary.opacity(0.92)
                )
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(
                            (!session.isSwitching && (session.activeTag == "direct" || session.isOffline))
                                ? Color.primary.opacity(0.88)
                                : Color.primary.opacity(session.isSwitching ? 0.16 : 0.10)
                        )
                )

                // Live status indicator for currently active exit
                if case .probing = session.phase {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.52)
                            .frame(width: 9, height: 9)
                        Text("тест")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(Color.primary.opacity(0.62))
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                } else if !session.isSwitching && !session.isOffline && !session.isManualOff && session.activeTag != "direct",
                          let curCap = session.activeCap {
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
                        .foregroundColor(Color.primary.opacity(session.isProbing ? 0.90 : 0.55))
                        .rotationEffect(.degrees(session.isProbing ? 360 : 0))
                        .animation(
                            session.isProbing
                                ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                                : .default,
                            value: session.isProbing
                        )
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(session.isTransitioning || session.isOffline || session.activeTag == "direct")
                .help("Перепроверить текущий активный выход (0 запросов к Sota API)")

                Button {
                    model.toggleOnOff()
                } label: {
                    Text((session.isOffline || session.isManualOff || session.activeTag == "direct") ? "ON" : "OFF")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color.primary.opacity(session.isSwitching ? 0.35 : 0.78))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .stroke(Color.primary.opacity(session.isSwitching ? 0.10 : 0.22), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .disabled(session.isSwitching)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 7)
            .fixedSize(horizontal: false, vertical: true)

            // Search / input box
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Color.primary.opacity(0.40))
                TextField("Код, страна или agy / p2p...", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .focused($searchFocused)
                    .disabled(session.isSwitching)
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
            .fixedSize(horizontal: false, vertical: true)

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
                    .disabled(session.isSwitching)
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
            .fixedSize(horizontal: false, vertical: true)

            if let msg = model.statusMessage, !msg.isEmpty {
                Text(msg)
                    .font(.system(size: 10))
                    .foregroundColor(Color.primary.opacity(0.70))
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Sleek divider that animates as a monochrome progress line while switching/probing
            IndeterminateProgressLine(active: session.isTransitioning)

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
                .padding(.trailing, 20) // matches gap(6) + statusSlot(14)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4.5)
            .padding(.bottom, 3.5)
            .fixedSize(horizontal: false, vertical: true)

            Divider().opacity(0.16)

            // Country list (flexible height so footer never clips)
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
                                let isCur = (item.tag == session.activeTag)
                                let isTarget = (item.tag == session.switchingTargetTag)
                                let isProbingThis = (session.isProbing && isCur)
                                let isSel = (idx == model.selectedIndex && !session.isSwitching)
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
                                            .foregroundColor(Color.primary.opacity((isCur || isTarget) ? 1.0 : 0.86))
                                            .frame(width: 36, alignment: .leading)

                                        Text(item.shortName)
                                            .font(.system(size: 11, weight: (isCur || isTarget) ? .semibold : .regular))
                                            .foregroundColor(Color.primary.opacity((isCur || isTarget) ? 0.96 : 0.72))
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Spacer(minLength: 4)

                                        if item.tag != "direct" {
                                            PulsingCapIcons(cap: itemCap, isPulsing: isProbingThis)
                                        }

                                        ZStack {
                                            if isTarget {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                    .scaleEffect(0.55)
                                            } else if isCur {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 9.5, weight: .bold))
                                                    .foregroundColor(Color.primary.opacity(session.isSwitching ? 0.35 : 0.92))
                                            }
                                        }
                                        .frame(width: 14, height: 14)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(
                                                isTarget ? Color.primary.opacity(0.16) :
                                                (isSel ? Color.primary.opacity(0.14) :
                                                (isCur ? Color.primary.opacity(0.06) : Color.clear))
                                            )
                                    )
                                    .opacity(session.isSwitching && !isTarget ? 0.48 : 1.0)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(session.isSwitching)
                                .help(model.tooltip(for: item))
                                .id(item.id)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                }
                .frame(maxHeight: .infinity)
                .onChange(of: model.selectedIndex) { _, newIdx in
                    let list = model.filteredItems
                    if newIdx >= 0 && newIdx < list.count {
                        proxy.scrollTo(list[newIdx].id, anchor: .center)
                    }
                }
            }

            Divider().opacity(0.25)

            // Footer strip (pinned, never clipped)
            HStack(spacing: 6) {
                Text(model.footerLeftText)
                    .font(.system(size: 9.5, weight: session.isTransitioning ? .medium : .regular))
                    .foregroundColor(Color.primary.opacity(session.isTransitioning ? 0.78 : 0.44))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(model.footerRightText)
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundColor(Color.primary.opacity(0.44))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.14))
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 312, height: 456)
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
        panel?.contentViewController = nil
        panel = nil
        model = nil
        SotaSessionState.shared.onSwitchSettled = nil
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
        let h: CGFloat = 456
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
        p.contentViewController = NSHostingController(rootView: SotaPickerView(model: m, session: SotaSessionState.shared))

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
