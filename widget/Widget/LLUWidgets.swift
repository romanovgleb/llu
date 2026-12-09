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
        .description("llu quotas, spend and resets")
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
        if family == .systemSmall {
            LLUSmallView(snapshot: entry.snapshot)
                .padding(10)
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
}

// MARK: - Small family (Antigravity Gem + 3p vertical bars w/ local reset time + DeepSeek balance & spend)

struct LLUSmallView: View {
    let snapshot: LLUSnapshot

    private var gem5h: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY G 5h" && $0.ok }) }
    private var gemWk: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY G wk" && $0.ok }) }
    private var tp5h: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY 3p 5h" && $0.ok }) }
    private var tpWk: ProviderRow? { snapshot.providers.first(where: { $0.name == "AGY 3p wk" && $0.ok }) }
    private var agyErr: String? { snapshot.providers.first(where: { $0.name.hasPrefix("AGY") && !$0.ok })?.error }
    private var deepseek: ProviderRow? { snapshot.providers.first(where: { $0.name == "DeepSeek" && $0.ok }) }

    private var hasAnyAgy: Bool { gem5h != nil || gemWk != nil || tp5h != nil || tpWk != nil }
    private var hasFour: Bool { gemWk != nil }

    var body: some View {
        VStack(spacing: 6) {
            if !hasAnyAgy, let err = agyErr, !err.isEmpty {
                Spacer()
                Text(err)
                    .font(.system(size: 10))
                    .foregroundColor(.red)
                    .lineLimit(2)
                Spacer()
            } else {
                HStack(spacing: 7) {
                    // Gemini group (1 bar when only 5h exists; auto-expands to 2 if wk appears)
                    VStack(spacing: 8) {
                        Text("Gem")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(Color.primary.opacity(0.46))
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            VerticalQuotaBar(label: "5h", row: gem5h, width: hasFour ? 6 : 7, isWeekly: false)
                            if let gemWk {
                                VerticalQuotaBar(label: "wk", row: gemWk, width: 6, isWeekly: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    Rectangle()
                        .fill(Color.primary.opacity(0.09))
                        .frame(width: 0.75)
                        .padding(.top, 14)
                        .padding(.bottom, 6)

                    // 3p group: 5h + wk
                    VStack(spacing: 8) {
                        Text("3p")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(Color.primary.opacity(0.46))
                            .lineLimit(1)
                        HStack(spacing: hasFour ? 8 : 10) {
                            VerticalQuotaBar(label: "5h", row: tp5h, width: hasFour ? 6 : 7, isWeekly: false)
                            VerticalQuotaBar(label: "wk", row: tpWk, width: hasFour ? 6 : 7, isWeekly: true)
                        }
                    }
                    .frame(maxWidth: hasFour ? .infinity : nil, maxHeight: .infinity, alignment: .top)
                    .layoutPriority(hasFour ? 0 : 1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Rectangle()
                .fill(Color.primary.opacity(0.11))
                .frame(height: 0.75)

            VStack(spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("DeepSeek")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(deepseek?.amount.isEmpty == false ? deepseek!.amount : "—")
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }

                if let s24 = deepseek?.spend24h, let s7d = deepseek?.spend7d, !s24.isEmpty || !s7d.isEmpty {
                    HStack(spacing: 4) {
                        if !s24.isEmpty {
                            HStack(spacing: 2) {
                                Text("24h")
                                    .foregroundColor(Color.primary.opacity(0.38))
                                Text("−\(s24)")
                                    .fontWeight(.semibold)
                                    .foregroundColor(Color.primary.opacity(0.66))
                            }
                        }
                        Spacer(minLength: 4)
                        if !s7d.isEmpty {
                            HStack(spacing: 2) {
                                Text("7d")
                                    .foregroundColor(Color.primary.opacity(0.38))
                                Text("−\(s7d)")
                                    .fontWeight(.semibold)
                                    .foregroundColor(Color.primary.opacity(0.66))
                            }
                        }
                    }
                    .font(.system(size: 8.5))
                    .monospacedDigit()
                    .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
    }
}

private struct VerticalQuotaBar: View {
    let label: String
    let row: ProviderRow?
    let width: CGFloat
    let isWeekly: Bool

    /// Remaining quota in 0...100 (row.pct stores used %, so remaining = 100 - used).
    private var remainingPct: Double? {
        guard let row else { return nil }
        return min(max(100.0 - row.pct, 0.0), 100.0)
    }

    /// Formats UTC ISO-8601 `resetAt` in the laptop's local timezone:
    /// HH:mm for 5h windows (<24h), dd.MM for weekly windows.
    private var localResetText: String? {
        guard let raw = row?.resetAt, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        guard let date else { return nil }
        let f = DateFormatter()
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        let delta = date.timeIntervalSinceNow
        f.dateFormat = (isWeekly || delta >= 22 * 3600) ? "dd.MM" : "HH:mm"
        return f.string(from: date)
    }

    private func fillGradient(for rem: Double) -> LinearGradient {
        let top: Color
        let bottom: Color
        if rem <= 15 {
            top = Color.red.opacity(0.95)
            bottom = Color.red.opacity(0.60)
        } else if rem <= 30 {
            top = Color.orange.opacity(0.92)
            bottom = Color.orange.opacity(0.58)
        } else {
            top = Color.primary.opacity(0.95)
            bottom = Color.primary.opacity(0.50)
        }
        return LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom)
    }

    var body: some View {
        VStack(spacing: 3) {
            Text(remainingPct.map { String(format: "%.0f", $0) } ?? "—")
                .font(.system(size: 9.5, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(remainingPct == nil ? Color.primary.opacity(0.30) : Color.primary.opacity(0.90))
                .lineLimit(1)

            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Capsule()
                        .fill(Color.primary.opacity(0.11))
                    if let rem = remainingPct {
                        Capsule()
                            .fill(fillGradient(for: rem))
                            .frame(height: rem > 0 ? max(3, geo.size.height * rem / 100.0) : 0)
                    }
                }
                .frame(width: width)
                .frame(maxWidth: .infinity)
            }
            .frame(height: 38)

            Text(label)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundColor(Color.primary.opacity(0.56))
                .lineLimit(1)

            Text(localResetText ?? "—")
                .font(.system(size: 8, weight: .medium))
                .monospacedDigit()
                .foregroundColor(Color.primary.opacity(0.36))
                .lineLimit(1)
        }
        .frame(minWidth: 28)
    }
}
