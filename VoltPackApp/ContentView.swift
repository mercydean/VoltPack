import Charts
import SwiftUI
import UIKit

// MARK: - Native iOS Design Primitives

/// Uses Liquid Glass on iOS 26+ with an automatic material fallback on earlier releases.
struct AdaptiveGlassCapsuleModifier: ViewModifier {
    var interactive: Bool = true

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if interactive {
                content.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                content.glassEffect(.regular, in: .capsule)
            }
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
        #else
        content.background(.ultraThinMaterial, in: Capsule())
        #endif
    }
}

extension View {
    func adaptiveGlassCapsule(interactive: Bool = true) -> some View {
        modifier(AdaptiveGlassCapsuleModifier(interactive: interactive))
    }
}

/// Subtle top aurora backdrop matching the iOS Health Summary aesthetic.
struct AppleHealthAuroraBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            LinearGradient(
                stops: colorScheme == .dark
                    ? [
                        .init(color: Color(red: 0.06, green: 0.25, blue: 0.24).opacity(0.85), location: 0.0),
                        .init(color: Color(red: 0.11, green: 0.14, blue: 0.34).opacity(0.60), location: 0.16),
                        .init(color: Color.black.opacity(0.0), location: 0.42)
                    ]
                    : [
                        .init(color: Color(red: 0.72, green: 0.93, blue: 0.90).opacity(0.55), location: 0.0),
                        .init(color: Color(red: 0.80, green: 0.86, blue: 0.98).opacity(0.35), location: 0.16),
                        .init(color: Color(.systemGroupedBackground).opacity(0.0), location: 0.40)
                    ],
                startPoint: .topLeading,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

/// Full-width grouped card container.
struct AppleHealthCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .shadow(
                color: colorScheme == .light ? Color.black.opacity(0.04) : .clear,
                radius: 8,
                x: 0,
                y: 2
            )
    }
}

/// Standard card header with SF Symbol icon, tinted title, trailing value, and optional chevron.
struct AppleHealthCardHeader: View {
    let icon: String
    let title: String
    let tint: Color
    var trailingText: String? = nil
    var showChevron: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Spacer()
            if let trailingText {
                Text(trailingText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// Compact circular battery indicator for pack lists.
struct MiniBatteryRing: View {
    let soc: Double
    let tint: Color
    var size: CGFloat = 44
    var lineWidth: CGFloat = 5

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.18), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, min(100, soc))) / 100.0)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(soc.rounded()))")
                .font(.system(size: size * 0.30, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .frame(width: size, height: size)
    }
}

/// Minimal single-ring battery gauge for the Summary hero card.
struct SingleBatteryRing: View {
    let progress: Double
    let color: Color
    let isCharging: Bool

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.18), lineWidth: 10)
            Circle()
                .trim(from: 0, to: CGFloat(max(0.02, min(1.0, progress / 100.0))))
                .stroke(color.gradient, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.smooth(duration: 0.45), value: progress)

            Image(systemName: isCharging ? "bolt.fill" : "bolt.batteryblock.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(color)
        }
        .frame(width: 72, height: 72)
    }
}

// MARK: - Root TabView

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            SummaryTabView(selectedTab: $selectedTab)
                .tabItem {
                    Label("Summary", systemImage: "bolt.batteryblock.fill")
                }
                .tag(0)

            RideTabView()
                .tabItem {
                    Label("Ride", systemImage: "figure.outdoor.cycle")
                }
                .tag(1)

            BatteriesTabView()
                .tabItem {
                    Label("Browse", systemImage: "square.grid.2x2.fill")
                }
                .tag(2)
        }
    }
}

// MARK: - Pinned Summary Cards Persistence

enum SummaryCardKind: String, CaseIterable, Identifiable, Codable {
    case battery
    case speed
    case range
    case power
    case health
    case ride

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .battery: return L("Battery Pack")
        case .speed: return L("Current Speed")
        case .range: return L("Estimated Range")
        case .power: return L("Power & Voltage")
        case .health: return L("Temperature & Cycles")
        case .ride: return L("Recent Ride")
        }
    }

    var symbolName: String {
        switch self {
        case .battery: return "battery.100"
        case .speed: return "speedometer"
        case .range: return "road.lanes"
        case .power: return "waveform.path.ecg"
        case .health: return "thermometer.medium"
        case .ride: return "figure.outdoor.cycle"
        }
    }

    var tint: Color {
        switch self {
        case .battery: return .green
        case .speed: return .teal
        case .range: return .cyan
        case .power: return .blue
        case .health: return .orange
        case .ride: return .teal
        }
    }
}

final class SummaryCardPreferences: ObservableObject {
    static let defaultOrder: [SummaryCardKind] = [.battery, .speed, .range, .power, .health, .ride]
    private static let storageKey = "voltpack_summary_pinned_cards_v1"

    @Published var pinnedCards: [SummaryCardKind] {
        didSet { persist() }
    }

    init() {
        if let raw = UserDefaults.standard.stringArray(forKey: Self.storageKey) {
            var seen = Set<SummaryCardKind>()
            let decoded = raw.compactMap { SummaryCardKind(rawValue: $0) }.filter { seen.insert($0).inserted }
            self.pinnedCards = decoded.isEmpty ? Self.defaultOrder : decoded
        } else {
            self.pinnedCards = Self.defaultOrder
        }
    }

    var unpinnedCards: [SummaryCardKind] {
        Self.defaultOrder.filter { !pinnedCards.contains($0) }
    }

    func pin(_ kind: SummaryCardKind) {
        guard !pinnedCards.contains(kind) else { return }
        pinnedCards.append(kind)
    }

    func unpin(_ kind: SummaryCardKind) {
        guard pinnedCards.count > 1 else { return }
        pinnedCards.removeAll { $0 == kind }
    }

    func unpin(at offsets: IndexSet) {
        guard pinnedCards.count > offsets.count else { return }
        pinnedCards.remove(atOffsets: offsets)
    }

    func move(from source: IndexSet, to destination: Int) {
        pinnedCards.move(fromOffsets: source, toOffset: destination)
    }

    func reset() {
        pinnedCards = Self.defaultOrder
    }

    private func persist() {
        UserDefaults.standard.set(pinnedCards.map { $0.rawValue }, forKey: Self.storageKey)
    }
}

// MARK: - Tab 1: Summary

struct SummaryTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager
    @EnvironmentObject private var liveActivity: LiveActivityManager
    @Binding var selectedTab: Int

    @StateObject private var cardPrefs = SummaryCardPreferences()
    @State private var showScannerSheet = false
    @State private var showPinnedEditor = false

    var body: some View {
        NavigationStack {
            ZStack {
                AppleHealthAuroraBackdrop()

                ScrollView {
                    VStack(spacing: 14) {
                        if let state = bleManager.multiState, let merged = state.mergedSnapshot {
                            let alerts = state.labeledProtectionAlerts
                            if !alerts.isEmpty {
                                calloutCard(
                                    icon: "exclamationmark.triangle.fill",
                                    title: L("BMS Protection Alert"),
                                    message: alerts.joined(separator: ", "),
                                    tint: .red
                                )
                            }

                            if let spread = state.packVoltageSpread, spread >= 1.5 {
                                calloutCard(
                                    icon: "bolt.trianglebadge.exclamationmark.fill",
                                    title: LF("Pack Voltage Diff %.2f V", spread),
                                    message: L("Balance voltages before parallel use"),
                                    tint: .orange
                                )
                            }

                            pinnedHealthCardsSection(state: state, merged: merged)
                        } else {
                            if !bleManager.settings.boundDevices.isEmpty {
                                connectingBoundCard
                            }
                            onboardingCard
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Summary")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("Add Battery")
                }
            }
            .sheet(isPresented: $showScannerSheet) {
                BLEScannerSheet()
                    .environmentObject(bleManager)
            }
            .sheet(isPresented: $showPinnedEditor) {
                SummaryPinnedEditorSheet(prefs: cardPrefs)
            }
        }
    }

    // MARK: - Pinned Cards Section

    private func pinnedHealthCardsSection(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Pinned")
                    .font(.title3.bold())

                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                    Text(shortConnectionLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button("Edit") {
                    showPinnedEditor = true
                }
                .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 2)

            ForEach(cardPrefs.pinnedCards) { kind in
                summaryCardView(for: kind, state: state, merged: merged)
            }
        }
    }

    @ViewBuilder
    private func summaryCardView(for kind: SummaryCardKind, state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        switch kind {
        case .battery:
            batteryHeroCard(state: state, merged: merged)
        case .speed:
            currentSpeedCard(state: state)
        case .range:
            rangeCapsulesCard(state: state, merged: merged)
        case .power:
            powerAndVoltageCard(state: state, merged: merged)
        case .health:
            batteryHealthCard(state: state, merged: merged)
        case .ride:
            rideSummaryShortcutCard(state: state)
        }
    }

    private func currentSpeedCard(state: MultiBatteryState) -> some View {
        let speed = state.isDemoData
            ? (state.fuelGauge?.currentSpeedKmh ?? 0)
            : rideTelemetry.currentSpeedKmh
        let activeBand = SpeedBand.classify(speedKmh: speed)
        let trip = state.isDemoData
            ? state.fuelGauge?.activeTrip
            : (rideTelemetry.activeTrip ?? rideTelemetry.efficiencyProfile.recentTrips.first)

        let trailingText: String = {
            if state.isDemoData || rideTelemetry.isTrackingGPS {
                return activeBand.title
            }
            return rideTelemetry.hasLocationPermission ? L("GPS Ready") : L("Location Off")
        }()

        return Button {
            selectedTab = 1
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    AppleHealthCardHeader(
                        icon: "speedometer",
                        title: L("Current Speed"),
                        tint: .teal,
                        trailingText: trailingText,
                        showChevron: true
                    )

                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let maxSpd = trip?.maxSpeedKmh, maxSpd >= 1.0 {
                                Text(LF("Max %.0f km/h", maxSpd))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Auto-starts on ride")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(String(format: "%.1f", speed))
                                    .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                    .contentTransition(.numericText())
                                Text("km/h")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        HStack(alignment: .bottom, spacing: 5) {
                            let bands: [SpeedBand] = [.idle, .low, .medium, .high, .sprint]
                            let heights: [CGFloat] = [14, 21, 28, 35, 42]
                            ForEach(Array(bands.enumerated()), id: \.element.id) { idx, band in
                                let isActive = (speed >= 1.2 && band == activeBand) || (speed < 1.2 && band == .idle)
                                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                    .fill(isActive ? Color.teal : Color(.tertiarySystemFill))
                                    .frame(width: 8, height: heights[idx])
                            }
                        }
                        .padding(.bottom, 4)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var shortConnectionLabel: String {
        switch bleManager.connectionState {
        case .connected(let t): return t
        case .connecting: return L("Auto-connecting")
        case .scanning: return L("Scanning")
        case .disconnected: return L("Not Connected")
        case .bluetoothUnavailable: return L("Bluetooth Off")
        }
    }

    private var statusDotColor: Color {
        switch bleManager.connectionState {
        case .connected: return .green
        case .connecting, .scanning: return .orange
        case .disconnected: return Color(.systemGray3)
        case .bluetoothUnavailable: return .red
        }
    }

    private func batteryHeroCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let preciseSOC = state.displayPreciseSOC
        let remWh = state.fuelGauge?.remainingWh ?? merged.estimatedRemainingWh
        let timeText = merged.updatedAt.formatted(.dateTime.hour().minute())
        let speed = state.isDemoData
            ? (state.fuelGauge?.currentSpeedKmh ?? 0)
            : rideTelemetry.currentSpeedKmh
        let absPower = abs(merged.powerWatts)
        let powerText = absPower >= 1000
            ? String(format: "%.1f kW", absPower / 1000.0)
            : "\(Int(absPower.rounded())) W"
        let tempText = merged.maxTemperature.map { String(format: "%.1f°C", $0) } ?? "--"
        let cellDeltaText = state.maxCellDiffMillivolts.map { "\($0) mV" } ?? "--"
        let packSpreadText = state.packVoltageSpread.map { String(format: "%.2f V", $0) } ?? String(format: "%.1f V", merged.voltage)
        let isHighTemp = (merged.maxTemperature ?? 25) > 45
        let isHighCellDelta = (state.maxCellDiffMillivolts ?? 0) >= 30
        let isHighPackSpread = (state.packVoltageSpread ?? 0) >= 0.5

        return Button {
            selectedTab = 2
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 14) {
                    AppleHealthCardHeader(
                        icon: merged.chargeState == .charging ? "bolt.batteryblock.fill" : "battery.100",
                        title: state.isMultiPack
                            ? LF("%@ · %lld Packs", bleManager.settings.localizedDisplayName, state.packs.count)
                            : bleManager.settings.localizedDisplayName,
                        tint: merged.accentColor,
                        trailingText: timeText,
                        showChevron: true
                    )

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(String(format: "%.1f", preciseSOC))
                                    .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .contentTransition(.numericText())
                                Text("%")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 10) {
                                Label("\(Int(remWh.rounded())) Wh", systemImage: "bolt.fill")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.cyan)
                                    .lineLimit(1)

                                Text(String(format: "%.1f / %.0f Ah", merged.remainingAh, merged.nominalAh))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        SingleBatteryRing(
                            progress: preciseSOC,
                            color: merged.accentColor,
                            isCharging: merged.chargeState == .charging
                        )
                    }

                    Divider()

                    // Unified 6-metric cockpit: Range, Speed, Power, Temp, Cell Delta, Pack Spread / Voltage
                    let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 10) {
                        heroMetricCell(
                            icon: "road.lanes",
                            label: L("Range"),
                            value: "\(state.autoEstimatedRangeKm) km",
                            tint: .cyan
                        )
                        heroMetricCell(
                            icon: "speedometer",
                            label: L("Speed"),
                            value: String(format: "%.1f km/h", speed),
                            tint: .teal
                        )
                        heroMetricCell(
                            icon: merged.chargeState == .charging ? "bolt.fill" : "waveform.path.ecg",
                            label: L("Power"),
                            value: powerText,
                            tint: .blue
                        )
                        heroMetricCell(
                            icon: "thermometer.medium",
                            label: L("Temp"),
                            value: tempText,
                            tint: isHighTemp ? .red : .orange
                        )
                        heroMetricCell(
                            icon: "chart.bar.xaxis",
                            label: L("Cell Δ"),
                            value: cellDeltaText,
                            tint: isHighCellDelta ? .orange : .indigo
                        )
                        heroMetricCell(
                            icon: state.packs.count >= 2 ? "arrow.left.arrow.right" : "bolt.circle",
                            label: state.packs.count >= 2 ? L("Pack Δ") : L("Voltage"),
                            value: packSpreadText,
                            tint: isHighPackSpread ? .orange : .green
                        )
                    }

                    if state.packs.count >= 2 {
                        Divider()
                        HStack(spacing: 12) {
                            ForEach(Array(state.packs.enumerated()), id: \.element.id) { idx, pack in
                                let online = pack.snapshot.isDemoData || bleManager.connectionState(for: pack.id) == .connected
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(online ? (idx == 0 ? Color.green : Color.cyan) : Color.orange)
                                        .frame(width: 7, height: 7)
                                    Text(pack.compactLabel)
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(String(format: "%.1f%%", pack.snapshot.displayPreciseSOC))
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(String(format: "%.1fV", pack.snapshot.voltage))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                if idx == 0 && state.packs.count >= 2 {
                                    Spacer(minLength: 4)
                                }
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func heroMetricCell(icon: String, label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    private func rangeCapsulesCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let remWh = state.fuelGauge?.remainingWh ?? merged.estimatedRemainingWh
        let scenarios = rideTelemetry.efficiencyProfile.scenarioRanges(remainingWh: remWh)
        let rangeKm = state.autoEstimatedRangeKm
        let rate = state.fuelGauge?.effectiveWhPerKm ?? rideTelemetry.efficiencyProfile.ewmaWhPerKm
        let maxKm = max(1, scenarios.map { $0.rangeKm }.max() ?? rangeKm)

        return Button {
            selectedTab = 1
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    AppleHealthCardHeader(
                        icon: "road.lanes",
                        title: L("Estimated Range"),
                        tint: .cyan,
                        trailingText: String(format: "%.1f Wh/km", rate),
                        showChevron: true
                    )

                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rideTelemetry.efficiencyProfile.isCalibrated ? L("Learned Estimate") : L("Model Estimate"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(rangeKm)")
                                    .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("km")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        HStack(alignment: .bottom, spacing: 7) {
                            ForEach(Array(scenarios.enumerated()), id: \.element.id) { idx, item in
                                let ratio = CGFloat(item.rangeKm) / CGFloat(maxKm)
                                let barHeight = max(14, 44 * ratio)
                                VStack(spacing: 4) {
                                    ZStack(alignment: .top) {
                                        Capsule()
                                            .fill(idx == 1 ? Color.cyan.opacity(0.32) : Color(.tertiarySystemFill))
                                            .frame(width: 9, height: barHeight)
                                        Circle()
                                            .fill(idx == 1 ? Color.cyan : Color.secondary.opacity(0.65))
                                            .frame(width: 7, height: 7)
                                            .padding(.top, 1)
                                    }
                                    Text(idx == 0 ? L("Low") : (idx == 1 ? L("Mid") : L("High")))
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func powerAndVoltageCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let powerW = Int(abs(merged.powerWatts).rounded())
        let isCharging = merged.chargeState == .charging

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 10) {
                AppleHealthCardHeader(
                    icon: isCharging ? "bolt.fill" : "waveform.path.ecg",
                    title: isCharging ? L("Charging Power") : L("Power & Voltage"),
                    tint: .blue,
                    trailingText: String(format: "%.2f V", merged.voltage)
                )

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(LF("Current %+.2f A · %@", merged.current, merged.chargeState.displayText))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(powerW)")
                                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("W")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    HStack(spacing: 0) {
                        Circle()
                            .stroke(Color.secondary.opacity(0.45), lineWidth: 2)
                            .frame(width: 9, height: 9)
                        Rectangle()
                            .fill(Color.blue.opacity(0.55))
                            .frame(width: 42, height: 2)
                        Circle()
                            .fill(Color.blue)
                            .frame(width: 10, height: 10)
                    }
                    .padding(.bottom, 10)
                }
            }
        }
    }

    private func batteryHealthCard(state: MultiBatteryState, merged: BatterySnapshot) -> some View {
        let tempStr = merged.maxTemperature.map { String(format: "%.1f", $0) } ?? "--"
        let cellCount = merged.cellCount > 0 ? merged.cellCount : 24
        let sampleCells = state.packs.first?.snapshot.cellVoltages ?? []

        return Button {
            selectedTab = 2
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    AppleHealthCardHeader(
                        icon: "thermometer.medium",
                        title: L("Temperature & Cycles"),
                        tint: (merged.maxTemperature ?? 25) > 45 ? .red : .orange,
                        trailingText: LF("%lld Cycles", merged.cycleCount),
                        showChevron: true
                    )

                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LF("%lldS Pack · Max Temp", cellCount))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(tempStr)
                                    .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("°C")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        HStack(alignment: .bottom, spacing: 4) {
                            let heights: [CGFloat] = sampleCells.isEmpty
                                ? [22, 26, 24, 28, 25, 29, 27]
                                : sampleCells.prefix(7).map { v in
                                    let norm = max(0.2, min(1.0, (v - 2.8) / 0.85))
                                    return 12 + 24 * CGFloat(norm)
                                }
                            ForEach(Array(heights.enumerated()), id: \.offset) { idx, h in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(idx == heights.count - 1 ? Color.orange : Color(.tertiarySystemFill))
                                    .frame(width: 7, height: h)
                            }
                        }
                        .padding(.bottom, 4)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func rideSummaryShortcutCard(state: MultiBatteryState) -> some View {
        let trip = state.isDemoData ? state.fuelGauge?.activeTrip : (rideTelemetry.activeTrip ?? rideTelemetry.efficiencyProfile.recentTrips.first)
        let isLive = state.isDemoData || (rideTelemetry.activeTrip != nil)

        return Button {
            selectedTab = 1
        } label: {
            AppleHealthCard {
                VStack(alignment: .leading, spacing: 10) {
                    let trailingStatus: String = {
                        if let trip {
                            return RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds))
                        }
                        return rideTelemetry.hasLocationPermission ? L("GPS Ready") : L("Enable GPS")
                    }()

                    AppleHealthCardHeader(
                        icon: "figure.outdoor.cycle",
                        title: isLive ? L("Current Ride") : L("Recent Ride"),
                        tint: .teal,
                        trailingText: trailingStatus,
                        showChevron: true
                    )

                    if let trip {
                        HStack(alignment: .lastTextBaseline, spacing: 16) {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text(String(format: "%.2f", trip.distanceKm))
                                    .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("km")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(LF("Used %.1f Wh · %.1f Wh/km", trip.netConsumedWh, trip.whPerKm ?? 0))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("No ride history yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Callout / Connecting / Onboarding Cards

    private func calloutCard(icon: String, title: String, message: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var connectingBoundCard: some View {
        AppleHealthCard {
            VStack(alignment: .leading, spacing: 12) {
                AppleHealthCardHeader(
                    icon: "antenna.radiowaves.left.and.right",
                    title: L("Connecting Bound Batteries"),
                    tint: .blue
                )
                ForEach(bleManager.settings.boundDevices) { bound in
                    let st = bleManager.connectionState(for: bound.id)
                    HStack {
                        Text(bound.displayLabel)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(st.displayText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var onboardingCard: some View {
        AppleHealthCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "bolt.batteryblock.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Connect Bluetooth Battery")
                            .font(.headline)
                        Text("Tap to add and automatically sync multiple packs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Text("Scan & Add Battery")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)

                    Button {
                        bleManager.applyDemoDualSnapshot(soc1: 88, soc2: 84, charging: false)
                    } label: {
                        Text("Dual-Pack Demo")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
            }
        }
    }
}

// MARK: - Pinned Cards Editor Sheet

struct SummaryPinnedEditorSheet: View {
    @ObservedObject var prefs: SummaryCardPreferences
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Pinned") {
                    ForEach(prefs.pinnedCards) { kind in
                        HStack(spacing: 12) {
                            Image(systemName: kind.symbolName)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(kind.tint)
                                .frame(width: 24)
                            Text(kind.localizedTitle)
                                .font(.body)
                        }
                    }
                    .onMove { source, destination in
                        prefs.move(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        prefs.unpin(at: offsets)
                    }
                }

                if !prefs.unpinnedCards.isEmpty {
                    Section("Available") {
                        ForEach(prefs.unpinnedCards) { kind in
                            Button {
                                withAnimation {
                                    prefs.pin(kind)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.green)
                                    Image(systemName: kind.symbolName)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(kind.tint)
                                        .frame(width: 24)
                                    Text(kind.localizedTitle)
                                        .font(.body)
                                        .foregroundStyle(Color.primary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Edit Pinned")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset") {
                        withAnimation {
                            prefs.reset()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
