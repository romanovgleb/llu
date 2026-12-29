import Foundation

// MARK: - Snapshot model written by the pump app, read by the widget extension.

struct ProviderRow: Codable, Identifiable {
    var id: String { name }
    let name: String
    let ok: Bool
    let pct: Double
    let detail: String
    let kind: String      // quota | spend | count | balance
    let amount: String
    let plan: String?
    let planUntil: String?
    let error: String?
    var resetAt: String? = nil    // ISO-8601 UTC reset timestamp
    var spend24h: String? = nil   // trailing 24h spend (DeepSeek)
    var spend7d: String? = nil    // trailing 7d spend (DeepSeek)
    var lastOkAt: Date? = nil     // pump bookkeeping: when this row last returned live data
}

struct HostStat: Codable {
    let cpu: Int
    let ram: Int
    let agents: Int?
    let ts: Int

    var ageSeconds: Int {
        guard ts > 0 else { return Int.max }
        return max(0, Int(Date().timeIntervalSince1970) - ts)
    }

    var isOnline: Bool {
        ts > 0 && ageSeconds <= 600
    }

    var offlineLabel: String {
        guard ts > 0 else { return "off" }
        let age = ageSeconds
        if age >= 86400 { return "sleep \(age / 86400)d" }
        if age >= 3600 { return "sleep \(age / 3600)h" }
        return "off \(max(1, age / 60))m"
    }
}

struct SotaNode: Codable, Identifiable {
    var id: String { code }
    let code: String
    let ms: Int
}

struct ExitCapability: Codable, Equatable {
    let provider: String
    let code: String
    let ts: Int
    let host: String?
    let agy: Bool?
    let agyMs: Int?
    let agyDetail: String?
    let p2p: Bool?
    let p2pMs: Int?
    let p2pDetail: String?
    let yt: Bool?
    let ytGl: String?
    let ytDetail: String?
    let ai: Bool?
    let aiDetail: String?

    enum CodingKeys: String, CodingKey {
        case provider, code, ts, host, agy, p2p, yt, ai
        case agyMs = "agy_ms"
        case agyDetail = "agy_detail"
        case p2pMs = "p2p_ms"
        case p2pDetail = "p2p_detail"
        case ytGl = "yt_gl"
        case ytDetail = "yt_detail"
        case aiDetail = "ai_detail"
    }
}

struct SotaStatus: Codable {
    let active: String
    let activeOk: Bool?
    let activeMs: Int?
    let agyNodes: [SotaNode]
    let probedEpoch: Int?
    var exitCaps: [String: ExitCapability]? = nil
}

struct LLUSnapshot: Codable {
    var fetchedAt: Date
    var providers: [ProviderRow]
    var hosts: [String: HostStat]? = nil
    var sota: SotaStatus? = nil
    var macSotaActive: String? = nil
    var macSotaResolved: String? = nil

    static let sample: LLUSnapshot = {
        let now = Int(Date().timeIntervalSince1970)
        return LLUSnapshot(
            fetchedAt: Date(),
            providers: [
                ProviderRow(name: "AGY G 5h", ok: true, pct: 8, detail: "3h10m", kind: "quota", amount: "", plan: "Pro", planUntil: nil, error: "", resetAt: "2026-12-20T19:20:14Z"),
                ProviderRow(name: "AGY G wk", ok: true, pct: 9, detail: "6d Dec 27", kind: "quota", amount: "", plan: "Pro", planUntil: nil, error: "", resetAt: "2026-12-27T08:06:26Z"),
                ProviderRow(name: "AGY 3p 5h", ok: true, pct: 0, detail: "", kind: "quota", amount: "", plan: "Pro", planUntil: nil, error: "", resetAt: nil),
                ProviderRow(name: "AGY 3p wk", ok: true, pct: 100, detail: "5d Dec 25", kind: "quota", amount: "", plan: "Pro", planUntil: nil, error: "", resetAt: "2026-12-25T22:43:46Z"),
                ProviderRow(name: "DeepSeek", ok: true, pct: 0, detail: "", kind: "balance", amount: "$23.02", plan: "PAYG", planUntil: nil, error: "", spend24h: "$0.02", spend7d: "$2.05"),
            ],
            hosts: [
                "mac": HostStat(cpu: 24, ram: 68, agents: 0, ts: now),
                "rog": HostStat(cpu: 18, ram: 53, agents: 3, ts: now),
                "corp": HostStat(cpu: 14, ram: 44, agents: 1, ts: now),
            ],
            sota: SotaStatus(
                active: "FI",
                activeOk: true,
                activeMs: 193,
                agyNodes: [
                    SotaNode(code: "FI", ms: 193),
                    SotaNode(code: "LT", ms: 391),
                    SotaNode(code: "RO", ms: 508),
                    SotaNode(code: "IL", ms: 666),
                ],
                probedEpoch: now
            )
        )
    }()
}

extension ProviderRow {
    /// Primary bright value column: %, $ or count — keeps every row aligned.
    var value: String {
        switch kind {
        case "spend", "quota": return String(format: "%.0f%%", pct)
        case "count", "balance": return amount
        default: return amount.isEmpty ? String(format: "%.0f%%", pct) : amount
        }
    }

    var barIsGhost: Bool { kind == "balance" || kind == "count" }

    var groupName: String {
        if name.hasPrefix("AGY") { return "AGY" }
        if name.hasPrefix("Codex") { return "CODEX" }
        if name.hasPrefix("Cursor") { return "CURSOR" }
        if name.hasPrefix("GLM") { return "GLM" }
        if name.hasPrefix("Kimi") { return "KIMI" }
        if name.hasPrefix("Groq") { return "GROQ" }
        if name.hasPrefix("DeepSeek") { return "DEEPSEEK" }
        return "OTHER"
    }
}

enum SnapshotStore {
    static let groupId = "group.ru.romanovgleb.llu"   // unused, kept for docs

    static var url: URL {
        let dir: URL
        if getenv("APP_SANDBOX_CONTAINER_ID") != nil {
            // sandboxed extension: home is already the container Data dir
            dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/LLUWidget", isDirectory: true)
        } else {
            // unsandboxed pump app: write into the extension's container
            dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Containers/ru.romanovgleb.llu.widget/Data/Library/Application Support/LLUWidget", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("snapshot.json")
    }

    static func write(_ snapshot: LLUSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }

    static func load() -> LLUSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(LLUSnapshot.self, from: data)
    }
}
