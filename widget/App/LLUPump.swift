import Darwin
import Foundation
import SQLite3

// MARK: - Pump: runs llu --json, collects zero-load local Mac metrics, syncs with edge feed, writes snapshot.

enum LLUPump {
    struct FetchError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Hard cap so a hung provider HTTP call cannot pin the menu-bar app forever.
    private static let runTimeout: TimeInterval = 45
    private static let stickyWindow: TimeInterval = 600

    private static var prevCpuTicks: (active: UInt64, total: UInt64)?

    static let scriptPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("base/code/llu/llm_usage.py").path

    private static var feedEnvPath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/llu-mobile/feed.env")
    }

    private static var t3StateDBPath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata/statev2.sqlite")
    }

    static func refresh() throws {
        let previous = SnapshotStore.load()
        let feedEnv = loadEnvFile(feedEnvPath)

        // 1. Zero-load local Mac stats (<1 ms total, no subprocesses).
        let macStat = readLocalMacStats()
        if let base = feedBaseURL(from: feedEnv),
           let hostTok = feedEnv["LLU_FEED_HOST_TOKEN"] ?? feedEnv["LLU_FEED_WRITE_TOKEN"],
           !hostTok.isEmpty {
            pushMacHostStat(macStat, baseURL: base, token: hostTok)
        }

        // 2. Pull shared ROG + Corp + Sota telemetry from edge (single lightweight GET).
        let edgeSnap = fetchEdgeSnapshot(feedEnv: feedEnv)

        // 3. Run local llu --json (falls back to edge AGY/DeepSeek rows if local llu fails).
        var rows: [ProviderRow] = []
        do {
            let output = try runLLU()
            if let data = output.data(using: .utf8),
               let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let providers = raw["providers"] as? [[String: Any]],
               !providers.isEmpty {
                rows = providers.map { p in
                    ProviderRow(
                        name: p["name"] as? String ?? "?",
                        ok: p["ok"] as? Bool ?? false,
                        pct: (p["pct"] as? Double) ?? ((p["pct"] as? NSNumber)?.doubleValue ?? 0),
                        detail: p["detail"] as? String ?? "",
                        kind: p["kind"] as? String ?? "quota",
                        amount: p["amount"] as? String ?? "",
                        plan: p["plan"] as? String,
                        planUntil: p["planUntil"] as? String,
                        error: p["error"] as? String ?? "",
                        resetAt: (p["resetAt"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        spend24h: (p["spend24h"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        spend7d: (p["spend7d"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        lastOkAt: nil)
                }
            }
        } catch {
            NSLog("LLUPump: local llu failed, checking edge fallback: \(error.localizedDescription)")
        }

        if !rows.contains(where: \.ok), let edgeRows = edgeSnap?.fallbackProviders, !edgeRows.isEmpty {
            rows = edgeRows
        }
        guard rows.contains(where: \.ok) else {
            throw FetchError(message: "no live providers from local llu or edge feed")
        }

        // 4. Merge hosts (fresh local Mac + edge ROG/Corp with sticky previous fallback).
        var mergedHosts = previous?.hosts ?? [:]
        if let edgeHosts = edgeSnap?.hosts {
            for (k, v) in edgeHosts where k != "mac" {
                mergedHosts[k] = v
            }
        }
        mergedHosts["mac"] = macStat

        let mergedSota = edgeSnap?.sota ?? previous?.sota
        let localSota = SotaClashClient.fetchState()

        try SnapshotStore.write(
            LLUSnapshot(
                fetchedAt: Date(),
                providers: stickify(rows, previous: previous),
                hosts: mergedHosts,
                sota: mergedSota,
                macSotaActive: localSota?.active ?? previous?.macSotaActive,
                macSotaResolved: localSota?.resolved ?? previous?.macSotaResolved
            )
        )
    }

    static func updateMacSotaInSnapshot(active: String, resolved: String?) {
        guard var snap = SnapshotStore.load() else { return }
        snap.macSotaActive = active
        snap.macSotaResolved = resolved
        try? SnapshotStore.write(snap)
    }

    static func stickify(_ rows: [ProviderRow], previous: LLUSnapshot?) -> [ProviderRow] {
        guard let previous else { return rows }
        let now = Date()
        return rows.map { row in
            guard !row.ok,
                  let prev = previous.providers.first(where: { $0.name == row.name }),
                  prev.ok else { return row }
            let lastOkAt = prev.lastOkAt ?? previous.fetchedAt
            guard now.timeIntervalSince(lastOkAt) < stickyWindow else { return row }
            var kept = prev
            kept.lastOkAt = lastOkAt
            return kept
        }
    }

    // MARK: - Zero-load local Mac metrics (Mach + read-only SQLite)

    private static func readLocalMacStats() -> HostStat {
        HostStat(
            cpu: readMacCpuPct(),
            ram: readMacRamPct(),
            agents: readMacAgentsCount(),
            ts: Int(Date().timeIntervalSince1970)
        )
    }

    private static func readMacCpuPct() -> Int {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCpuInfo
        )
        if kr == KERN_SUCCESS, let info = cpuInfo, numCPUs > 0 {
            defer {
                let byteCount = vm_size_t(Int(numCpuInfo) * MemoryLayout<integer_t>.stride)
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
            }
            var active: UInt64 = 0
            var total: UInt64 = 0
            let stride = Int(CPU_STATE_MAX)
            for i in 0..<Int(numCPUs) {
                let base = i * stride
                let user = UInt64(max(0, info[base + Int(CPU_STATE_USER)]))
                let sys = UInt64(max(0, info[base + Int(CPU_STATE_SYSTEM)]))
                let nice = UInt64(max(0, info[base + Int(CPU_STATE_NICE)]))
                let idle = UInt64(max(0, info[base + Int(CPU_STATE_IDLE)]))
                active += user + sys + nice
                total += user + sys + nice + idle
            }
            defer { prevCpuTicks = (active, total) }
            if let prev = prevCpuTicks, total > prev.total {
                let dt = total - prev.total
                let da = active >= prev.active ? active - prev.active : 0
                return min(100, max(0, Int((Double(da) / Double(dt) * 100.0).rounded())))
            }
        }
        // First-tick fallback before we have two CPU tick samples.
        var loads: [Double] = [0]
        if getloadavg(&loads, 1) == 1 {
            let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
            return min(100, max(0, Int((loads[0] / Double(cores) * 100.0).rounded())))
        }
        return 0
    }

    private static func readMacRamPct() -> Int {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let pageSize = UInt64(vm_kernel_page_size)
        let usedPages = UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        let totalMem = ProcessInfo.processInfo.physicalMemory
        guard totalMem > 0 else { return 0 }
        let pct = Double(usedPages * pageSize) / Double(totalMem) * 100.0
        return min(100, max(0, Int(pct.rounded())))
    }

    private static func readMacAgentsCount() -> Int {
        let path = t3StateDBPath.path
        guard FileManager.default.isReadableFile(atPath: path) else { return 0 }
        var db: OpaquePointer?
        let uri = "file:\(path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return 0
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1000)
        sqlite3_exec(handle, "PRAGMA query_only=ON;", nil, nil, nil)

        let runsSql = """
        SELECT COUNT(DISTINCT r.thread_id)
        FROM orchestration_v2_projection_runs r
        JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id
        WHERE r.status IN ('queued','preparing','starting','running')
          AND r.completed_at IS NULL
          AND t.deleted_at IS NULL
          AND t.archived_at IS NULL;
        """
        var total = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, runsSql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            if sqlite3_step(s) == SQLITE_ROW {
                total += max(0, Int(sqlite3_column_int(s, 0)))
            }
            sqlite3_finalize(s)
        }

        let subSql = """
        SELECT COUNT(DISTINCT s.subagent_id)
        FROM orchestration_v2_projection_subagents s
        JOIN orchestration_v2_projection_threads t ON t.thread_id = s.thread_id
        WHERE s.completed_at IS NULL
          AND s.status NOT IN ('completed','failed','cancelled','interrupted','idle','stopped')
          AND t.deleted_at IS NULL
          AND t.archived_at IS NULL
          AND (
            s.child_thread_id IS NULL
            OR s.child_thread_id NOT IN (
              SELECT r.thread_id FROM orchestration_v2_projection_runs r
              WHERE r.status IN ('queued','preparing','starting','running')
                AND r.completed_at IS NULL
            )
          );
        """
        var subStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, subSql, -1, &subStmt, nil) == SQLITE_OK, let ss = subStmt {
            if sqlite3_step(ss) == SQLITE_ROW {
                total += max(0, Int(sqlite3_column_int(ss, 0)))
            }
            sqlite3_finalize(ss)
        }
        return total
    }

    // MARK: - Edge feed sync (push Mac load, pull ROG/Corp/Sota)

    private struct EdgePayload {
        let hosts: [String: HostStat]
        let sota: SotaStatus?
        let fallbackProviders: [ProviderRow]
    }

    private static func loadEnvFile(_ url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let idx = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
                v = String(v.dropFirst().dropLast())
            }
            out[k] = v
        }
        return out
    }

    private static func feedBaseURL(from env: [String: String]) -> String? {
        guard let snapURL = env["LLU_FEED_URL"], !snapURL.isEmpty,
              let slash = snapURL.lastIndex(of: "/") else { return nil }
        return String(snapURL[..<slash])
    }

    private static func syncHTTPRequest(_ req: URLRequest, timeout: TimeInterval = 5.0) -> (Int, Data?) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var body: Data?
        let task = session.dataTask(with: req) { data, resp, _ in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            body = data
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 1.0)
        return (status, body)
    }

    private static func pushMacHostStat(_ stat: HostStat, baseURL: String, token: String) {
        guard let url = URL(string: "\(baseURL)/host/mac") else { return }
        var payload: [String: Any] = ["cpu": stat.cpu, "ram": stat.ram, "ts": stat.ts]
        if let ag = stat.agents { payload["agents"] = ag }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.httpBody = data
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("LLUWidgetPump/1.2", forHTTPHeaderField: "User-Agent")
        _ = syncHTTPRequest(req, timeout: 4.5)
    }

    private static func fetchEdgeSnapshot(feedEnv: [String: String]) -> EdgePayload? {
        guard let urlStr = feedEnv["LLU_FEED_URL"],
              let readTok = feedEnv["LLU_FEED_READ_TOKEN"],
              !urlStr.isEmpty, !readTok.isEmpty,
              let url = URL(string: urlStr) else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(readTok)", forHTTPHeaderField: "Authorization")
        req.setValue("LLUWidgetPump/1.2", forHTTPHeaderField: "User-Agent")
        let (code, data) = syncHTTPRequest(req, timeout: 5.0)
        guard code == 200, let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        var hosts: [String: HostStat] = [:]
        if let hdict = root["hosts"] as? [String: Any] {
            for (name, val) in hdict {
                guard let obj = val as? [String: Any],
                      let cpu = (obj["cpu"] as? NSNumber)?.intValue,
                      let ram = (obj["ram"] as? NSNumber)?.intValue else { continue }
                let agents = (obj["agents"] as? NSNumber)?.intValue
                let ts = (obj["ts"] as? NSNumber)?.intValue ?? 0
                hosts[name] = HostStat(cpu: cpu, ram: ram, agents: agents, ts: ts)
            }
        }

        var sota: SotaStatus? = nil
        if let sobj = root["sota"] as? [String: Any],
           let active = sobj["active"] as? String {
            let activeOk = sobj["active_ok"] as? Bool
            let activeMs = (sobj["active_ms"] as? NSNumber)?.intValue
            let probedEpoch = (sobj["probed_epoch"] as? NSNumber)?.intValue
            var nodes: [SotaNode] = []
            if let arr = sobj["agy_nodes"] as? [[String: Any]] {
                for n in arr {
                    if let c = n["code"] as? String, let ms = (n["ms"] as? NSNumber)?.intValue {
                        nodes.append(SotaNode(code: c, ms: ms))
                    }
                }
            }
            var exitCaps: [String: ExitCapability]? = nil
            if let capsObj = sobj["exit_caps"] as? [String: Any],
               let capsData = try? JSONSerialization.data(withJSONObject: capsObj),
               let decoded = try? JSONDecoder().decode([String: ExitCapability].self, from: capsData) {
                exitCaps = decoded
            }
            sota = SotaStatus(active: active, activeOk: activeOk, activeMs: activeMs, agyNodes: nodes, probedEpoch: probedEpoch, exitCaps: exitCaps)
        }

        var fallback: [ProviderRow] = []
        if let agy = root["agy"] as? [String: Any], (agy["ok"] as? Bool) == true {
            let map: [(String, String)] = [
                ("gem_5h", "AGY G 5h"),
                ("gem_wk", "AGY G wk"),
                ("tp_5h", "AGY 3p 5h"),
                ("tp_wk", "AGY 3p wk"),
            ]
            for (k, name) in map {
                if let b = agy[k] as? [String: Any], let rem = (b["rem"] as? NSNumber)?.doubleValue {
                    let used = max(0.0, min(100.0, 100.0 - rem))
                    let rst = (b["reset_at"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    fallback.append(ProviderRow(name: name, ok: true, pct: used, detail: "", kind: "quota", amount: "", plan: "Pro", planUntil: nil, error: "", resetAt: rst))
                }
            }
        }
        if let ds = root["deepseek"] as? [String: Any], (ds["ok"] as? Bool) == true {
            fallback.append(ProviderRow(
                name: "DeepSeek",
                ok: true,
                pct: 0,
                detail: "",
                kind: "balance",
                amount: ds["balance"] as? String ?? "",
                plan: "PAYG",
                planUntil: nil,
                error: "",
                spend24h: ds["spend_24h"] as? String,
                spend7d: ds["spend_7d"] as? String
            ))
        }

        return EdgePayload(hosts: hosts, sota: sota, fallbackProviders: fallback)
    }

    // MARK: - Local llu --json

    private static func runLLU() throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            ProcessInfo.processInfo.environment["SKILLS_PYTHON"],
            "\(home)/.cache/agents-skills-venvs/pack/bin/python",
            "/opt/homebrew/bin/python3",
            "/usr/bin/python3",
        ].compactMap { $0 }.filter { FileManager.default.isExecutableFile(atPath: $0) }

        guard let python = candidates.first else {
            throw FetchError(message: "no python with rich found")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: python)
        proc.arguments = [scriptPath, "--json"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            proc.waitUntilExit()
            group.leave()
        }
        let waited = group.wait(timeout: .now() + runTimeout)
        if waited == .timedOut {
            proc.terminate()
            usleep(200_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            throw FetchError(message: "llu timed out after \(Int(runTimeout))s")
        }

        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if proc.terminationStatus != 0 && stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw FetchError(message: "llu exited \(proc.terminationStatus)\(err.isEmpty ? "" : ": \(err)")")
        }
        return stdout
    }
}
