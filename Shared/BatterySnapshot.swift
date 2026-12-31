import Foundation
import SwiftUI

@inline(__always)
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

@inline(__always)
func LF(_ key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), arguments: args)
}

/// Battery charge/discharge operating state.
enum BatteryChargeState: String, Codable, Equatable {
    case charging
    case discharging
    case idle

    var displayText: String {
        switch self {
        case .charging: return L("Charging")
        case .discharging: return L("Discharging")
        case .idle: return L("Idle")
        }
    }

    var symbolName: String {
        switch self {
        case .charging: return "bolt.fill"
        case .discharging: return "bicycle"
        case .idle: return "pause.circle.fill"
        }
    }
}

/// Speed bands tuned for 72V electric bikes and scooters.
enum SpeedBand: String, Codable, CaseIterable, Identifiable {
    case idle      // 0 - 5 km/h (stopped / traffic light)
    case low       // 5 - 25 km/h (low-speed cruise / traffic)
    case medium    // 25 - 45 km/h (commute)
    case high      // 45 - 65 km/h (fast cruise)
    case sprint    // 65+ km/h (top speed)

    var id: String { rawValue }

    var title: String {
        switch self {
        case .idle: return L("Idle / Stop")
        case .low: return L("Low Speed")
        case .medium: return L("Commute")
        case .high: return L("Fast Cruise")
        case .sprint: return L("Sprint")
        }
    }

    var rangeText: String {
        switch self {
        case .idle: return "0-5 km/h"
        case .low: return "5-25 km/h"
        case .medium: return "25-45 km/h"
        case .high: return "45-65 km/h"
        case .sprint: return "65+ km/h"
        }
    }

    /// Aerodynamic drag prior (Wh/km) used for Bayesian smoothing before enough samples exist.
    var physicalPriorWhPerKm: Double {
        switch self {
        case .idle: return 38.0
        case .low: return 24.0
        case .medium: return 34.0
        case .high: return 49.0
        case .sprint: return 68.0
        }
    }

    static func classify(speedKmh: Double) -> SpeedBand {
        switch speedKmh {
        case ..<5.0: return .idle
        case 5.0..<25.0: return .low
        case 25.0..<45.0: return .medium
        case 45.0..<65.0: return .high
        default: return .sprint
        }
    }
}

/// Duration, distance, and energy metrics accumulated within a single speed band.
struct SpeedBandStats: Codable, Equatable {
    var durationSeconds: Double = 0
    var distanceKm: Double = 0
    var energyWh: Double = 0

    var whPerKm: Double? {
        guard distanceKm >= 0.05 else { return nil }
        return energyWh / distanceKm
    }

    var avgSpeedKmh: Double {
        guard durationSeconds > 1 else { return 0 }
        return distanceKm / (durationSeconds / 3600.0)
    }
}

/// Recorded ride session with per-speed-band telemetry and energy usage.
struct RideTripRecord: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var startedAt: Date
    var updatedAt: Date
    var distanceKm: Double = 0
    var movingSeconds: Double = 0
    var totalSeconds: Double = 0
    var consumedWh: Double = 0
    var consumedAh: Double = 0
    var regenWh: Double = 0
    var startSOC: Double
    var endSOC: Double
    var maxSpeedKmh: Double = 0
    var speedBands: [String: SpeedBandStats] = [:]

    var netConsumedWh: Double {
        max(0, consumedWh - regenWh)
    }

    var socUsed: Double {
        max(0, startSOC - endSOC)
    }

    var avgSpeedKmh: Double {
        guard movingSeconds >= 5 else { return 0 }
        return distanceKm / (movingSeconds / 3600.0)
    }

    var whPerKm: Double? {
        guard distanceKm >= 0.15, netConsumedWh > 0.5 else { return nil }
        return netConsumedWh / distanceKm
    }

    var kmPerPercent: Double? {
        guard distanceKm >= 0.3, socUsed >= 0.3 else { return nil }
        return distanceKm / socUsed
    }

    func stats(for band: SpeedBand) -> SpeedBandStats {
        speedBands[band.rawValue] ?? SpeedBandStats()
    }

    /// Formats ride duration into compact localized units.
    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return LF("%lldh %02lldm", h, m)
        } else if m > 0 {
            return LF("%lldm %02llds", m, s)
        } else {
            return LF("%llds", s)
        }
    }
}

/// Persisted learned efficiency parameters for a single speed band.
struct SpeedBandLearnedStat: Codable, Equatable {
    var trackedKm: Double = 0
    var trackedWh: Double = 0
    var ewmaWhPerKm: Double

    init(trackedKm: Double = 0, trackedWh: Double = 0, ewmaWhPerKm: Double) {
        self.trackedKm = trackedKm
        self.trackedWh = trackedWh
        self.ewmaWhPerKm = ewmaWhPerKm
    }
}

/// Estimated remaining range under a given riding speed band.
struct RangeScenarioEstimate: Identifiable, Equatable {
    let band: SpeedBand
    let whPerKm: Double
    let rangeKm: Int
    let isLearned: Bool

    var id: String { band.rawValue }
}

/// Self-learning energy efficiency model persisted in shared storage.
struct LearnedEfficiencyProfile: Codable, Equatable {
    static let defaultPriorWhPerKm: Double = 38.0
    static let minReasonableWhPerKm: Double = 10.0
    static let maxReasonableWhPerKm: Double = 140.0

    var totalTrackedKm: Double = 0
    var totalTrackedWh: Double = 0
    var ewmaWhPerKm: Double = LearnedEfficiencyProfile.defaultPriorWhPerKm
    var speedBandLearned: [String: SpeedBandLearnedStat] = [:]
    var recentTrips: [RideTripRecord] = []
    var lastCalibratedAt: Date? = nil

    /// Incorporates a validated GPS + BMS energy segment while actively discharging.
    mutating func ingestSegment(distanceKm: Double, energyWh: Double, band: SpeedBand) {
        guard distanceKm > 0.002, energyWh >= 0 else { return }

        totalTrackedKm += distanceKm
        totalTrackedWh += energyWh

        guard band != .idle else { return }

        let segmentWhPerKm = min(Self.maxReasonableWhPerKm, max(Self.minReasonableWhPerKm, energyWh / distanceKm))

        // Bayesian shrinkage from physical prior during the first 12 km, then EWMA with ~25 km half-life.
        let priorEquivalentKm = 1.5
        if totalTrackedKm <= 12.0 {
            let blendedWh = totalTrackedWh + Self.defaultPriorWhPerKm * priorEquivalentKm
            let blendedKm = totalTrackedKm + priorEquivalentKm
            ewmaWhPerKm = min(Self.maxReasonableWhPerKm, max(Self.minReasonableWhPerKm, blendedWh / blendedKm))
        } else {
            let alpha = min(0.25, distanceKm / 25.0)
            ewmaWhPerKm = ewmaWhPerKm * (1.0 - alpha) + segmentWhPerKm * alpha
        }

        var bandStat = speedBandLearned[band.rawValue] ?? SpeedBandLearnedStat(ewmaWhPerKm: band.physicalPriorWhPerKm)
        bandStat.trackedKm += distanceKm
        bandStat.trackedWh += energyWh
        if bandStat.trackedKm <= 6.0 {
            let bWh = bandStat.trackedWh + band.physicalPriorWhPerKm * 0.8
            let bKm = bandStat.trackedKm + 0.8
            bandStat.ewmaWhPerKm = min(Self.maxReasonableWhPerKm, max(Self.minReasonableWhPerKm, bWh / bKm))
        } else {
            let bAlpha = min(0.30, distanceKm / 12.0)
            bandStat.ewmaWhPerKm = bandStat.ewmaWhPerKm * (1.0 - bAlpha) + segmentWhPerKm * bAlpha
        }
        speedBandLearned[band.rawValue] = bandStat
        lastCalibratedAt = Date()
    }

    /// Archives a completed trip, keeping the most recent 20 records.
    mutating func archiveTrip(_ trip: RideTripRecord) {
        guard trip.distanceKm >= 0.1 || trip.consumedWh >= 2.0 else { return }
        if let idx = recentTrips.firstIndex(where: { $0.id == trip.id }) {
            recentTrips[idx] = trip
        } else {
            recentTrips.insert(trip, at: 0)
        }
        if recentTrips.count > 20 {
            recentTrips.removeLast(recentTrips.count - 20)
        }
    }

    /// Computes effective Wh/km for the current riding condition or parked display.
    func effectiveWhPerKm(currentSpeedKmh: Double? = nil, activeTrip: RideTripRecord? = nil) -> Double {
        let baseRate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, ewmaWhPerKm))

        if let speed = currentSpeedKmh, speed >= 6.0 {
            let band = SpeedBand.classify(speedKmh: speed)
            var liveRate = baseRate

            if let bandStat = speedBandLearned[band.rawValue], bandStat.trackedKm >= 0.3 {
                liveRate = 0.60 * bandStat.ewmaWhPerKm + 0.40 * baseRate
            } else if let tripRate = activeTrip?.whPerKm, let tripKm = activeTrip?.distanceKm, tripKm >= 0.4 {
                let tripWeight = min(0.65, tripKm / 3.0)
                liveRate = tripWeight * tripRate + (1.0 - tripWeight) * baseRate
            } else if totalTrackedKm >= 0.5 {
                let ratio = band.physicalPriorWhPerKm / SpeedBand.medium.physicalPriorWhPerKm
                liveRate = baseRate * (0.45 + 0.55 * ratio)
            }
            return max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, liveRate))
        }

        if let tripRate = activeTrip?.whPerKm, let tripKm = activeTrip?.distanceKm, tripKm >= 1.0, totalTrackedKm < 15.0 {
            return max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, 0.5 * tripRate + 0.5 * baseRate))
        }
        return baseRate
    }

    /// Estimates remaining range in kilometers.
    func estimatedRangeKm(remainingWh: Double, currentSpeedKmh: Double? = nil, activeTrip: RideTripRecord? = nil) -> Int {
        guard remainingWh > 1.0 else { return 0 }
        let rate = effectiveWhPerKm(currentSpeedKmh: currentSpeedKmh, activeTrip: activeTrip)
        return max(0, Int((remainingWh / rate).rounded()))
    }

    /// Estimates full-charge range in kilometers.
    func estimatedFullRangeKm(nominalWh: Double) -> Int {
        guard nominalWh > 1.0 else { return 0 }
        let rate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, ewmaWhPerKm))
        return max(0, Int((nominalWh / rate).rounded()))
    }

    /// Generates low/medium/high speed scenario range estimates.
    func scenarioRanges(remainingWh: Double) -> [RangeScenarioEstimate] {
        let targets: [SpeedBand] = [.low, .medium, .high]
        let scale = ewmaWhPerKm / Self.defaultPriorWhPerKm
        return targets.map { band in
            if let learned = speedBandLearned[band.rawValue], learned.trackedKm >= 0.4 {
                let rate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, learned.ewmaWhPerKm))
                let km = remainingWh > 1 ? max(0, Int((remainingWh / rate).rounded())) : 0
                return RangeScenarioEstimate(band: band, whPerKm: rate, rangeKm: km, isLearned: true)
            } else {
                let rate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, band.physicalPriorWhPerKm * scale))
                let km = remainingWh > 1 ? max(0, Int((remainingWh / rate).rounded())) : 0
                return RangeScenarioEstimate(band: band, whPerKm: rate, rangeKm: km, isLearned: false)
            }
        }
    }

    var calibrationLabel: String {
        if totalTrackedKm < 0.3 {
            return L("Model estimate (auto-calibrates on ride)")
        } else if totalTrackedKm < 5.0 {
            return LF("Calibrating (%.1f km sampled)", totalTrackedKm)
        } else {
            return LF("Calibrated (%.1f km tracked)", totalTrackedKm)
        }
    }

    var isCalibrated: Bool {
        totalTrackedKm >= 0.3
    }
}

/// Real-time software fuel gauge and GPS range output shared between app and widgets.
struct FuelGaugeSnapshot: Codable, Equatable {
    var preciseSOC: Double
    var remainingWh: Double
    var nominalWh: Double
    var sessionConsumedWh: Double
    var sessionConsumedAh: Double
    var sessionChargedWh: Double
    var estimatedRangeKm: Int
    var learnedFullRangeKm: Int
    var effectiveWhPerKm: Double
    var calibrationKm: Double
    var calibrationLabel: String
    var currentSpeedKmh: Double
    var isRiding: Bool
    var activeTrip: RideTripRecord?
    var estimatedRemainingMinutes: Int?
}

/// Single battery pack (or aggregated multi-pack) telemetry snapshot.
struct BatterySnapshot: Codable, Equatable {
    var soc: Int
    var preciseSOC: Double? = nil
    var voltage: Double
    var current: Double
    var remainingAh: Double
    var nominalAh: Double
    var cycleCount: Int
    var temperatures: [Double]
    var cellCount: Int
    var cellVoltages: [Double]
    var chargeMosOn: Bool
    var dischargeMosOn: Bool
    var protectionMask: UInt16
    var deviceName: String
    var updatedAt: Date
    var isDemoData: Bool
    var peripheralUUID: String? = nil

    /// High-resolution state of charge (0.1% precision).
    var displayPreciseSOC: Double {
        if let preciseSOC {
            return max(0.0, min(100.0, preciseSOC))
        }
        if nominalAh > 0, remainingAh >= 0, remainingAh <= nominalAh * 1.05 {
            return max(0.0, min(100.0, (remainingAh / nominalAh) * 100.0))
        }
        return Double(max(0, min(100, soc)))
    }

    /// Nominal LFP platform voltage (3.20V per cell in series).
    var nominalPlatformVoltage: Double {
        let cells = cellCount > 0 ? cellCount : (cellVoltages.isEmpty ? 24 : cellVoltages.count)
        return Double(cells) * 3.20
    }

    var estimatedRemainingWh: Double {
        max(0, remainingAh) * nominalPlatformVoltage
    }

    var estimatedNominalWh: Double {
        (nominalAh > 0 ? nominalAh : 20.0) * nominalPlatformVoltage
    }

    var powerWatts: Double {
        voltage * current
    }

    var chargeState: BatteryChargeState {
        if current > 0.15 {
            return .charging
        } else if current < -0.15 {
            return .discharging
        } else {
            return .idle
        }
    }

    var maxTemperature: Double? {
        temperatures.max()
    }

    var maxCellVoltage: Double? {
        cellVoltages.max()
    }

    var minCellVoltage: Double? {
        cellVoltages.min()
    }

    var cellDiffMillivolts: Int? {
        guard let maxV = maxCellVoltage, let minV = minCellVoltage else { return nil }
        return Int(((maxV - minV) * 1000.0).rounded())
    }

    func fallbackEstimatedRangeKm(whPerKm: Double = LearnedEfficiencyProfile.defaultPriorWhPerKm) -> Int {
        let rate = max(LearnedEfficiencyProfile.minReasonableWhPerKm, whPerKm)
        return max(0, Int((estimatedRemainingWh / rate).rounded()))
    }

    var protectionAlerts: [String] {
        let flags: [(UInt16, String)] = [
            (1 << 0, L("Cell Overvoltage")),
            (1 << 1, L("Cell Undervoltage")),
            (1 << 2, L("Pack Overvoltage")),
            (1 << 3, L("Pack Undervoltage")),
            (1 << 4, L("Charge Over-Temp")),
            (1 << 5, L("Charge Under-Temp")),
            (1 << 6, L("Discharge Over-Temp")),
            (1 << 7, L("Discharge Under-Temp")),
            (1 << 8, L("Charge Overcurrent")),
            (1 << 9, L("Discharge Overcurrent")),
            (1 << 10, L("Short Circuit")),
            (1 << 11, L("AFE IC Fault")),
            (1 << 12, L("MOS Software Lock"))
        ]
        return flags.compactMap { (protectionMask & $0.0) != 0 ? $0.1 : nil }
    }

    var accentColor: Color {
        if chargeState == .charging {
            return .cyan
        }
        switch soc {
        case 50...100:
            return .green
        case 20..<50:
            return .orange
        default:
            return .red
        }
    }

    static func demoSample(
        soc: Int = 86,
        charging: Bool = false,
        deviceName: String = "Pack 1 (Demo)",
        peripheralUUID: String? = "demo-pack-1"
    ) -> BatterySnapshot {
        let baseCell = 3.22 + (Double(soc) / 100.0) * 0.14
        let cells: [Double] = (0..<24).map { idx in
            let offset = Double((idx % 5) - 2) * 0.002
            return ((baseCell + offset) * 1000).rounded() / 1000.0
        }
        let totalV = cells.reduce(0, +)
        return BatterySnapshot(
            soc: soc,
            preciseSOC: Double(soc),
            voltage: (totalV * 100).rounded() / 100.0,
            current: charging ? 4.8 : 0.0,
            remainingAh: (20.0 * Double(soc) / 100.0 * 100).rounded() / 100.0,
            nominalAh: 20.0,
            cycleCount: 18,
            temperatures: [26.4, 25.9],
            cellCount: 24,
            cellVoltages: cells,
            chargeMosOn: true,
            dischargeMosOn: true,
            protectionMask: 0,
            deviceName: deviceName,
            updatedAt: Date(),
            isDemoData: true,
            peripheralUUID: peripheralUUID
        )
    }
}

/// Supported BLE BMS wire protocols.
enum BMSProtocolType: String, Codable, CaseIterable, Equatable {
    case jbd   // JBD / Xiaoxiang (0xDD 0xA5 ...)
    case daly  // Daly (0xA5 ...)
    case jk    // JK-BMS BLE02 (0xAA 0x55 0x90 0xEB ...)

    var displayName: String {
        switch self {
        case .jbd: return L("JBD BMS")
        case .daly: return L("Daly BMS")
        case .jk: return L("JK BMS")
        }
    }
}

/// Persisted bound Bluetooth battery device record.
struct BoundBatteryDevice: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var alias: String? = nil
    var preferredServiceUUID: String? = nil
    var preferredProtocol: BMSProtocolType? = nil
    var addedAt: Date = Date()

    var displayLabel: String {
        if let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name
    }

    var compactLabel: String {
        let label = displayLabel
        if label.count <= 8 { return label }
        return "...\(label.suffix(4))"
    }
}

/// Individual battery pack record inside a multi-pack state.
struct BatteryPackRecord: Codable, Identifiable, Equatable {
    var id: String
    var displayName: String
    var snapshot: BatterySnapshot
    var isConnected: Bool

    var compactLabel: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 8 { return trimmed }
        return "...\(trimmed.suffix(4))"
    }
}

/// Aggregated multi-battery state persisted for app and WidgetKit sharing.
struct MultiBatteryState: Codable, Equatable {
    var packs: [BatteryPackRecord]
    var updatedAt: Date
    var fuelGauge: FuelGaugeSnapshot? = nil

    var totalCount: Int {
        packs.count
    }

    var onlineCount: Int {
        packs.filter { $0.isConnected }.count
    }

    var isMultiPack: Bool {
        packs.count > 1
    }

    var isDemoData: Bool {
        !packs.isEmpty && packs.allSatisfy { $0.snapshot.isDemoData }
    }

    var autoEstimatedRangeKm: Int {
        if let fg = fuelGauge {
            return fg.estimatedRangeKm
        }
        return mergedSnapshot?.fallbackEstimatedRangeKm() ?? 0
    }

    var displayPreciseSOC: Double {
        if let fg = fuelGauge {
            return fg.preciseSOC
        }
        return mergedSnapshot?.displayPreciseSOC ?? 0
    }

    var packVoltageSpread: Double? {
        guard packs.count >= 2 else { return nil }
        let voltages = packs.map { $0.snapshot.voltage }.filter { $0 > 0 }
        guard let maxV = voltages.max(), let minV = voltages.min() else { return nil }
        return ((maxV - minV) * 100).rounded() / 100.0
    }

    var labeledProtectionAlerts: [String] {
        if packs.count <= 1 {
            return packs.first?.snapshot.protectionAlerts ?? []
        }
        return packs.flatMap { pack in
            pack.snapshot.protectionAlerts.map { "[\(pack.displayName)] \($0)" }
        }
    }

    /// Worst (maximum) intra-pack cell voltage delta (mV) across all packs.
    var maxCellDiffMillivolts: Int? {
        packs.compactMap { $0.snapshot.cellDiffMillivolts }.max()
    }

    /// Computes capacity-weighted merged telemetry across all bound packs.
    var mergedSnapshot: BatterySnapshot? {
        guard !packs.isEmpty else { return nil }
        if packs.count == 1, let only = packs.first {
            var snap = only.snapshot
            snap.deviceName = only.displayName
            if let fg = fuelGauge {
                snap.preciseSOC = fg.preciseSOC
                snap.soc = Int(fg.preciseSOC.rounded())
            }
            return snap
        }

        let now = Date()
        let livePacks = packs.filter { $0.isConnected || now.timeIntervalSince($0.snapshot.updatedAt) <= 90 }
        let activeForInstant = livePacks.isEmpty ? packs : livePacks

        let totalWeight = packs.reduce(0.0) { acc, pack in
            acc + (pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0)
        }
        let weightedPreciseSOC = packs.reduce(0.0) { acc, pack in
            let w = pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0
            return acc + pack.snapshot.displayPreciseSOC * w
        }
        let computedPreciseSOC = totalWeight > 0 ? (weightedPreciseSOC / totalWeight) : 0.0
        let finalPreciseSOC = fuelGauge?.preciseSOC ?? computedPreciseSOC
        let mergedSOC = Int(finalPreciseSOC.rounded())

        let totalRemainingAh = packs.reduce(0.0) { $0 + $1.snapshot.remainingAh }
        let totalNominalAh = packs.reduce(0.0) { acc, pack in
            acc + (pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0)
        }

        let validVoltages = activeForInstant.map { $0.snapshot.voltage }.filter { $0 > 0 }
        let avgVoltage = validVoltages.isEmpty
            ? 0.0
            : validVoltages.reduce(0, +) / Double(validVoltages.count)

        let totalCurrent = activeForInstant.reduce(0.0) { $0 + $1.snapshot.current }
        let maxCycle = packs.map { $0.snapshot.cycleCount }.max() ?? 0
        let allTemps = packs.flatMap { $0.snapshot.temperatures }
        let maxCells = packs.map { $0.snapshot.cellCount }.max() ?? 24
        let allChargeMosOn = packs.allSatisfy { $0.snapshot.chargeMosOn }
        let allDischargeMosOn = packs.allSatisfy { $0.snapshot.dischargeMosOn }
        let combinedProtection = packs.reduce(UInt16(0)) { $0 | $1.snapshot.protectionMask }
        let latestUpdate = packs.map { $0.snapshot.updatedAt }.max() ?? updatedAt
        let names = packs.map { $0.displayName }.joined(separator: " + ")

        return BatterySnapshot(
            soc: max(0, min(100, mergedSOC)),
            preciseSOC: max(0.0, min(100.0, (finalPreciseSOC * 10).rounded() / 10.0)),
            voltage: (avgVoltage * 100).rounded() / 100.0,
            current: (totalCurrent * 100).rounded() / 100.0,
            remainingAh: (totalRemainingAh * 100).rounded() / 100.0,
            nominalAh: (totalNominalAh * 100).rounded() / 100.0,
            cycleCount: maxCycle,
            temperatures: allTemps,
            cellCount: maxCells,
            cellVoltages: [],
            chargeMosOn: allChargeMosOn,
            dischargeMosOn: allDischargeMosOn,
            protectionMask: combinedProtection,
            deviceName: names,
            updatedAt: latestUpdate,
            isDemoData: isDemoData,
            peripheralUUID: nil
        )
    }

    static func demoDualSample(soc1: Int = 88, soc2: Int = 84, charging: Bool = false) -> MultiBatteryState {
        let now = Date()
        let p1 = BatteryPackRecord(
            id: "demo-pack-1",
            displayName: "Pack 1 (Demo)",
            snapshot: BatterySnapshot.demoSample(
                soc: soc1,
                charging: charging,
                deviceName: "VP-Pack-A (Demo)",
                peripheralUUID: "demo-pack-1"
            ),
            isConnected: true
        )
        let p2 = BatteryPackRecord(
            id: "demo-pack-2",
            displayName: "Pack 2 (Demo)",
            snapshot: BatterySnapshot.demoSample(
                soc: soc2,
                charging: charging,
                deviceName: "VP-Pack-B (Demo)",
                peripheralUUID: "demo-pack-2"
            ),
            isConnected: true
        )
        let avgSOC = Double(soc1 + soc2) / 2.0
        let nominalWh = 40.0 * 76.8
        let remainingWh = nominalWh * (avgSOC / 100.0)
        let whPerKm = 34.5
        let demoTrip = RideTripRecord(
            startedAt: now.addingTimeInterval(-1420),
            updatedAt: now,
            distanceKm: 13.6,
            movingSeconds: 1240,
            totalSeconds: 1420,
            consumedWh: 469.2,
            consumedAh: 6.11,
            regenWh: 0,
            startSOC: min(100, avgSOC + 14.0),
            endSOC: avgSOC,
            maxSpeedKmh: 58.4,
            speedBands: [
                SpeedBand.idle.rawValue: SpeedBandStats(durationSeconds: 180, distanceKm: 0.05, energyWh: 4.2),
                SpeedBand.low.rawValue: SpeedBandStats(durationSeconds: 260, distanceKm: 1.35, energyWh: 32.0),
                SpeedBand.medium.rawValue: SpeedBandStats(durationSeconds: 620, distanceKm: 6.80, energyWh: 215.0),
                SpeedBand.high.rawValue: SpeedBandStats(durationSeconds: 360, distanceKm: 5.40, energyWh: 218.0)
            ]
        )
        let fg = FuelGaugeSnapshot(
            preciseSOC: avgSOC,
            remainingWh: remainingWh,
            nominalWh: nominalWh,
            sessionConsumedWh: 469.2,
            sessionConsumedAh: 6.11,
            sessionChargedWh: 0,
            estimatedRangeKm: Int((remainingWh / whPerKm).rounded()),
            learnedFullRangeKm: Int((nominalWh / whPerKm).rounded()),
            effectiveWhPerKm: whPerKm,
            calibrationKm: 13.6,
            calibrationLabel: "Demo · 34.5 Wh/km",
            currentSpeedKmh: charging ? 0 : 38.2,
            isRiding: !charging,
            activeTrip: demoTrip,
            estimatedRemainingMinutes: charging ? nil : 118
        )
        return MultiBatteryState(packs: [p1, p2], updatedAt: now, fuelGauge: fg)
    }
}

/// User preferences shared between the host app and WidgetKit extension.
struct BatteryUserSettings: Codable, Equatable {
    static let defaultPlaceholderNames: Set<String> = [
        "", "VoltPack", "EV Battery", "EV Battery Pack", "Battery Pack"
    ]

    var displayName: String = ""
    /// Legacy field retained for decode compatibility; range is now computed automatically.
    var fullRangeKm: Double = 80.0
    var boundDevices: [BoundBatteryDevice] = []
    var savedPeripheralUUID: String? = nil
    var savedPeripheralName: String? = nil

    var localizedDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.defaultPlaceholderNames.contains(trimmed) {
            return L("EV Battery Pack")
        }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case displayName
        case fullRangeKm
        case boundDevices
        case savedPeripheralUUID
        case savedPeripheralName
    }

    init(
        displayName: String = "",
        fullRangeKm: Double = 80.0,
        boundDevices: [BoundBatteryDevice] = [],
        savedPeripheralUUID: String? = nil,
        savedPeripheralName: String? = nil
    ) {
        self.displayName = displayName
        self.fullRangeKm = fullRangeKm
        self.boundDevices = boundDevices
        self.savedPeripheralUUID = savedPeripheralUUID
        self.savedPeripheralName = savedPeripheralName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        self.displayName = Self.defaultPlaceholderNames.contains(rawName) ? "" : rawName
        self.fullRangeKm = try container.decodeIfPresent(Double.self, forKey: .fullRangeKm) ?? 80.0
        self.savedPeripheralUUID = try container.decodeIfPresent(String.self, forKey: .savedPeripheralUUID)
        self.savedPeripheralName = try container.decodeIfPresent(String.self, forKey: .savedPeripheralName)
        var devices = try container.decodeIfPresent([BoundBatteryDevice].self, forKey: .boundDevices) ?? []

        if devices.isEmpty, let legacyID = savedPeripheralUUID, !legacyID.isEmpty {
            devices.append(
                BoundBatteryDevice(
                    id: legacyID,
                    name: savedPeripheralName ?? "Battery Pack",
                    alias: nil,
                    preferredServiceUUID: nil,
                    preferredProtocol: nil,
                    addedAt: Date()
                )
            )
        }
        self.boundDevices = devices
    }
}
