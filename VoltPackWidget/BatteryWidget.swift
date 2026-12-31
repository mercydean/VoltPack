import SwiftUI
import WidgetKit

struct BatteryWidgetEntry: TimelineEntry {
    let date: Date
    let multiState: MultiBatteryState?
    let settings: BatteryUserSettings
    let hasSharedChannel: Bool

    var snapshot: BatterySnapshot? {
        multiState?.mergedSnapshot
    }

    var packs: [BatteryPackRecord] {
        multiState?.packs ?? []
    }

    var autoRangeKm: Int {
        multiState?.autoEstimatedRangeKm ?? 0
    }

    var preciseSOC: Double {
        multiState?.displayPreciseSOC ?? 0
    }

    var speedKmh: Double {
        multiState?.fuelGauge?.currentSpeedKmh ?? 0
    }

    var maxTemperature: Double? {
        snapshot?.maxTemperature
    }

    var cellDeltaMv: Int? {
        multiState?.maxCellDiffMillivolts
    }

    var packSpreadV: Double? {
        multiState?.packVoltageSpread
    }

    var compactPowerText: String {
        let w = abs(snapshot?.powerWatts ?? 0)
        if w >= 1000 {
            return String(format: "%.1fkW", w / 1000.0)
        }
        return "\(Int(w.rounded()))W"
    }

    var compactDeltaText: String {
        if let mv = cellDeltaMv {
            return "\(mv)mV"
        }
        if let spread = packSpreadV {
            return String(format: "%.2fV", spread)
        }
        if let v = snapshot?.voltage {
            return String(format: "%.1fV", v)
        }
        return "--"
    }

    var compactTempText: String {
        guard let t = maxTemperature else { return "--" }
        return String(format: "%.1f°C", t)
    }
}

struct BatteryWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryWidgetEntry {
        BatteryWidgetEntry(
            date: Date(),
            multiState: MultiBatteryState.demoDualSample(soc1: 88, soc2: 84, charging: false),
            settings: BatteryUserSettings(),
            hasSharedChannel: true
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryWidgetEntry) -> Void) {
        let store = SharedBatteryStore.shared
        let state = store.loadMultiState() ?? (context.isPreview ? MultiBatteryState.demoDualSample(soc1: 88, soc2: 84, charging: false) : nil)
        completion(
            BatteryWidgetEntry(
                date: Date(),
                multiState: state,
                settings: store.loadSettings(),
                hasSharedChannel: store.hasAnySharedChannel
            )
        )
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryWidgetEntry>) -> Void) {
        let store = SharedBatteryStore.shared
        let now = Date()
        let entry = BatteryWidgetEntry(
            date: now,
            multiState: store.loadMultiState(),
            settings: store.loadSettings(),
            hasSharedChannel: store.hasAnySharedChannel
        )
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 30, to: now) ?? now.addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }
}

struct VoltPackWidget: Widget {
    let kind: String = "VoltPackWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BatteryWidgetProvider()) { entry in
            BatteryWidgetEntryView(entry: entry)
                .widgetURL(URL(string: "voltpack://refresh"))
        }
        .configurationDisplayName("VoltPack")
        .description("Live dual-pack EV battery charge and self-learning GPS range.")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}

// MARK: - Root Widget View Dispatcher

struct BatteryWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: BatteryWidgetEntry

    var body: some View {
        switch family {
        case .systemSmall:
            SmallHomeBatteryView(entry: entry)
        case .systemMedium:
            MediumHomeBatteryView(entry: entry)
        case .accessoryCircular:
            LockScreenCircularView(entry: entry)
        case .accessoryRectangular:
            LockScreenRectangularView(entry: entry)
        case .accessoryInline:
            LockScreenInlineView(entry: entry)
        default:
            SmallHomeBatteryView(entry: entry)
        }
    }
}

// MARK: - Home Screen Small Widget (6-Metric Glanceable Layout)

private struct SmallHomeBatteryView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Image(systemName: snap.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(snap.accentColor)
                        Text(entry.settings.localizedDisplayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if entry.packs.count >= 2 {
                            Text(LF("%lldP", entry.packs.count))
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(String(format: "%.1f", entry.preciseSOC))
                            .font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                            .minimumScaleFactor(0.75)
                            .widgetAccentable()
                        Text("%")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Text("~\(entry.autoRangeKm)km")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.quaternary)
                            Capsule()
                                .fill(snap.accentColor.gradient)
                                .frame(width: max(8, geo.size.width * CGFloat(max(0, min(100, entry.preciseSOC))) / 100.0))
                                .widgetAccentable()
                        }
                    }
                    .frame(height: 6)

                    // Compact 2x2 glance grid: Speed / Power / Temp / Delta
                    HStack(spacing: 6) {
                        smallStatPill(icon: "speedometer", text: String(format: "%.0fkm/h", entry.speedKmh), tint: .teal)
                        smallStatPill(icon: "bolt.fill", text: entry.compactPowerText, tint: .blue)
                    }
                    HStack(spacing: 6) {
                        smallStatPill(icon: "thermometer.medium", text: entry.compactTempText, tint: .orange)
                        smallStatPill(icon: "chart.bar.xaxis", text: "Δ\(entry.compactDeltaText)", tint: .indigo)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 3) {
                        if entry.packs.count >= 2 {
                            let split = entry.packs.prefix(2).enumerated().map { idx, p in
                                "#\(idx + 1) \(Int(p.snapshot.displayPreciseSOC.rounded()))%"
                            }.joined(separator: "·")
                            Text(split)
                                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                .lineLimit(1)
                        } else {
                            Text(String(format: "%.1fV", snap.voltage))
                                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        }
                        Spacer(minLength: 2)
                        Text(snap.updatedAt, format: .dateTime.hour().minute())
                            .font(.system(size: 9.5).monospacedDigit())
                    }
                    .foregroundStyle(.tertiary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: entry.hasSharedChannel ? "bolt.batteryblock.fill" : "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(entry.hasSharedChannel ? Color.green : Color.orange)
                    Spacer()
                    Text(entry.settings.localizedDisplayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(entry.hasSharedChannel
                         ? L("Tap to sync battery")
                         : L("Shared container unavailable"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private func smallStatPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 2.5) {
            Image(systemName: icon)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Home Screen Medium Widget (6-Metric Cockpit)

private struct MediumHomeBatteryView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(.quaternary, lineWidth: 10)
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0, min(100, entry.preciseSOC))) / 100.0)
                            .stroke(snap.accentColor.gradient, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .widgetAccentable()

                        VStack(spacing: 1) {
                            if snap.chargeState == .charging {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2)
                                    .foregroundStyle(snap.accentColor)
                            }
                            Text(String(format: "%.1f%%", entry.preciseSOC))
                                .font(.system(size: 19, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.primary)
                                .minimumScaleFactor(0.8)
                            Text("~\(entry.autoRangeKm)km")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.cyan)
                        }
                    }
                    .frame(width: 102, height: 102)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(entry.settings.localizedDisplayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(snap.chargeState.displayText)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(snap.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(snap.accentColor.opacity(0.15), in: Capsule())
                        }

                        if entry.packs.count >= 2 {
                            HStack(spacing: 5) {
                                ForEach(Array(entry.packs.prefix(2).enumerated()), id: \.element.id) { idx, pack in
                                    HStack(spacing: 3) {
                                        Circle()
                                            .fill(pack.snapshot.accentColor)
                                            .frame(width: 5.5, height: 5.5)
                                        Text("#\(idx + 1)")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Text("\(Int(pack.snapshot.displayPreciseSOC.rounded()))%")
                                            .font(.system(size: 10.5, weight: .bold, design: .rounded).monospacedDigit())
                                            .foregroundStyle(.primary)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                                }
                                Spacer(minLength: 0)
                                Text(snap.updatedAt, format: .dateTime.hour().minute())
                                    .font(.system(size: 9.5).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        // 2x3 cockpit grid: Range, Speed, Power / Temp, Cell Delta, Pack Spread (or Voltage)
                        HStack(spacing: 8) {
                            widgetMetric(label: L("Range"), value: "\(entry.autoRangeKm)km", tint: .cyan)
                            widgetMetric(label: L("Speed"), value: String(format: "%.0fkm/h", entry.speedKmh), tint: .teal)
                            widgetMetric(label: L("Power"), value: entry.compactPowerText, tint: .blue)
                        }

                        HStack(spacing: 8) {
                            widgetMetric(label: L("Temp"), value: entry.compactTempText, tint: .orange)
                            widgetMetric(label: L("Delta"), value: entry.compactDeltaText, tint: .indigo)
                            widgetMetric(
                                label: entry.packs.count >= 2 ? L("Pack Δ") : L("Voltage"),
                                value: entry.packSpreadV.map { String(format: "%.2fV", $0) } ?? String(format: "%.1fV", snap.voltage),
                                tint: .green
                            )
                        }
                    }
                }
            } else {
                HStack(spacing: 14) {
                    Image(systemName: entry.hasSharedChannel ? "bolt.batteryblock.fill" : "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(entry.hasSharedChannel ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.settings.localizedDisplayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(entry.hasSharedChannel
                             ? L("Dual EV Battery · Smart Range")
                             : L("Shared container not available"))
                            .font(.caption)
                            .foregroundStyle(entry.hasSharedChannel ? Color.secondary : Color.orange)
                        Text(entry.hasSharedChannel
                             ? L("Tap to open app and sync")
                             : L("Open Browse -> Widgets & Shared Container in the app"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private func widgetMetric(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(tint.opacity(0.9))
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Lock Screen Circular Widget

private struct LockScreenCircularView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                Gauge(value: max(0, min(100, entry.preciseSOC)), in: 0...100) {
                    Image(systemName: snap.chargeState == .charging ? "bolt.fill" : "battery.100")
                } currentValueLabel: {
                    Text("\(Int(entry.preciseSOC.rounded()))")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
            } else {
                Gauge(value: 0, in: 0...100) {
                    Image(systemName: "bolt.batteryblock")
                } currentValueLabel: {
                    Text("--")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                }
                .gaugeStyle(.accessoryCircular)
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}

// MARK: - Lock Screen Rectangular Widget

private struct LockScreenRectangularView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: snap.chargeState == .charging ? "bolt.fill" : "battery.100")
                            .font(.caption2.weight(.bold))
                        Text(String(format: "%.1f%%", entry.preciseSOC))
                            .font(.caption.weight(.bold).monospacedDigit())
                        Text("· ~\(entry.autoRangeKm)km")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                        Spacer()
                        Text(snap.updatedAt, format: .dateTime.hour().minute())
                            .font(.system(size: 9.5).monospacedDigit())
                            .opacity(0.75)
                    }

                    Gauge(value: max(0, min(100, entry.preciseSOC)), in: 0...100) {
                        EmptyView()
                    }
                    .gaugeStyle(.accessoryLinear)

                    Text("\(Int(entry.speedKmh.rounded()))km/h · \(entry.compactPowerText) · \(entry.compactTempText) · Δ\(entry.compactDeltaText)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.settings.localizedDisplayName)
                        .font(.caption.weight(.semibold))
                    Text(entry.hasSharedChannel ? L("Tap to sync") : L("Container unavailable"))
                        .font(.caption2)
                        .opacity(0.8)
                }
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}

// MARK: - Lock Screen Inline Widget

private struct LockScreenInlineView: View {
    let entry: BatteryWidgetEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                let icon = snap.chargeState == .charging ? "bolt.fill" : "battery.100"
                let prefix = entry.packs.count >= 2 ? L("Dual") : L("Battery")
                Label("\(prefix) \(Int(entry.preciseSOC.rounded()))% · ~\(entry.autoRangeKm)km", systemImage: icon)
            } else {
                Label("Not Synced", systemImage: "bolt.batteryblock")
            }
        }
        .containerBackground(.clear, for: .widget)
    }
}
