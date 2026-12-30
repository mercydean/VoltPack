import Charts
import SwiftUI

/// Tab 2: Ride telemetry, speed-band energy charts, and trip history.
struct RideTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    enum BandChartMetric: String, CaseIterable, Identifiable {
        case duration = "Time"
        case energy = "Energy"
        case distance = "Distance"
        var id: String { rawValue }
        var localizedTitle: String { L(rawValue) }
    }

    @State private var selectedMetric: BandChartMetric = .duration

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    liveRideCard
                    speedBandChartSection
                    calibrationSummaryCard
                    recentTripsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Ride")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !rideTelemetry.hasLocationPermission {
                        Button("Enable GPS") {
                            rideTelemetry.requestLocationPermission()
                        }
                    } else if rideTelemetry.activeTrip != nil {
                        Button("End") {
                            rideTelemetry.endCurrentTrip()
                        }
                        .tint(.orange)
                    }
                }
            }
        }
    }

    // MARK: - Live Ride Card

    private var displayedTrip: RideTripRecord? {
        if bleManager.multiState?.isDemoData == true {
            return bleManager.multiState?.fuelGauge?.activeTrip
        }
        return rideTelemetry.activeTrip ?? rideTelemetry.efficiencyProfile.recentTrips.first
    }

    private var isShowingLiveTrip: Bool {
        bleManager.multiState?.isDemoData == true || rideTelemetry.activeTrip != nil
    }

    private var liveRideCard: some View {
        let fg = bleManager.multiState?.fuelGauge
        let speed = (bleManager.multiState?.isDemoData == true) ? (fg?.currentSpeedKmh ?? 0) : rideTelemetry.currentSpeedKmh

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 14) {
                AppleHealthCardHeader(
                    icon: "speedometer",
                    title: isShowingLiveTrip ? L("Live Ride") : L("Ride Standby"),
                    tint: .teal,
                    trailingText: rideTelemetry.isTrackingGPS
                        ? (rideTelemetry.gpsAccuracyMeters.map { String(format: "GPS ±%.0fm", $0) } ?? L("GPS Active"))
                        : (rideTelemetry.hasLocationPermission ? L("Auto-starts on ride") : L("Location Off"))
                )

                HStack(alignment: .lastTextBaseline) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(String(format: "%.1f", speed))
                            .font(.system(size: 46, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())
                        Text("km/h")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if let mins = fg?.estimatedRemainingMinutes, isShowingLiveTrip {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("Est. Time at Current Draw")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(LF("~%lld min", mins))
                                .font(.headline.weight(.bold).monospacedDigit())
                                .foregroundStyle(.teal)
                        }
                    } else if !rideTelemetry.hasLocationPermission {
                        Button("Allow GPS") {
                            rideTelemetry.requestLocationPermission()
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                }

                if let trip = displayedTrip {
                    Divider()

                    let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                        tripStat(label: L("Distance"), value: String(format: "%.2f km", trip.distanceKm))
                        tripStat(label: L("Duration"), value: RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds)))
                        tripStat(label: L("Avg / Max"), value: String(format: "%.1f / %.0f", trip.avgSpeedKmh, trip.maxSpeedKmh))
                        tripStat(label: L("Energy Used"), value: String(format: "%.1f Wh", trip.netConsumedWh))
                        tripStat(label: L("Used Ah / %"), value: String(format: "%.2fAh · %.1f%%", trip.consumedAh, trip.socUsed))
                        tripStat(label: L("Avg Efficiency"), value: trip.whPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "--")
                    }
                }
            }
        }
    }

    private func tripStat(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: - Speed Band Chart

    private var speedBandChartSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Speed Band Analysis")
                .font(.title3.bold())
                .padding(.horizontal, 4)

            AppleHealthCard {
                VStack(alignment: .leading, spacing: 14) {
                    AppleHealthCardHeader(
                        icon: "chart.bar.fill",
                        title: L("Time & Energy by Speed"),
                        tint: .blue,
                        trailingText: displayedTrip != nil ? (isShowingLiveTrip ? L("Current Trip") : L("Last Trip")) : nil
                    )

                    Picker("Chart Metric", selection: $selectedMetric) {
                        ForEach(BandChartMetric.allCases) { metric in
                            Text(metric.localizedTitle).tag(metric)
                        }
                    }
                    .pickerStyle(.segmented)

                    if let trip = displayedTrip {
                        SpeedBandBarChartView(trip: trip, metric: selectedMetric)
                        Divider()
                        SpeedBandBreakdownRows(trip: trip)
                    } else {
                        Text("No data yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    // MARK: - Calibration Summary Card

    private var calibrationSummaryCard: some View {
        let profile = rideTelemetry.efficiencyProfile
        let nomWh = bleManager.multiState?.fuelGauge?.nominalWh ?? bleManager.multiState?.mergedSnapshot?.estimatedNominalWh ?? 3072.0

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 12) {
                AppleHealthCardHeader(
                    icon: "brain.head.profile",
                    title: L("Self-Learning Range Model"),
                    tint: .indigo,
                    trailingText: profile.isCalibrated ? L("Calibrated") : L("Learning")
                )

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Learned Efficiency")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(String(format: "%.1f", profile.ewmaWhPerKm))
                                .font(.title2.weight(.bold).monospacedDigit())
                            Text("Wh/km")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Divider().frame(height: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Est. Full Range")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(profile.estimatedFullRangeKm(nominalWh: nomWh))")
                                .font(.title2.weight(.bold).monospacedDigit())
                            Text("km")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                Text(LF("Sampled %.1f km", profile.totalTrackedKm))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Recent Trips History

    private var recentTripsSection: some View {
        let trips = rideTelemetry.efficiencyProfile.recentTrips
        return VStack(alignment: .leading, spacing: 10) {
            Text("Recent Trips")
                .font(.title3.bold())
                .padding(.horizontal, 4)

            if trips.isEmpty {
                AppleHealthCard {
                    Text("No trips yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                AppleHealthCard {
                    VStack(spacing: 0) {
                        ForEach(Array(trips.enumerated()), id: \.element.id) { idx, trip in
                            NavigationLink {
                                TripDetailView(trip: trip)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "figure.outdoor.cycle")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.teal)
                                        .frame(width: 34, height: 34)
                                        .background(Color.teal.opacity(0.14), in: Circle())

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(String(format: "%.2f km", trip.distanceKm))
                                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                                .foregroundStyle(.primary)
                                            Text("· \(RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds)))")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(LF("%@ · %.1f Wh", trip.startedAt.formatted(.dateTime.month().day().hour().minute()), trip.netConsumedWh))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if let rate = trip.whPerKm {
                                        Text(String(format: "%.1f\nWh/km", rate))
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .multilineTextAlignment(.trailing)
                                            .foregroundStyle(.teal)
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)

                            if idx < trips.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Speed Band Bar Chart & Rows

struct SpeedBandBarChartView: View {
    let trip: RideTripRecord
    let metric: RideTabView.BandChartMetric

    var body: some View {
        Chart(SpeedBand.allCases) { band in
            let st = trip.stats(for: band)
            let yValue: Double = {
                switch metric {
                case .duration: return st.durationSeconds / 60.0
                case .energy: return st.energyWh
                case .distance: return st.distanceKm
                }
            }()
            BarMark(
                x: .value("Band", shortBandLabel(band)),
                y: .value(metric.rawValue, yValue)
            )
            .foregroundStyle(bandTint(band).gradient)
            .cornerRadius(6)
        }
        .chartYAxisLabel(position: .trailing) {
            Text(unitLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(height: 168)
    }

    private var unitLabel: String {
        switch metric {
        case .duration: return L("min")
        case .energy: return "Wh"
        case .distance: return "km"
        }
    }

    private func shortBandLabel(_ band: SpeedBand) -> String {
        switch band {
        case .idle: return "0-5"
        case .low: return "5-25"
        case .medium: return "25-45"
        case .high: return "45-65"
        case .sprint: return "65+"
        }
    }

    private func bandTint(_ band: SpeedBand) -> Color {
        switch band {
        case .idle: return .gray
        case .low: return .green
        case .medium: return .blue
        case .high: return .orange
        case .sprint: return .red
        }
    }
}

struct SpeedBandBreakdownRows: View {
    let trip: RideTripRecord

    var body: some View {
        VStack(spacing: 10) {
            ForEach(SpeedBand.allCases) { band in
                let st = trip.stats(for: band)
                if st.durationSeconds >= 1 || st.distanceKm >= 0.01 || st.energyWh >= 0.2 {
                    HStack {
                        Circle()
                            .fill(bandTint(band))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(band.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(band.rangeText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("\(RideTripRecord.formatDuration(st.durationSeconds)) · \(String(format: "%.2f km", st.distanceKm))")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.primary)
                            let rateStr = st.whPerKm.map { String(format: " · %.1f Wh/km", $0) } ?? ""
                            Text(String(format: "%.1f Wh%@", st.energyWh, rateStr))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func bandTint(_ band: SpeedBand) -> Color {
        switch band {
        case .idle: return .gray
        case .low: return .green
        case .medium: return .blue
        case .high: return .orange
        case .sprint: return .red
        }
    }
}

// MARK: - Trip Detail View

struct TripDetailView: View {
    let trip: RideTripRecord
    @State private var selectedMetric: RideTabView.BandChartMetric = .energy

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                AppleHealthCard {
                    VStack(alignment: .leading, spacing: 12) {
                        AppleHealthCardHeader(
                            icon: "figure.outdoor.cycle",
                            title: trip.startedAt.formatted(.dateTime.year().month().day().hour().minute()),
                            tint: .teal
                        )
                        let cols = [GridItem(.flexible()), GridItem(.flexible())]
                        LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                            detailPair(L("Distance"), String(format: "%.2f km", trip.distanceKm))
                            detailPair(L("Duration"), RideTripRecord.formatDuration(max(trip.movingSeconds, trip.totalSeconds)))
                            detailPair(L("Avg / Max"), String(format: "%.1f / %.1f km/h", trip.avgSpeedKmh, trip.maxSpeedKmh))
                            detailPair(L("Avg Efficiency"), trip.whPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "--")
                            detailPair(L("Energy Used"), String(format: "%.1f Wh", trip.netConsumedWh))
                            detailPair(L("Charge Used"), String(format: "%.2f Ah (%.1f%%)", trip.consumedAh, trip.socUsed))
                        }
                    }
                }

                AppleHealthCard {
                    VStack(alignment: .leading, spacing: 14) {
                        AppleHealthCardHeader(icon: "chart.bar.fill", title: L("Speed Band Breakdown"), tint: .blue)
                        Picker("Chart Metric", selection: $selectedMetric) {
                            ForEach(RideTabView.BandChartMetric.allCases) { metric in
                                Text(metric.localizedTitle).tag(metric)
                            }
                        }
                        .pickerStyle(.segmented)
                        SpeedBandBarChartView(trip: trip, metric: selectedMetric)
                        Divider()
                        SpeedBandBreakdownRows(trip: trip)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Trip Details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detailPair(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.weight(.bold).monospacedDigit())
        }
    }
}
