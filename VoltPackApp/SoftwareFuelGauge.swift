import Foundation

/// High-resolution software coulomb & energy fuel gauge using trapezoidal integration
/// fused with hardware BMS capacity and RSOC cross-checking.
///
/// Design:
/// 1. When sample intervals are <= 15s, applies trapezoidal integration to (V, I) for delta Ah and Wh.
/// 2. Cross-checks BMS `remainingAh / nominalAh` against the authoritative RSOC byte (`payload[19]`):
///    - When within 3%, blends smoothly with the 0.01Ah hardware coulomb counter.
///    - When diverged by > 3% (e.g., cold-weather derating on some BMS firmwares), anchors to
///      `RSOC * nominalAh` while retaining 1Hz current integration for smooth 0.1% resolution.
/// 3. Across gaps > 15s, reconciles energy using hardware deltas only when anchor mode is unchanged.
/// 4. Computes remaining Wh against nominal LFP platform voltage (cells * 3.20V) to avoid voltage-sag jitter.
final class SoftwareFuelGauge {
    struct EnergyDelta {
        let dischargedWh: Double
        let dischargedAh: Double
        let chargedWh: Double
        let chargedAh: Double
        let dtSeconds: Double
        let packPreciseSOC: Double
        let packPreciseRemainingAh: Double
        let usedRSOCAnchor: Bool
    }

    private struct PackState {
        var lastTimestamp: Date
        var lastVoltage: Double
        var lastCurrent: Double
        var lastAnchorRemainingAh: Double
        var lastUsedRSOCAnchor: Bool
        var preciseRemainingAh: Double
        var nominalAh: Double
        var cellCount: Int
        var hardwareSOC: Int

        var platformVoltage: Double {
            Double(cellCount > 0 ? cellCount : 24) * 3.20
        }

        var preciseSOC: Double {
            guard nominalAh > 0 else { return Double(max(0, min(100, hardwareSOC))) }
            return max(0.0, min(100.0, (preciseRemainingAh / nominalAh) * 100.0))
        }

        var remainingWh: Double {
            max(0.0, preciseRemainingAh) * platformVoltage
        }

        var nominalWh: Double {
            max(1.0, nominalAh) * platformVoltage
        }
    }

    private var packStates: [String: PackState] = [:]

    private(set) var sessionConsumedWh: Double = 0
    private(set) var sessionConsumedAh: Double = 0
    private(set) var sessionChargedWh: Double = 0
    private(set) var sessionChargedAh: Double = 0

    /// Selects raw hardware remainingAh when consistent with RSOC (<= 3% delta), otherwise anchors to RSOC * nominalAh.
    private func resolveAnchorRemainingAh(info: JBDProtocol.BasicInfo, nominal: Double) -> (anchorAh: Double, usedRSOCAnchor: Bool) {
        let hwSOC = Double(max(0, min(100, info.soc)))
        let rsocAh = (hwSOC / 100.0) * nominal
        let rawRemAh = max(0.0, min(nominal * 1.05, info.remainingAh))

        guard nominal > 0, rawRemAh > 0 else {
            return (rsocAh, true)
        }

        let rawCapSOC = (rawRemAh / nominal) * 100.0
        if abs(rawCapSOC - hwSOC) > 3.0 {
            return (rsocAh, true)
        }
        return (rawRemAh, false)
    }

    func ingest(
        packID: String,
        info: JBDProtocol.BasicInfo,
        fallbackCellCount: Int,
        timestamp: Date = Date()
    ) -> EnergyDelta {
        let nominal = info.nominalAh > 0 ? info.nominalAh : 20.0
        let cells = info.cellCount > 0 ? info.cellCount : (fallbackCellCount > 0 ? fallbackCellCount : 24)
        let resolved = resolveAnchorRemainingAh(info: info, nominal: nominal)
        let anchorAh = resolved.anchorAh
        let usedRSOCAnchor = resolved.usedRSOCAnchor

        guard var prev = packStates[packID] else {
            let initial = PackState(
                lastTimestamp: timestamp,
                lastVoltage: info.voltage,
                lastCurrent: info.current,
                lastAnchorRemainingAh: anchorAh,
                lastUsedRSOCAnchor: usedRSOCAnchor,
                preciseRemainingAh: anchorAh,
                nominalAh: nominal,
                cellCount: cells,
                hardwareSOC: info.soc
            )
            packStates[packID] = initial
            return EnergyDelta(
                dischargedWh: 0,
                dischargedAh: 0,
                chargedWh: 0,
                chargedAh: 0,
                dtSeconds: 0,
                packPreciseSOC: initial.preciseSOC,
                packPreciseRemainingAh: initial.preciseRemainingAh,
                usedRSOCAnchor: usedRSOCAnchor
            )
        }

        let dt = timestamp.timeIntervalSince(prev.lastTimestamp)
        var deltaAh: Double = 0
        var deltaWh: Double = 0
        let modeChanged = (usedRSOCAnchor != prev.lastUsedRSOCAnchor)

        if dt > 0.05 && dt <= 15.0 {
            let avgCurrent = 0.5 * (prev.lastCurrent + info.current)
            let pPrev = prev.lastVoltage * prev.lastCurrent
            let pNow = info.voltage * info.current
            let avgPower = 0.5 * (pPrev + pNow)

            deltaAh = avgCurrent * (dt / 3600.0)
            deltaWh = avgPower * (dt / 3600.0)

            var nextPreciseAh = modeChanged ? anchorAh : (prev.preciseRemainingAh + deltaAh)

            if usedRSOCAnchor {
                let diffAh = anchorAh - nextPreciseAh
                let diffSOC = abs(diffAh) / max(0.1, nominal) * 100.0
                if diffSOC > 2.5 {
                    nextPreciseAh = anchorAh
                } else if info.soc != prev.hardwareSOC || diffSOC > 0.95 {
                    nextPreciseAh = nextPreciseAh * 0.60 + anchorAh * 0.40
                }
            } else {
                let hwDiff = anchorAh - nextPreciseAh
                if abs(hwDiff) > 0.18 {
                    nextPreciseAh = anchorAh
                } else if abs(anchorAh - prev.lastAnchorRemainingAh) >= 0.005 {
                    nextPreciseAh = nextPreciseAh * 0.65 + anchorAh * 0.35
                }
            }
            prev.preciseRemainingAh = max(0.0, min(nominal * 1.05, nextPreciseAh))
        } else if dt > 15.0 {
            if !modeChanged {
                let hwDeltaAh = anchorAh - prev.lastAnchorRemainingAh
                if abs(hwDeltaAh) <= nominal {
                    let avgV = 0.5 * (prev.lastVoltage + info.voltage)
                    deltaAh = hwDeltaAh
                    deltaWh = hwDeltaAh * (avgV > 20 ? avgV : prev.platformVoltage)
                }
            }
            prev.preciseRemainingAh = anchorAh
        }

        prev.lastTimestamp = timestamp
        prev.lastVoltage = info.voltage
        prev.lastCurrent = info.current
        prev.lastAnchorRemainingAh = anchorAh
        prev.lastUsedRSOCAnchor = usedRSOCAnchor
        prev.nominalAh = nominal
        prev.cellCount = cells
        prev.hardwareSOC = info.soc
        packStates[packID] = prev

        var dischargedWh: Double = 0
        var dischargedAh: Double = 0
        var chargedWh: Double = 0
        var chargedAh: Double = 0

        if deltaWh < 0 {
            dischargedWh = -deltaWh
            dischargedAh = max(0, -deltaAh)
            sessionConsumedWh += dischargedWh
            sessionConsumedAh += dischargedAh
        } else if deltaWh > 0 {
            chargedWh = deltaWh
            chargedAh = max(0, deltaAh)
            sessionChargedWh += chargedWh
            sessionChargedAh += chargedAh
        }

        return EnergyDelta(
            dischargedWh: dischargedWh,
            dischargedAh: dischargedAh,
            chargedWh: chargedWh,
            chargedAh: chargedAh,
            dtSeconds: max(0, dt),
            packPreciseSOC: prev.preciseSOC,
            packPreciseRemainingAh: prev.preciseRemainingAh,
            usedRSOCAnchor: usedRSOCAnchor
        )
    }

    func removePack(packID: String) {
        packStates.removeValue(forKey: packID)
    }

    func resetSessionCounters() {
        sessionConsumedWh = 0
        sessionConsumedAh = 0
        sessionChargedWh = 0
        sessionChargedAh = 0
    }

    /// Aggregates capacity-weighted SOC (0.1% precision), remaining Wh, and nominal Wh across all packs.
    func combinedTotals(packs: [BatteryPackRecord]) -> (preciseSOC: Double, remainingWh: Double, nominalWh: Double) {
        guard !packs.isEmpty else { return (0, 0, 0) }

        var totalRemWh: Double = 0
        var totalNomWh: Double = 0
        var weightedSOC: Double = 0
        var totalWeight: Double = 0

        for pack in packs {
            if let live = packStates[pack.id] {
                totalRemWh += live.remainingWh
                totalNomWh += live.nominalWh
                weightedSOC += live.preciseSOC * live.nominalAh
                totalWeight += live.nominalAh
            } else {
                let snap = pack.snapshot
                let nomAh = snap.nominalAh > 0 ? snap.nominalAh : 20.0
                totalRemWh += snap.estimatedRemainingWh
                totalNomWh += snap.estimatedNominalWh
                weightedSOC += snap.displayPreciseSOC * nomAh
                totalWeight += nomAh
            }
        }

        let mergedSOC = totalWeight > 0 ? (weightedSOC / totalWeight) : 0
        let roundedSOC = max(0.0, min(100.0, (mergedSOC * 10.0).rounded() / 10.0))
        return (roundedSOC, totalRemWh, totalNomWh)
    }
}
