import ActivityKit
import SwiftUI
import WidgetKit

/// Dynamic Island and Lock Screen Live Activity displaying all 6 core metrics at a glance:
/// SOC, estimated range, speed, power, temperature, and voltage delta.
struct BatteryLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: BatteryLiveActivityAttributes.self) { context in
            LockScreenLiveActivityView(
                displayName: context.attributes.displayName,
                state: context.state
            )
            .widgetURL(URL(string: "voltpack://refresh"))
            .activityBackgroundTint(Color(.secondarySystemBackground).opacity(0.92))
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            let s = context.state
            let tint = stateColor(for: s)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .stroke(tint.opacity(0.22), lineWidth: 4.5)
                            Circle()
                                .trim(from: 0, to: CGFloat(max(0, min(100, s.preciseSOC))) / 100.0)
                                .stroke(tint, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Image(systemName: s.isCharging ? "bolt.fill" : (s.isLowBattery ? "exclamationmark" : "battery.100"))
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(tint)
                        }
                        .frame(width: 34, height: 34)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(String(format: "%.1f%%", s.preciseSOC))
                                .font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                            Text(s.statusLabel)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(tint)
                        }
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(s.estimatedRangeKm)")
                                .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                            Text("km")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(tint)
                            Text(s.compactPowerText)
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.center) {
                    if s.isLowBattery {
                        Text(L("Low Battery (<15%)"))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.red)
                    } else {
                        Text(context.attributes.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 7) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.16))
                                Capsule()
                                    .fill(tint.gradient)
                                    .frame(width: max(8, geo.size.width * CGFloat(max(0, min(100, s.preciseSOC))) / 100.0))
                            }
                        }
                        .frame(height: 6)

                        HStack(spacing: 8) {
                            HStack(spacing: 2.5) {
                                Image(systemName: "speedometer")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.teal)
                                Text(String(format: "%.0fkm/h", s.speedKmh))
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }

                            HStack(spacing: 2) {
                                Image(systemName: "thermometer.medium")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.orange)
                                Text(s.compactTempText)
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.88))
                            }

                            Text("Δ\(s.compactDeltaText)")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(.indigo)

                            Spacer(minLength: 2)

                            if let p1 = s.pack1SOC, let p2 = s.pack2SOC, s.packCount >= 2 {
                                Text("#1 \(p1)% · #2 \(p2)%")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.85))
                            } else {
                                Text(String(format: "%.1fV", s.voltage))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 2)
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    Image(systemName: s.isCharging ? "bolt.fill" : (s.isLowBattery ? "exclamationmark.triangle.fill" : "battery.100"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(tint)
                    Text("\(s.roundedSOC)%")
                        .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                }
                .padding(.leading, 2)
            } compactTrailing: {
                HStack(spacing: 3) {
                    if s.speedKmh >= 2.0 {
                        Text("\(Int(s.speedKmh.rounded()))km/h")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.teal)
                        Text("·\(s.estimatedRangeKm)km")
                            .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                    } else {
                        Text("\(s.estimatedRangeKm)km")
                            .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                        if s.absPowerWatts >= 40 {
                            Text("·\(s.compactPowerText)")
                                .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                                .foregroundStyle(tint)
                        }
                    }
                }
                .padding(.trailing, 2)
            } minimal: {
                ZStack {
                    Circle()
                        .stroke(tint.opacity(0.25), lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0, min(100, s.preciseSOC))) / 100.0)
                        .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(s.roundedSOC)")
                        .font(.system(size: 9, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                }
            }
            .keylineTint(tint)
            .widgetURL(URL(string: "voltpack://refresh"))
        }
    }

    private func stateColor(for s: BatteryLiveActivityAttributes.ContentState) -> Color {
        if s.isLowBattery { return .red }
        if s.isCharging { return .cyan }
        if s.preciseSOC >= 50 { return .green }
        if s.preciseSOC >= 20 { return .orange }
        return .red
    }
}

private struct LockScreenLiveActivityView: View {
    let displayName: String
    let state: BatteryLiveActivityAttributes.ContentState

    private var tint: Color {
        if state.isLowBattery { return .red }
        if state.isCharging { return .cyan }
        if state.preciseSOC >= 50 { return .green }
        if state.preciseSOC >= 20 { return .orange }
        return .red
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: state.isCharging ? "bolt.batteryblock.fill" : "battery.100")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tint)
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(state.statusLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.15), in: Capsule())
                }
                Spacer(minLength: 4)
                Text(state.updatedAt, format: .dateTime.hour().minute())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .lastTextBaseline) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(String(format: "%.1f", state.preciseSOC))
                        .font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.primary)
                    Text("%")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                HStack(spacing: 12) {
                    lockHeroMetric(label: L("Range"), value: "\(state.estimatedRangeKm) km", color: .cyan)
                    lockHeroMetric(label: L("Speed"), value: String(format: "%.0f km/h", state.speedKmh), color: .teal)
                    lockHeroMetric(label: L("Power"), value: state.compactPowerText, color: tint)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule()
                        .fill(tint.gradient)
                        .frame(width: max(8, geo.size.width * CGFloat(max(0, min(100, state.preciseSOC))) / 100.0))
                }
            }
            .frame(height: 6.5)

            // Secondary telemetry row: Temp, Voltage Delta, Pack Voltage, Dual-Pack Split
            HStack(spacing: 8) {
                HStack(spacing: 2.5) {
                    Image(systemName: "thermometer.medium")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(state.compactTempText)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }

                HStack(spacing: 2) {
                    Text("Δ")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.indigo)
                    Text(state.compactDeltaText)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }

                Text(String(format: "%.1fV", state.voltage))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer(minLength: 2)

                if let p1 = state.pack1SOC, let p2 = state.pack2SOC, state.packCount >= 2 {
                    Text("#1 \(p1)% · #2 \(p2)%")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .padding(14)
    }

    private func lockHeroMetric(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}
