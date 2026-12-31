import ActivityKit
import Foundation

/// Manages Dynamic Island and Lock Screen Live Activities via ActivityKit.
///
/// Lifecycle:
/// 1. Starts automatically when a battery connects while the app is in the foreground (iOS requires foreground for Activity.request).
/// 2. Updates continuously in both foreground and background whenever BLE or GPS telemetry arrives.
/// 3. Ends automatically after all bound packs remain disconnected past the debounce window.
final class LiveActivityManager: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var areActivitiesEnabled: Bool = false
    @Published private(set) var lastStatusMessage: String = L("Stopped")

    private var currentActivity: Activity<BatteryLiveActivityAttributes>?
    private var lastUpdateSentAt: Date = .distantPast
    private var lastSentState: BatteryLiveActivityAttributes.ContentState?
    private var pendingStartOnForeground: Bool = false
    private var disconnectAutoEndWork: DispatchWorkItem?

    private let trace = DiagnosticTraceStore.shared

    init() {
        refreshAuthorizationStatus()
        recoverExistingActivity()
    }

    func refreshAuthorizationStatus() {
        areActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    }

    private func recoverExistingActivity() {
        let existing = Activity<BatteryLiveActivityAttributes>.activities
        if let first = existing.first {
            currentActivity = first
            isRunning = true
            lastStatusMessage = "Resumed active Live Activity"
            trace.record(.liveActivity, level: .info, "Recovered existing Live Activity (id=\(first.id))")
            for extra in existing.dropFirst() {
                Task { await extra.end(nil, dismissalPolicy: .immediate) }
            }
        }
    }

    func sync(
        multiState: MultiBatteryState?,
        displayName: String,
        isAnyPackConnected: Bool,
        isInForeground: Bool,
        forceStart: Bool = false
    ) {
        refreshAuthorizationStatus()

        guard let multiState, let merged = multiState.mergedSnapshot else {
            return
        }

        let fg = multiState.fuelGauge
        let preciseSOC = multiState.displayPreciseSOC
        let threshold = trace.lowBatteryAlertThreshold
        let isLow = threshold > 0 && preciseSOC <= Double(threshold) && merged.chargeState != .charging

        let contentState = BatteryLiveActivityAttributes.ContentState(
            preciseSOC: preciseSOC,
            estimatedRangeKm: multiState.autoEstimatedRangeKm,
            powerWatts: merged.powerWatts,
            voltage: merged.voltage,
            current: merged.current,
            speedKmh: fg?.currentSpeedKmh ?? 0,
            isCharging: merged.chargeState == .charging,
            isConnected: isAnyPackConnected || multiState.isDemoData,
            packCount: multiState.packs.count,
            pack1SOC: multiState.packs.first.map { Int($0.snapshot.displayPreciseSOC.rounded()) },
            pack2SOC: multiState.packs.count >= 2 ? Int(multiState.packs[1].snapshot.displayPreciseSOC.rounded()) : nil,
            maxTemperature: merged.maxTemperature,
            cellDiffMillivolts: multiState.maxCellDiffMillivolts,
            packVoltageSpread: multiState.packVoltageSpread,
            isLowBattery: isLow,
            updatedAt: Date()
        )

        if isAnyPackConnected || multiState.isDemoData {
            disconnectAutoEndWork?.cancel()
            disconnectAutoEndWork = nil
        } else {
            scheduleDisconnectAutoEnd(graceSeconds: 18.0, reason: "All packs disconnected; ending Live Activity")
        }

        if let activity = currentActivity, activity.activityState == .active {
            updateIfNeeded(activity: activity, state: contentState, isInForeground: isInForeground, force: forceStart)
            return
        } else {
            currentActivity = nil
            isRunning = false
        }

        guard forceStart || trace.autoStartLiveActivity else { return }
        guard forceStart || isAnyPackConnected || multiState.isDemoData else { return }

        guard areActivitiesEnabled else {
            lastStatusMessage = "Live Activities disabled in iOS Settings"
            trace.record(.liveActivity, level: .warn, "Cannot start Live Activity: disabled in system settings")
            return
        }

        guard isInForeground else {
            if !pendingStartOnForeground {
                pendingStartOnForeground = true
                lastStatusMessage = "Queued to start on return to foreground"
                trace.record(.liveActivity, level: .info, "Cannot create Live Activity in background; queued for foreground")
            }
            return
        }

        startActivity(displayName: displayName, state: contentState)
    }

    func scheduleDisconnectAutoEnd(graceSeconds: TimeInterval = 8.0, reason: String = "All packs disconnected") {
        let hasLive = isRunning || !Activity<BatteryLiveActivityAttributes>.activities.isEmpty
        guard hasLive else { return }
        if graceSeconds <= 0.1 {
            stopAll(reason: reason)
            return
        }
        guard disconnectAutoEndWork == nil else { return }
        trace.record(.liveActivity, level: .info, "All batteries offline; ending Live Activity in \(Int(graceSeconds))s unless reconnected")
        let work = DispatchWorkItem { [weak self] in
            self?.stopAll(reason: reason)
        }
        disconnectAutoEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + graceSeconds, execute: work)
    }

    func cancelDisconnectAutoEnd() {
        if disconnectAutoEndWork != nil {
            disconnectAutoEndWork?.cancel()
            disconnectAutoEndWork = nil
        }
    }

    func handleReturnToForeground(multiState: MultiBatteryState?, displayName: String, isAnyPackConnected: Bool) {
        if !isAnyPackConnected && multiState?.isDemoData != true {
            if isRunning || !Activity<BatteryLiveActivityAttributes>.activities.isEmpty {
                scheduleDisconnectAutoEnd(graceSeconds: 18.0, reason: "Returned to foreground with no connected packs")
            }
            return
        }
        cancelDisconnectAutoEnd()
        if pendingStartOnForeground || (trace.autoStartLiveActivity && isAnyPackConnected && !isRunning) {
            pendingStartOnForeground = false
            sync(
                multiState: multiState,
                displayName: displayName,
                isAnyPackConnected: isAnyPackConnected,
                isInForeground: true,
                forceStart: false
            )
        }
    }

    func stopAll(reason: String = "Stopped manually") {
        disconnectAutoEndWork?.cancel()
        disconnectAutoEndWork = nil
        pendingStartOnForeground = false

        let allActivities = Activity<BatteryLiveActivityAttributes>.activities
        currentActivity = nil
        isRunning = false
        lastSentState = nil
        lastStatusMessage = L("Stopped")
        trace.record(.liveActivity, level: .info, "Ended \(allActivities.count) Live Activities (\(reason))")

        Task {
            for activity in allActivities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Private Helpers

    private func startActivity(displayName: String, state: BatteryLiveActivityAttributes.ContentState) {
        let attributes = BatteryLiveActivityAttributes(displayName: displayName)
        let content = ActivityContent(
            state: state,
            staleDate: Date().addingTimeInterval(30 * 60)
        )
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            currentActivity = activity
            isRunning = true
            lastUpdateSentAt = Date()
            lastSentState = state
            lastStatusMessage = "Running (\(String(format: "%.1f%%", state.preciseSOC)) · \(state.estimatedRangeKm)km)"
            trace.record(.liveActivity, level: .info, "Started Live Activity id=\(activity.id) SOC=\(String(format: "%.1f", state.preciseSOC))% range=\(state.estimatedRangeKm)km power=\(state.absPowerWatts)W")
        } catch {
            lastStatusMessage = "Start failed: \(error.localizedDescription)"
            trace.record(.liveActivity, level: .error, "Failed to start Live Activity: \(error.localizedDescription)")
        }
    }

    private func updateIfNeeded(
        activity: Activity<BatteryLiveActivityAttributes>,
        state: BatteryLiveActivityAttributes.ContentState,
        isInForeground: Bool,
        force: Bool
    ) {
        let now = Date()
        let minInterval: TimeInterval = isInForeground ? 2.0 : 3.0
        let elapsed = now.timeIntervalSince(lastUpdateSentAt)

        let meaningfulChange: Bool = {
            guard let prev = lastSentState else { return true }
            if abs(prev.preciseSOC - state.preciseSOC) >= 0.1 { return true }
            if prev.estimatedRangeKm != state.estimatedRangeKm { return true }
            if abs(prev.absPowerWatts - state.absPowerWatts) >= 15 { return true }
            if abs(prev.speedKmh - state.speedKmh) >= 2.0 { return true }
            if abs(prev.voltage - state.voltage) >= 0.15 { return true }
            if abs((prev.maxTemperature ?? 0) - (state.maxTemperature ?? 0)) >= 0.5 { return true }
            if abs((prev.cellDiffMillivolts ?? 0) - (state.cellDiffMillivolts ?? 0)) >= 5 { return true }
            if prev.isConnected != state.isConnected || prev.isCharging != state.isCharging || prev.isLowBattery != state.isLowBattery {
                return true
            }
            return elapsed >= (isInForeground ? 10.0 : 15.0)
        }()

        guard force || (elapsed >= minInterval && meaningfulChange) else { return }

        lastUpdateSentAt = now
        lastSentState = state
        lastStatusMessage = "Synced (\(String(format: "%.1f%%", state.preciseSOC)) · \(state.estimatedRangeKm)km · \(state.compactPowerText))"

        let content = ActivityContent(
            state: state,
            staleDate: now.addingTimeInterval(30 * 60)
        )
        Task {
            await activity.update(content)
        }
        trace.record(.liveActivity, level: .debug, "Updated Live Activity (\(isInForeground ? "FG" : "BG")): \(String(format: "%.1f", state.preciseSOC))% / \(state.estimatedRangeKm)km / \(state.compactPowerText)")
    }
}
