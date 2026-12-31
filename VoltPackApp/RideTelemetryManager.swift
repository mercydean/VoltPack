import CoreLocation
import Foundation
import SwiftUI

/// GPS ride recorder, speed-band energy breakdown, and self-learning range estimator.
///
/// Key safeguards:
/// 1. Only incorporates GPS distance into efficiency learning while batteries are online and actively discharging,
///    preventing car/train rides from contaminating EV range estimates.
/// 2. With parallel packs, updates the Wh/km model only when all bound packs are connected simultaneously.
/// 3. Tolerates traffic lights and regenerative braking spikes without splitting trips: requires >= 30s stationary
///    AND >= 45s continuous > 1.5A charging current to treat as wall charging, 5 min idle to sleep high-accuracy GPS,
///    and 10 min idle to archive a trip.
/// 4. Supports low-power connected background keep-alive so Lock Screen Live Activities stay fresh while riding,
///    and stops location updates completely once disconnected.
final class RideTelemetryManager: NSObject, ObservableObject {
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var isTrackingGPS: Bool = false
    @Published var currentSpeedKmh: Double = 0
    @Published var gpsAccuracyMeters: Double? = nil
    @Published var activeTrip: RideTripRecord? = nil
    @Published var efficiencyProfile: LearnedEfficiencyProfile

    private let locationManager = CLLocationManager()
    private var lastValidLocation: CLLocation?
    private var lastLocationTimestamp: Date?
    private var lastTripClockTickAt: Date?
    private var lastMovementAt: Date?
    private var lastDischargingAt: Date?
    private var sustainedChargingStartedAt: Date?
    private var smoothedDischargeWatts: Double = 0
    private var isBackgroundKeepAliveEnabled: Bool = false
    private var idleWatchdogTimer: Timer?

    /// Accumulated battery Wh since the previous validated GPS displacement segment.
    private var pendingCalibrationWh: Double = 0
    private var lastProfilePersistKm: Double = 0
    private var latestTotalCurrent: Double = 0
    private var latestAllBoundOnline: Bool = false
    private var latestAnyPackOnline: Bool = false
    private var latestPreciseSOC: Double = 0
    private var isManualRidePinned: Bool = false

    var onTelemetryUpdated: (() -> Void)?
    var onBackgroundLocationHeartbeat: (() -> Void)?

    override init() {
        let loaded = SharedBatteryStore.shared.loadEfficiencyProfile()
        self.efficiencyProfile = loaded
        self.lastProfilePersistKm = loaded.totalTrackedKm
        super.init()

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5.0
        locationManager.activityType = .otherNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
        self.authorizationStatus = locationManager.authorizationStatus
    }

    // MARK: - Public Controls

    var hasLocationPermission: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    var isActivelyRiding: Bool {
        if currentSpeedKmh >= 3.0 { return true }
        if let lastMove = lastMovementAt, Date().timeIntervalSince(lastMove) <= 20.0 { return true }
        if latestTotalCurrent < -1.5 { return true }
        return false
    }

    func requestLocationPermission() {
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    func startTripManually() {
        isManualRidePinned = true
        if !hasLocationPermission {
            requestLocationPermission()
        }
        startGPSIfAuthorized()
        ensureActiveTrip(startSOC: latestPreciseSOC)
        onTelemetryUpdated?()
    }

    func endCurrentTrip() {
        isManualRidePinned = false
        archiveAndClearActiveTrip()
        stopGPS()
        onTelemetryUpdated?()
    }

    func resetLearnedProfile() {
        efficiencyProfile = LearnedEfficiencyProfile()
        lastProfilePersistKm = 0
        pendingCalibrationWh = 0
        SharedBatteryStore.shared.clearEfficiencyProfile()
        onTelemetryUpdated?()
    }

    // MARK: - BMS Energy Integration Hook

    func ingestBatterySample(
        dischargedWh: Double,
        dischargedAh: Double,
        chargedWh: Double,
        dtSeconds: Double,
        totalCurrent: Double,
        totalPowerWatts: Double,
        mergedPreciseSOC: Double,
        anyPackOnline: Bool,
        allBoundOnline: Bool
    ) {
        let now = Date()
        latestTotalCurrent = totalCurrent
        latestAnyPackOnline = anyPackOnline
        latestAllBoundOnline = allBoundOnline
        latestPreciseSOC = mergedPreciseSOC

        if totalPowerWatts < -20.0 {
            let absW = -totalPowerWatts
            smoothedDischargeWatts = smoothedDischargeWatts == 0
                ? absW
                : (smoothedDischargeWatts * 0.75 + absW * 0.25)
            lastDischargingAt = now
        } else if totalCurrent > 0.8 {
            smoothedDischargeWatts = 0
        }

        // Distinguish brief regen braking from real wall charging:
        // require speed < 1.5 km/h, stationary >= 30s, and continuous > 1.5A charge current for >= 45s.
        let isStationaryForCharging: Bool = {
            if currentSpeedKmh >= 1.5 { return false }
            if let lastMove = lastMovementAt, now.timeIntervalSince(lastMove) < 30.0 { return false }
            return true
        }()

        if totalCurrent > 1.5 && isStationaryForCharging {
            if sustainedChargingStartedAt == nil {
                sustainedChargingStartedAt = now
            }
            if let started = sustainedChargingStartedAt, now.timeIntervalSince(started) >= 45.0 {
                if activeTrip != nil {
                    DiagnosticTraceStore.shared.record(.gps, level: .info, "Detected sustained stationary charging (>= 45s); archiving active trip")
                    archiveAndClearActiveTrip()
                }
                if !isManualRidePinned {
                    stopGPS()
                }
                pendingCalibrationWh = 0
                return
            }
        } else {
            sustainedChargingStartedAt = nil
        }

        if totalCurrent < -1.5 && hasLocationPermission && !isTrackingGPS {
            startGPSIfAuthorized()
        }

        if totalCurrent < -1.5 || currentSpeedKmh >= 3.0 {
            ensureActiveTrip(startSOC: mergedPreciseSOC)
        }

        if var trip = activeTrip {
            trip.updatedAt = now
            trip.endSOC = mergedPreciseSOC
            trip.consumedWh += dischargedWh
            trip.consumedAh += dischargedAh
            if chargedWh > 0 {
                trip.regenWh += chargedWh
            }

            let clockDt: Double
            if let lastTick = lastTripClockTickAt {
                clockDt = max(0, min(15.0, now.timeIntervalSince(lastTick)))
            } else {
                clockDt = 0
            }
            lastTripClockTickAt = now

            trip.totalSeconds += clockDt
            let band = SpeedBand.classify(speedKmh: currentSpeedKmh)
            var stats = trip.speedBands[band.rawValue] ?? SpeedBandStats()
            stats.energyWh += dischargedWh
            if band == .idle && clockDt > 0 {
                stats.durationSeconds += clockDt
            }
            trip.speedBands[band.rawValue] = stats

            activeTrip = trip
        }

        if allBoundOnline && dischargedWh > 0 {
            pendingCalibrationWh += dischargedWh
        } else if !allBoundOnline {
            pendingCalibrationWh = 0
        }

        checkIdleAutoSleep(now: now)
    }

    // MARK: - Build Combined FuelGaugeSnapshot

    func buildFuelGaugeSnapshot(
        gauge: SoftwareFuelGauge,
        mergedPreciseSOC: Double,
        totalRemainingWh: Double,
        totalNominalWh: Double
    ) -> FuelGaugeSnapshot {
        let speedForModel: Double? = isActivelyRiding ? currentSpeedKmh : nil
        let effectiveRate = efficiencyProfile.effectiveWhPerKm(
            currentSpeedKmh: speedForModel,
            activeTrip: activeTrip
        )
        let remainingKm = efficiencyProfile.estimatedRangeKm(
            remainingWh: totalRemainingWh,
            currentSpeedKmh: speedForModel,
            activeTrip: activeTrip
        )
        let fullKm = efficiencyProfile.estimatedFullRangeKm(nominalWh: totalNominalWh)

        var estMinutes: Int? = nil
        if isActivelyRiding && smoothedDischargeWatts >= 40.0 && totalRemainingWh > 1.0 {
            let hours = totalRemainingWh / smoothedDischargeWatts
            estMinutes = max(1, min(999, Int((hours * 60.0).rounded())))
        }

        return FuelGaugeSnapshot(
            preciseSOC: mergedPreciseSOC,
            remainingWh: (totalRemainingWh * 10).rounded() / 10.0,
            nominalWh: (totalNominalWh * 10).rounded() / 10.0,
            sessionConsumedWh: (gauge.sessionConsumedWh * 10).rounded() / 10.0,
            sessionConsumedAh: (gauge.sessionConsumedAh * 100).rounded() / 100.0,
            sessionChargedWh: (gauge.sessionChargedWh * 10).rounded() / 10.0,
            estimatedRangeKm: remainingKm,
            learnedFullRangeKm: fullKm,
            effectiveWhPerKm: (effectiveRate * 10).rounded() / 10.0,
            calibrationKm: (efficiencyProfile.totalTrackedKm * 10).rounded() / 10.0,
            calibrationLabel: efficiencyProfile.calibrationLabel,
            currentSpeedKmh: (currentSpeedKmh * 10).rounded() / 10.0,
            isRiding: isActivelyRiding,
            activeTrip: activeTrip,
            estimatedRemainingMinutes: estMinutes
        )
    }

    // MARK: - GPS Lifecycle & Connected Background Keep-Alive

    func setConnectedBackgroundKeepAlive(enabled: Bool) {
        isBackgroundKeepAliveEnabled = enabled
        guard hasLocationPermission else {
            if !enabled {
                locationManager.showsBackgroundLocationIndicator = false
                locationManager.allowsBackgroundLocationUpdates = false
                locationManager.stopUpdatingLocation()
            }
            return
        }

        if enabled {
            if !isTrackingGPS {
                // Only use silent background keep-alive when authorized Always; under WhenInUse iOS forces
                // the blue Dynamic Island location pill continuously even when showsBackgroundLocationIndicator is false.
                if authorizationStatus == .authorizedAlways {
                    locationManager.allowsBackgroundLocationUpdates = true
                    locationManager.showsBackgroundLocationIndicator = false
                    locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
                    locationManager.distanceFilter = kCLDistanceFilterNone
                    locationManager.startUpdatingLocation()
                    DiagnosticTraceStore.shared.record(.gps, level: .debug, "Enabled silent low-power background keep-alive while BLE is connected")
                } else {
                    DiagnosticTraceStore.shared.record(.gps, level: .debug, "Skipped idle background location keep-alive (WhenInUse auth would show persistent location pill)")
                }
            }
        } else {
            stopAllLocationUpdatesForDisconnect(reason: "keep-alive disabled")
        }
    }

    /// Fully tears down both high-accuracy GPS and background keep-alive when all batteries are disconnected
    /// so iOS immediately dismisses any Dynamic Island / status-bar location indicator.
    func stopAllLocationUpdatesForDisconnect(reason: String) {
        let wasActive = isTrackingGPS || isBackgroundKeepAliveEnabled
        isBackgroundKeepAliveEnabled = false
        isManualRidePinned = false
        isTrackingGPS = false
        stopIdleWatchdog()
        currentSpeedKmh = 0
        lastValidLocation = nil
        lastLocationTimestamp = nil
        locationManager.showsBackgroundLocationIndicator = false
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.stopUpdatingLocation()
        if activeTrip != nil {
            archiveAndClearActiveTrip()
        }
        if wasActive {
            DiagnosticTraceStore.shared.record(.gps, level: .info, "Stopped all location updates (\(reason))")
        }
        onTelemetryUpdated?()
    }

    private func startIdleWatchdog() {
        idleWatchdogTimer?.invalidate()
        idleWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.checkIdleAutoSleep(now: Date())
        }
    }

    private func stopIdleWatchdog() {
        idleWatchdogTimer?.invalidate()
        idleWatchdogTimer = nil
    }

    private func startGPSIfAuthorized() {
        guard hasLocationPermission else { return }
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.showsBackgroundLocationIndicator = true
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5.0
        if !isTrackingGPS {
            lastValidLocation = nil
            lastLocationTimestamp = nil
            locationManager.startUpdatingLocation()
            isTrackingGPS = true
            startIdleWatchdog()
            DiagnosticTraceStore.shared.record(.gps, level: .info, "Started high-accuracy GPS ride tracking")
        }
    }

    private func stopGPS() {
        stopIdleWatchdog()
        if isTrackingGPS {
            isTrackingGPS = false
            if isBackgroundKeepAliveEnabled && authorizationStatus == .authorizedAlways {
                locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
                locationManager.distanceFilter = kCLDistanceFilterNone
                locationManager.showsBackgroundLocationIndicator = false
                DiagnosticTraceStore.shared.record(.gps, level: .info, "High-accuracy GPS paused; stepped down to silent low-power keep-alive")
            } else {
                locationManager.showsBackgroundLocationIndicator = false
                locationManager.allowsBackgroundLocationUpdates = false
                locationManager.stopUpdatingLocation()
                DiagnosticTraceStore.shared.record(.gps, level: .info, "GPS stopped to save power")
            }
        }
        currentSpeedKmh = 0
        lastValidLocation = nil
        lastLocationTimestamp = nil
    }

    private func ensureActiveTrip(startSOC: Double) {
        if activeTrip == nil {
            let now = Date()
            lastTripClockTickAt = now
            activeTrip = RideTripRecord(
                startedAt: now,
                updatedAt: now,
                startSOC: startSOC,
                endSOC: startSOC
            )
        }
    }

    private func archiveAndClearActiveTrip() {
        guard let trip = activeTrip else { return }
        if trip.distanceKm >= 0.08 || trip.movingSeconds >= 20.0 || trip.consumedWh >= 5.0 {
            efficiencyProfile.archiveTrip(trip)
            SharedBatteryStore.shared.saveEfficiencyProfile(efficiencyProfile)
            lastProfilePersistKm = efficiencyProfile.totalTrackedKm
        }
        activeTrip = nil
        lastTripClockTickAt = nil
        sustainedChargingStartedAt = nil
        pendingCalibrationWh = 0
    }

    private func checkIdleAutoSleep(now: Date) {
        let lastActive = [lastMovementAt, lastDischargingAt].compactMap { $0 }.max()
        guard let lastActive else { return }
        let idleTime = now.timeIntervalSince(lastActive)

        if idleTime > 300.0 && isTrackingGPS && !isManualRidePinned {
            stopGPS()
        }
        if idleTime > 600.0 && activeTrip != nil && !isManualRidePinned {
            DiagnosticTraceStore.shared.record(.gps, level: .info, "Parked for 10+ minutes; archiving active trip")
            archiveAndClearActiveTrip()
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension RideTelemetryManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if hasLocationPermission {
            if latestTotalCurrent < -1.5 || isManualRidePinned {
                startGPSIfAuthorized()
            } else if isBackgroundKeepAliveEnabled {
                setConnectedBackgroundKeepAlive(enabled: true)
            }
        }
        onTelemetryUpdated?()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        onBackgroundLocationHeartbeat?()
        guard isTrackingGPS else { return }
        for location in locations {
            processLocation(location)
        }
    }

    private func processLocation(_ location: CLLocation) {
        let now = location.timestamp
        guard abs(now.timeIntervalSinceNow) <= 15.0 else { return }
        guard location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= 35.0 else { return }

        gpsAccuracyMeters = location.horizontalAccuracy

        var speedKmh: Double = 0
        if location.speed >= 0 {
            speedKmh = location.speed * 3.6
        } else if let prev = lastValidLocation {
            let dt = now.timeIntervalSince(prev.timestamp)
            if dt > 0.3 {
                speedKmh = (location.distance(from: prev) / dt) * 3.6
            }
        }

        if speedKmh > 130.0 { return }
        if speedKmh < 1.2 { speedKmh = 0 }
        currentSpeedKmh = speedKmh

        defer {
            lastValidLocation = location
            lastLocationTimestamp = now
        }

        guard let prev = lastValidLocation else { return }
        let dt = now.timeIntervalSince(prev.timestamp)
        guard dt > 0.2 && dt <= 20.0 else { return }

        let meters = location.distance(from: prev)
        let impliedSpeedKmh = (meters / dt) * 3.6
        guard impliedSpeedKmh <= 130.0 else { return }

        let jitterFloor = max(3.0, min(12.0, location.horizontalAccuracy * 0.45))
        guard meters >= jitterFloor && (speedKmh >= 1.8 || impliedSpeedKmh >= 2.5) else {
            return
        }

        let batteryActivelyPowering = latestAnyPackOnline && (
            latestTotalCurrent < -0.5 ||
            (lastDischargingAt.map { Date().timeIntervalSince($0) <= 25.0 } ?? false)
        )
        if !batteryActivelyPowering && speedKmh > 8.0 && !isManualRidePinned {
            pendingCalibrationWh = 0
            DiagnosticTraceStore.shared.record(.gps, level: .debug, "Filtered non-EV motion: speed=\(String(format: "%.1f", speedKmh))km/h with no battery discharge")
            return
        }

        let segmentKm = meters / 1000.0
        let effectiveSpeed = speedKmh > 0 ? speedKmh : impliedSpeedKmh
        let band = SpeedBand.classify(speedKmh: effectiveSpeed)
        lastMovementAt = Date()

        ensureActiveTrip(startSOC: latestPreciseSOC)
        if var trip = activeTrip {
            trip.updatedAt = Date()
            trip.distanceKm += segmentKm
            trip.movingSeconds += dt
            trip.maxSpeedKmh = max(trip.maxSpeedKmh, effectiveSpeed)

            var stats = trip.speedBands[band.rawValue] ?? SpeedBandStats()
            stats.distanceKm += segmentKm
            stats.durationSeconds += dt
            trip.speedBands[band.rawValue] = stats
            activeTrip = trip
        }

        if latestAllBoundOnline && batteryActivelyPowering && pendingCalibrationWh > 0.05 {
            let energyForSegment = pendingCalibrationWh
            pendingCalibrationWh = 0
            efficiencyProfile.ingestSegment(
                distanceKm: segmentKm,
                energyWh: energyForSegment,
                band: band
            )
            DiagnosticTraceStore.shared.record(.gps, level: .debug, "Learned segment: +\(String(format: "%.3f", segmentKm))km / \(String(format: "%.2f", energyForSegment))Wh [\(band.rawValue)] -> model=\(String(format: "%.1f", efficiencyProfile.ewmaWhPerKm))Wh/km")

            if efficiencyProfile.totalTrackedKm - lastProfilePersistKm >= 0.25 {
                SharedBatteryStore.shared.saveEfficiencyProfile(efficiencyProfile)
                lastProfilePersistKm = efficiencyProfile.totalTrackedKm
            }
        }

        onTelemetryUpdated?()
    }
}
