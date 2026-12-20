import SwiftUI
import WidgetKit

// MARK: - Timeline

struct LLUEntry: TimelineEntry {
    let date: Date
    let snapshot: LLUSnapshot
}

struct LLUProvider: TimelineProvider {
    func placeholder(in context: Context) -> LLUEntry {
        LLUEntry(date: Date(), snapshot: SnapshotStore.load() ?? .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (LLUEntry) -> Void) {
        let s = SnapshotStore.load()
        if s == nil { NSLog("LLUWidgetExtension: snapshot missing, showing sample") }
        completion(LLUEntry(date: Date(), snapshot: s ?? .sample))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LLUEntry>) -> Void) {
        let s = SnapshotStore.load()
        if s == nil { NSLog("LLUWidgetExtension: snapshot missing, showing sample") }
        let entry = LLUEntry(date: Date(), snapshot: s ?? .sample)
        let next = Calendar.current.date(byAdding: .second, value: 120, to: Date()) ?? Date()
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

// MARK: - Widget

struct LLUUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ru.romanovgleb.llu.usage", provider: LLUProvider()) { entry in
            LLURootView(entry: entry)
                .containerBackground(for: .widget) { Color(nsColor: .windowBackgroundColor) }
        }
        .configurationDisplayName("LLM Usage")
        .description("llu quotas, host load and Sota AGY status")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

@main
struct LLUWidgetBundle: WidgetBundle {
    var body: some Widget { LLUUsageWidget() }
}

// MARK: - Root

struct LLURootView: View {
    @Environment(\.widgetFamily) private var family
    let entry: LLUEntry

    var body: some View {
        Group {
            if family == .systemSmall {
                LLUSmallView(snapshot: entry.snapshot)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
            } else {
            let groups = WidgetLayout.groups(entry.snapshot.providers)
            VStack(alignment: .leading, spacing: 0) {
                if family == .systemMedium {
                    UsageListView(groups: Array(groups.prefix(3)), compact: true)
                } else {
                    UsageListView(groups: groups)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            }
        }
        .widgetURL(URL(string: "lluwidget://sota"))
    }
}

// MARK: - Shared column metrics & vector glyphs (pure monochrome)

private enum HostCols {
    static let dotW: CGFloat = 6
    static let nameW: CGFloat = 21
    static let agW: CGFloat = 11
    static let valW: CGFloat = 15
    static let gap: CGFloat = 2.5
}

private struct CrossShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let pad = rect.width * 0.16
        p.move(to: CGPoint(x: rect.minX + pad, y: rect.minY + pad))
        p.addLine(to: CGPoint(x: rect.maxX - pad, y: rect.maxY - pad))
        p.move(to: CGPoint(x: rect.maxX - pad, y: rect.minY + pad))
        p.addLine(to: CGPoint(x: rect.minX + pad, y: rect.maxY - pad))
        return p
    }
}

private struct MonitorIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 16.0
        let sy = rect.height / 16.0
        var p = Path()
        p.addRoundedRect(in: CGRect(x: 2 * sx, y: 2.5 * sy, width: 12 * sx, height: 8.5 * sy), cornerSize: CGSize(width: 1.4 * sx, height: 1.4 * sy))
        p.move(to: CGPoint(x: 5.5 * sx, y: 13.5 * sy))
        p.addLine(to: CGPoint(x: 10.5 * sx, y: 13.5 * sy))
        p.move(to: CGPoint(x: 8 * sx, y: 11 * sy))
        p.addLine(to: CGPoint(x: 8 * sx, y: 13.5 * sy))
        return p
    }
}

/// Exact Lucide / T3 Code Bot icon (24x24 viewBox).
private struct T3BotIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        var p = Path()
        // Antenna
        p.move(to: CGPoint(x: 12 * sx, y: 8 * sy))
        p.addLine(to: CGPoint(x: 12 * sx, y: 4 * sy))
        p.addLine(to: CGPoint(x: 8 * sx, y: 4 * sy))
        // Head
        p.addRoundedRect(in: CGRect(x: 4 * sx, y: 8 * sy, width: 16 * sx, height: 12 * sy), cornerSize: CGSize(width: 2.5 * sx, height: 2.5 * sy))
        // Ears
        p.move(to: CGPoint(x: 2 * sx, y: 14 * sy))
        p.addLine(to: CGPoint(x: 4 * sx, y: 14 * sy))
        p.move(to: CGPoint(x: 20 * sx, y: 14 * sy))
        p.addLine(to: CGPoint(x: 22 * sx, y: 14 * sy))
        // Eyes
        p.move(to: CGPoint(x: 9 * sx, y: 13 * sy))
        p.addLine(to: CGPoint(x: 9 * sx, y: 15.5 * sy))
        p.move(to: CGPoint(x: 15 * sx, y: 13 * sy))
        p.addLine(to: CGPoint(x: 15 * sx, y: 15.5 * sy))
        return p
    }
}

private struct CpuIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 16.0
        let sy = rect.height / 16.0
        var p = Path()
        p.addRoundedRect(in: CGRect(x: 4 * sx, y: 4 * sy, width: 8 * sx, height: 8 * sy), cornerSize: CGSize(width: 1.4 * sx, height: 1.4 * sy))
        for x in [6.5, 9.5] {
            p.move(to: CGPoint(x: x * sx, y: 1.5 * sy)); p.addLine(to: CGPoint(x: x * sx, y: 4 * sy))
            p.move(to: CGPoint(x: x * sx, y: 12 * sy)); p.addLine(to: CGPoint(x: x * sx, y: 14.5 * sy))
        }
        for y in [6.5, 9.5] {
            p.move(to: CGPoint(x: 1.5 * sx, y: y * sy)); p.addLine(to: CGPoint(x: 4 * sx, y: y * sy))
            p.move(to: CGPoint(x: 12 * sx, y: y * sy)); p.addLine(to: CGPoint(x: 14.5 * sx, y: y * sy))
        }
        return p
    }
}

private struct RamIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 16.0
        let sy = rect.height / 16.0
        var p = Path()
        p.addRoundedRect(in: CGRect(x: 1.8 * sx, y: 4.2 * sy, width: 12.4 * sx, height: 6.8 * sy), cornerSize: CGSize(width: 1.2 * sx, height: 1.2 * sy))
        for x in [5.0, 8.0, 11.0] {
            p.move(to: CGPoint(x: x * sx, y: 6.6 * sy)); p.addLine(to: CGPoint(x: x * sx, y: 8.6 * sy))
        }
        for x in [4.0, 6.7, 9.3, 12.0] {
            p.move(to: CGPoint(x: x * sx, y: 11.0 * sy)); p.addLine(to: CGPoint(x: x * sx, y: 13.3 * sy))
        }
        return p
    }
}

// MARK: - Small family (1x1 Compact Monochrome Square: Gem + DS/3p + Hosts w/ 4-icon divider + Sota)

struct LLUSmallView: View {
    let snapshot: LLUSnapshot

    private var gem5h: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY G 5h" && $0.ok }) }
    private var gemWk: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY G wk" && $0.ok }) }
    private var tp5h: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY 3p 5h" && $0.ok }) }
    private var tpWk: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY 3p wk" && $0.ok }) }
    private var agyErr: String? { snapshot.providers.first(where: { $0.name.hasPrefix("AGY") && !$0.ok })?.error }
    private var deepseek: ProviderRow? { snapshot.providers.first(where: { $0.name == "DeepSeek" && $0.ok }) }

    private var hasAnyAgy: Bool { gem5h != nil || gemWk != nil || tp5h != nil || tpWk != nil }

    private func remInt(_ row: ProviderRow?) -> Int? {
        guard let row else { return nil }
        return Int(min(max(100.0 - row.pct, 0.0), 100.0).rounded())
    }

    var body: some View {
        VStack(spacing: 0) {
            // Section 1: Gem 5h + wk
            if !hasAnyAgy, let err = agyErr, !err.isEmpty {
                Text(err)
                    .font(.system(size: 8.5))
                    .foregroundColor(Color.primary.opacity(0.60))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 5) {
                    CompactQuotaRow(label: "5h", row: gem5h, isWeekly: false)
                    CompactQuotaRow(label: "wk", row: gemWk, isWeekly: true)
                }
            }

            Spacer(minLength: 4)
            Rectangle().fill(Color.primary.opacity(0.11)).frame(height: 0.75)
            Spacer(minLength: 4)

            // Section 2: DS balance + 7d spend on left, 3p on far right
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("DS")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(Color.primary.opacity(0.36))
                    Text(deepseek?.amount.isEmpty == false ? deepseek!.amount : "-")
                        .font(.system(size: 9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(Color.primary.opacity(0.92))
                    if let s7 = deepseek?.spend7d, !s7.isEmpty {
                        Text("-\(s7)/w")
                            .font(.system(size: 7.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundColor(Color.primary.opacity(0.38))
                    }
                }
                .lineLimit(1)

                Spacer(minLength: 3)

                let t5 = remInt(tp5h).map(String.init) ?? "-"
                let tw = remInt(tpWk).map(String.init) ?? "-"
                HStack(spacing: 2) {
                    Text("3p")
                        .foregroundColor(Color.primary.opacity(0.34))
                    Text(t5)
                        .fontWeight(.semibold)
                        .foregroundColor(Color.primary.opacity(0.60))
                    + Text("/\(tw)")
                        .foregroundColor(Color.primary.opacity(0.34))
                }
                .font(.system(size: 7.5))
                .monospacedDigit()
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            // Continuous hairline divider with 4 embedded monochrome icons:
            // [monitor]  [T3 bot]  [CPU over numbers]  [RAM over numbers]
            HostIconDivider()

            Spacer(minLength: 3.5)

            // Section 3: Hosts (MAC / ROG / CRP)
            VStack(spacing: 4.5) {
                HostMetricRow(code: "MAC", stat: snapshot.hosts?["mac"])
                HostMetricRow(code: "ROG", stat: snapshot.hosts?["rog"])
                HostMetricRow(code: "CRP", stat: snapshot.hosts?["corp"])
            }

            Spacer(minLength: 4)
            Rectangle().fill(Color.primary.opacity(0.11)).frame(height: 0.75)
            Spacer(minLength: 4)

            // Section 4: Sota ROG active pill + ping-sorted AGY-fit nodes
            SotaFooterRow(sota: snapshot.sota, macActive: snapshot.macSotaActive, macResolved: snapshot.macSotaResolved)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Small widget subviews

private struct CompactQuotaRow: View {
    let label: String
    let row: ProviderRow?
    let isWeekly: Bool

    private var remainingPct: Double? {
        guard let row else { return nil }
        return min(max(100.0 - row.pct, 0.0), 100.0)
    }

    private var localResetText: String {
        guard let raw = row?.resetAt, !raw.isEmpty else { return "-" }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        guard let date else { return "-" }
        let f = DateFormatter()
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        let delta = date.timeIntervalSinceNow
        f.dateFormat = (isWeekly || delta >= 22 * 3600) ? "dd.MM" : "HH:mm"
        return f.string(from: date)
    }

    var body: some View {
        let isLow = (remainingPct ?? 100) <= 15
        HStack(spacing: 4.5) {
            Text(label)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundColor(Color.primary.opacity(0.36))
                .frame(width: 14, alignment: .leading)

            MonoBar(pct: remainingPct ?? 0, height: 3.5, soft: false, highlight: isLow)

            Text(remainingPct.map { String(format: "%.0f", $0) } ?? "-")
                .font(.system(size: 9, weight: isLow ? .bold : .semibold))
                .monospacedDigit()
                .foregroundColor(remainingPct == nil ? Color.primary.opacity(0.30) : Color.primary.opacity(isLow ? 1.0 : 0.88))
                .frame(width: 18, alignment: .trailing)

            Text(localResetText)
                .font(.system(size: 7.5, weight: .regular))
                .monospacedDigit()
                .foregroundColor(Color.primary.opacity(0.36))
                .frame(width: 25, alignment: .trailing)
        }
        .lineLimit(1)
    }
}

private struct MonoBar: View {
    let pct: Double
    let height: CGFloat
    let soft: Bool
    let highlight: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.11))
                if pct > 0 {
                    let frac = min(max(pct, 0), 100) / 100.0
                    let fillW = max(height, geo.size.width * frac)
                    if highlight {
                        Capsule()
                            .fill(Color.primary)
                            .frame(width: fillW)
                    } else {
                        Capsule()
                            .fill(LinearGradient(
                                stops: soft
                                    ? [.init(color: Color.primary.opacity(0.22), location: 0),
                                       .init(color: Color.primary.opacity(0.56), location: 1)]
                                    : [.init(color: Color.primary.opacity(0.38), location: 0),
                                       .init(color: Color.primary.opacity(0.84), location: 1)],
                                startPoint: .leading, endPoint: .trailing
                            ))
                            .frame(width: fillW)
                    }
                }
            }
        }
        .frame(height: height)
    }
}

private struct HostIconDivider: View {
    private let iconSize: CGFloat = 8.0
    private let strokeStyle = StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round)

    private var slotsLayout: some View {
        HStack(spacing: HostCols.gap) {
            // Monitor flush left above dot + name
            Color.clear
                .frame(width: HostCols.dotW + HostCols.gap + HostCols.nameW, height: iconSize)
                .overlay(alignment: .leading) {
                    Rectangle().frame(width: iconSize + 3, height: iconSize + 2)
                }
            // T3 Bot centered over agent count
            Rectangle().frame(width: iconSize + 3, height: iconSize + 2)
                .frame(width: HostCols.agW, height: iconSize)
            // CPU right-aligned directly over CPU numbers
            Color.clear.frame(maxWidth: .infinity, maxHeight: iconSize)
            Rectangle().frame(width: iconSize + 3, height: iconSize + 2)
                .frame(width: HostCols.valW, height: iconSize, alignment: .trailing)
            // RAM right-aligned directly over RAM numbers
            Color.clear.frame(maxWidth: .infinity, maxHeight: iconSize)
            Rectangle().frame(width: iconSize + 2, height: iconSize + 2)
                .frame(width: HostCols.valW, height: iconSize, alignment: .trailing)
        }
    }

    var body: some View {
        ZStack {
            // Unbroken hairline with clean transparent cutouts ONLY around the 4 icons
            ZStack {
                Rectangle()
                    .fill(Color.primary.opacity(0.11))
                    .frame(height: 0.75)
                slotsLayout
                    .foregroundColor(.black)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()

            // Crisp monochrome icons aligned identically to host row columns
            HStack(spacing: HostCols.gap) {
                Color.clear
                    .frame(width: HostCols.dotW + HostCols.gap + HostCols.nameW, height: iconSize)
                    .overlay(alignment: .leading) {
                        MonitorIconShape()
                            .stroke(Color.primary.opacity(0.38), style: strokeStyle)
                            .frame(width: iconSize, height: iconSize)
                    }

                T3BotIconShape()
                    .stroke(Color.primary.opacity(0.38), style: strokeStyle)
                    .frame(width: iconSize + 0.5, height: iconSize + 0.5)
                    .frame(width: HostCols.agW, height: iconSize)

                Color.clear.frame(maxWidth: .infinity, maxHeight: iconSize)
                CpuIconShape()
                    .stroke(Color.primary.opacity(0.38), style: strokeStyle)
                    .frame(width: iconSize, height: iconSize)
                    .frame(width: HostCols.valW, height: iconSize, alignment: .trailing)

                Color.clear.frame(maxWidth: .infinity, maxHeight: iconSize)
                RamIconShape()
                    .stroke(Color.primary.opacity(0.38), style: strokeStyle)
                    .frame(width: iconSize, height: iconSize)
                    .frame(width: HostCols.valW, height: iconSize, alignment: .trailing)
            }
        }
        .frame(height: 9)
    }
}

private struct HostMetricRow: View {
    let code: String
    let stat: HostStat?

    var body: some View {
        let online = stat?.isOnline ?? false
        HStack(spacing: HostCols.gap) {
            // Online white dot or offline muted cross
            Group {
                if online {
                    Circle()
                        .fill(Color.primary.opacity(0.86))
                        .frame(width: 3.5, height: 3.5)
                } else {
                    CrossShape()
                        .stroke(Color.primary.opacity(0.32), style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
                        .frame(width: 5.5, height: 5.5)
                }
            }
            .frame(width: HostCols.dotW, alignment: .center)

            Text(code)
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundColor(Color.primary.opacity(online ? 0.62 : 0.34))
                .frame(width: HostCols.nameW, alignment: .leading)

            if online, let s = stat {
                // Active agents: bold number when >0, subtle cross when 0
                Group {
                    if let ag = s.agents, ag > 0 {
                        Text("\(ag)")
                            .font(.system(size: 7.5, weight: .bold))
                            .monospacedDigit()
                            .foregroundColor(Color.primary.opacity(0.92))
                    } else {
                        CrossShape()
                            .stroke(Color.primary.opacity(0.28), style: StrokeStyle(lineWidth: 0.8, lineCap: .round))
                            .frame(width: 4.5, height: 4.5)
                    }
                }
                .frame(width: HostCols.agW, alignment: .center)

                let cpuHi = s.cpu >= 88
                MonoBar(pct: Double(s.cpu), height: 2.5, soft: false, highlight: cpuHi)
                Text("\(s.cpu)")
                    .font(.system(size: 7.5, weight: cpuHi ? .bold : .medium))
                    .monospacedDigit()
                    .foregroundColor(Color.primary.opacity(cpuHi ? 1.0 : 0.62))
                    .frame(width: HostCols.valW, alignment: .trailing)

                let ramHi = s.ram >= 88
                MonoBar(pct: Double(s.ram), height: 2.5, soft: true, highlight: ramHi)
                Text("\(s.ram)")
                    .font(.system(size: 7.5, weight: ramHi ? .bold : .medium))
                    .monospacedDigit()
                    .foregroundColor(Color.primary.opacity(ramHi ? 1.0 : 0.62))
                    .frame(width: HostCols.valW, alignment: .trailing)
            } else {
                Spacer(minLength: 2)
                Text(stat?.offlineLabel ?? "off")
                    .font(.system(size: 7.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundColor(Color.primary.opacity(0.34))
            }
        }
        .lineLimit(1)
        .frame(height: 10)
    }
}

private struct SotaFooterRow: View {
    let sota: SotaStatus?
    let macActive: String?
    let macResolved: String?

    private var pillLabel: String {
        if let m = macActive, !m.isEmpty {
            if m == "direct" { return "MAC OFF" }
            if m == "AUTO", let r = macResolved, !r.isEmpty, r != "AUTO" {
                return "MAC \(r)"
            }
            return "MAC \(m)"
        }
        let active = sota?.active ?? "?"
        let isBad = (sota?.activeOk == false)
        return "ROG \(active)\(isBad ? "!" : "")"
    }

    private var pillCodeForHighlight: String {
        if let m = macActive, !m.isEmpty {
            if m == "AUTO", let r = macResolved, !r.isEmpty { return r }
            return m
        }
        return sota?.active ?? ""
    }

    var body: some View {
        let isOff = (macActive == "direct")
        let isBad = isOff || (macActive == nil && sota?.activeOk == false)
        let highlightCode = pillCodeForHighlight
        let nodes = (sota?.agyNodes ?? []).prefix(4)

        HStack(spacing: 4) {
            Text(pillLabel)
                .font(.system(size: 7.5, weight: isBad ? .bold : .semibold))
                .foregroundColor(isBad ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.90))
                .padding(.horizontal, 4.5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isBad ? Color.primary.opacity(0.92) : Color.primary.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(Color.primary.opacity(isBad ? 0.92 : 0.15), lineWidth: 0.75)
                )
                .lineLimit(1)

            Spacer(minLength: 3)

            HStack(spacing: 4) {
                ForEach(Array(nodes)) { node in
                    let isCur = (!isBad && node.code == highlightCode)
                    Text(node.code)
                        .font(.system(size: 7.5, weight: isCur ? .semibold : .medium))
                        .foregroundColor(Color.primary.opacity(isCur ? 0.66 : 0.34))
                }
            }
            .lineLimit(1)
        }
    }
}
