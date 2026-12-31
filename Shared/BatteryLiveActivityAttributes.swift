import ActivityKit
import Foundation

/// Shared Live Activity attributes and dynamic state for Dynamic Island and Lock Screen.
struct BatteryLiveActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// Combined state of charge (0.0...100.0%).
        var preciseSOC: Double
        /// Self-learning estimated remaining range (km).
        var estimatedRangeKm: Int
        /// Instantaneous total power (W); negative while discharging, positive while charging.
        var powerWatts: Double
        /// Average or pack voltage (V).
        var voltage: Double
        /// Combined current (A).
        var current: Double
        /// Current GPS speed (km/h).
        var speedKmh: Double
        /// Whether the battery is actively charging.
        var isCharging: Bool
        /// Whether at least one bound battery pack is connected.
        var isConnected: Bool
        /// Number of packs included in the aggregate state.
        var packCount: Int
        /// Pack #1 SOC (%).
        var pack1SOC: Int?
        /// Pack #2 SOC (%).
        var pack2SOC: Int?
        /// Highest NTC temperature across packs (°C).
        var maxTemperature: Double?
        /// Maximum intra-pack cell voltage delta (mV).
        var cellDiffMillivolts: Int?
        /// Voltage difference between parallel packs (V), nil for single pack.
        var packVoltageSpread: Double?
        /// Whether low-battery warning threshold has been reached.
        var isLowBattery: Bool
        /// Timestamp of the last telemetry update.
        var updatedAt: Date

        var roundedSOC: Int {
            max(0, min(100, Int(preciseSOC.rounded())))
        }

        var absPowerWatts: Int {
            Int(abs(powerWatts).rounded())
        }

        /// Compact power readout for Dynamic Island (e.g., 640W / 1.2kW).
        var compactPowerText: String {
            let w = abs(powerWatts)
            if w >= 1000 {
                return String(format: "%.1fkW", w / 1000.0)
            }
            return "\(Int(w.rounded()))W"
        }

        var compactTempText: String {
            guard let t = maxTemperature else { return "--" }
            return String(format: "%.1f°C", t)
        }

        var compactDeltaText: String {
            if let mv = cellDiffMillivolts {
                return "\(mv)mV"
            }
            if let spread = packVoltageSpread {
                return String(format: "%.2fV", spread)
            }
            return "--"
        }

        var statusLabel: String {
            if !isConnected { return L("Reconnecting") }
            if isCharging { return L("Charging") }
            if isLowBattery { return L("Low Battery") }
            if speedKmh >= 3.0 || current < -1.0 { return L("Riding") }
            return L("Standby")
        }
    }

    /// Static title shown in Live Activity headers (e.g., EV Battery Pack).
    var displayName: String
}
