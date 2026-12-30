import Foundation
import UIKit
import UserNotifications

/// Manages low-battery warnings (< 15% tier-1 and < 8% critical tier-2 with hysteresis)
/// and background auto-connect banners.
final class BatteryAlertManager: NSObject, ObservableObject {
    static let backgroundConnectNotificationPrefix = "voltpack_bg_connected_"
    private static let lastBGNotificationIDKey = "voltpack_last_bg_connect_notif_id"

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var alertStyle: UNAlertStyle = .none
    @Published private(set) var alertSetting: UNNotificationSetting = .notSupported
    @Published private(set) var lockScreenSetting: UNNotificationSetting = .notSupported
    @Published private(set) var timeSensitiveSetting: UNNotificationSetting = .notSupported
    @Published private(set) var scheduledDeliverySetting: UNNotificationSetting = .notSupported
    @Published private(set) var soundSetting: UNNotificationSetting = .notSupported
    @Published private(set) var lastAlertDescription: String? = nil

    private var hasAlertedLow: Bool = false
    private var hasAlertedCritical: Bool = false
    private var hasNotifiedBackgroundConnect: Bool = false
    private var pendingBackgroundClearWork: DispatchWorkItem?

    private let trace = DiagnosticTraceStore.shared

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.applySettings(settings)
            }
        }
    }

    private func applySettings(_ settings: UNNotificationSettings) {
        authorizationStatus = settings.authorizationStatus
        alertStyle = settings.alertStyle
        alertSetting = settings.alertSetting
        lockScreenSetting = settings.lockScreenSetting
        timeSensitiveSetting = settings.timeSensitiveSetting
        scheduledDeliverySetting = settings.scheduledDeliverySetting
        soundSetting = settings.soundSetting
    }

    private func settingsSummary(_ settings: UNNotificationSettings) -> String {
        let styleName: String
        switch settings.alertStyle {
        case .none: styleName = "none"
        case .banner: styleName = "temp"
        case .alert: styleName = "persistent"
        @unknown default: styleName = "unknown(\(settings.alertStyle.rawValue))"
        }
        return "style=\(styleName), banner=\(settings.alertSetting.rawValue), lock=\(settings.lockScreenSetting.rawValue), center=\(settings.notificationCenterSetting.rawValue), sound=\(settings.soundSetting.rawValue), ts=\(settings.timeSensitiveSetting.rawValue), sched=\(settings.scheduledDeliverySetting.rawValue)"
    }

    func requestPermissionIfNeeded(completion: ((Bool) -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            DispatchQueue.main.async {
                self?.refreshAuthorizationStatus()
                if let error {
                    self?.trace.record(.alert, level: .error, "Notification permission request failed: \(error.localizedDescription)")
                } else {
                    self?.trace.record(.alert, level: .info, "Notification permission result: \(granted ? "granted" : "denied")")
                }
                completion?(granted)
            }
        }
    }

    /// Evaluates current SOC against configured low-battery alert thresholds.
    func evaluate(
        preciseSOC: Double,
        estimatedRangeKm: Int,
        voltage: Double,
        isCharging: Bool,
        isDemoData: Bool
    ) {
        guard !isDemoData else { return }
        let threshold = trace.lowBatteryAlertThreshold
        guard threshold > 0 else { return }

        let resetThreshold = Double(threshold) + 3.0
        if preciseSOC >= resetThreshold {
            if hasAlertedLow {
                hasAlertedLow = false
                trace.record(.alert, level: .info, "SOC recovered to \(String(format: "%.1f", preciseSOC))%; low-battery alert latch reset")
            }
        }
        if preciseSOC >= 11.0 && hasAlertedCritical {
            hasAlertedCritical = false
        }

        guard !isCharging else { return }

        if preciseSOC <= Double(threshold) && !hasAlertedLow {
            hasAlertedLow = true
            let title = LF("⚠️ Battery Below %lld%% (%.1f%%)", threshold, preciseSOC)
            let body = LF("Est. ~%lld km remaining (%.1fV). Plan to charge soon.", estimatedRangeKm, voltage)
            deliverUrgentNotification(id: "voltpack_low_battery_tier1", title: title, body: body)
        }

        if preciseSOC <= 8.0 && !hasAlertedCritical {
            hasAlertedCritical = true
            let title = LF("🚨 Critical Battery (%.1f%%)", preciseSOC)
            let body = LF("Only ~%lld km left (%.1fV). Cutoff imminent — charge now!", estimatedRangeKm, voltage)
            deliverUrgentNotification(id: "voltpack_low_battery_tier2", title: title, body: body)
        }
    }

    /// Sends an immediate simulated low-battery alert for diagnostics.
    func sendTestAlert(currentSOC: Double, rangeKm: Int) {
        requestPermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastAlertDescription = L("Notification permission denied")
                return
            }
            let title = LF("⚠️ [Test] Battery Below 15%% (%.1f%%)", min(14.5, currentSOC))
            let body = LF("Est. ~%lld km remaining. Alerts trigger automatically below threshold.", max(1, rangeKm))
            self.deliverUrgentNotification(id: "voltpack_low_battery_test_\(Int(Date().timeIntervalSince1970))", title: title, body: body)
        }
    }

    /// Schedules a delayed local banner so the user can return to the Home/Lock screen and verify delivery.
    func scheduleDelayedBackgroundConnectTest(
        seconds: TimeInterval = 5.0,
        currentSOC: Double,
        rangeKm: Int,
        voltage: Double
    ) {
        requestPermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastAlertDescription = L("Notification permission denied")
                return
            }
            let center = UNUserNotificationCenter.current()
            center.getNotificationSettings { [weak self] settings in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.applySettings(settings)
                    let summary = self.settingsSummary(settings)
                    let title = LF("EV Connected · %.1f%%", currentSOC)
                    let body = LF("Est. %lld km range (%.1fV). Tap to show Live Activity.", max(1, rangeKm), voltage)
                    let id = "voltpack_bg_test_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6))"

                    let content = UNMutableNotificationContent()
                    content.title = title
                    content.body = body
                    content.sound = .default
                    content.interruptionLevel = (settings.timeSensitiveSetting == .enabled) ? .timeSensitive : .active
                    content.relevanceScore = 1.0

                    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1.0, seconds), repeats: false)
                    let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
                    center.add(request) { [weak self] error in
                        DispatchQueue.main.async {
                            if let error {
                                self?.trace.record(.alert, level: .error, "Failed to schedule 5s banner test: \(error.localizedDescription)")
                            } else {
                                self?.lastAlertDescription = LF("Scheduled banner in %llds — go to Home or Lock Screen now", Int(seconds))
                                self?.trace.record(.alert, level: .info, "Scheduled \(Int(seconds))s background banner test (id=\(id), \(summary))")
                            }
                        }
                    }
                }
            }
        }
    }

    func resetAlertLatch() {
        hasAlertedLow = false
        hasAlertedCritical = false
        trace.record(.alert, level: .info, "Low-battery alert latch reset manually")
    }

    /// Posts a local banner when BLE auto-connects in the background and no Live Activity is active yet.
    func notifyBackgroundConnectedIfNeeded(
        preciseSOC: Double,
        estimatedRangeKm: Int,
        voltage: Double,
        isCharging: Bool
    ) {
        cancelScheduledBackgroundConnectClear()
        guard !hasNotifiedBackgroundConnect else { return }
        hasNotifiedBackgroundConnect = true

        let title = isCharging
            ? LF("EV Charging · %.1f%%", preciseSOC)
            : LF("EV Connected · %.1f%%", preciseSOC)
        let body = LF("Est. %lld km range (%.1fV). Tap to show Live Activity.", estimatedRangeKm, voltage)

        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                self.applySettings(settings)
                let summary = self.settingsSummary(settings)
                guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                    self.hasNotifiedBackgroundConnect = false
                    self.trace.record(.alert, level: .warn, "Skipped background connect banner: auth=\(settings.authorizationStatus.rawValue) (\(summary))")
                    return
                }

                if let prevID = UserDefaults.standard.string(forKey: Self.lastBGNotificationIDKey) {
                    center.removeDeliveredNotifications(withIdentifiers: [prevID])
                    center.removePendingNotificationRequests(withIdentifiers: [prevID])
                }

                let newID = "\(Self.backgroundConnectNotificationPrefix)\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6))"
                UserDefaults.standard.set(newID, forKey: Self.lastBGNotificationIDKey)

                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                content.interruptionLevel = (settings.timeSensitiveSetting == .enabled) ? .timeSensitive : .active
                content.relevanceScore = 1.0

                let request = UNNotificationRequest(
                    identifier: newID,
                    content: content,
                    trigger: nil
                )
                center.add(request) { [weak self] error in
                    DispatchQueue.main.async {
                        if let error {
                            self?.hasNotifiedBackgroundConnect = false
                            self?.trace.record(.alert, level: .error, "Failed to post background connect banner: \(error.localizedDescription)")
                        } else {
                            self?.trace.record(.alert, level: .info, "Posted background connect banner (id=\(newID), \(summary)): \(title)")
                        }
                    }
                }
            }
        }
    }

    func cancelScheduledBackgroundConnectClear() {
        pendingBackgroundClearWork?.cancel()
        pendingBackgroundClearWork = nil
    }

    /// Retracts the background connect notification after leaving the vehicle so the next approach alerts again.
    func scheduleClearBackgroundConnectNotification(after seconds: TimeInterval) {
        if seconds <= 0.1 {
            clearBackgroundConnectNotification(resetLatch: true)
            return
        }
        guard pendingBackgroundClearWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.clearBackgroundConnectNotification(resetLatch: true)
        }
        pendingBackgroundClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func clearBackgroundConnectNotification(resetLatch: Bool) {
        cancelScheduledBackgroundConnectClear()
        if resetLatch {
            hasNotifiedBackgroundConnect = false
        }
        let center = UNUserNotificationCenter.current()
        if let prevID = UserDefaults.standard.string(forKey: Self.lastBGNotificationIDKey) {
            center.removeDeliveredNotifications(withIdentifiers: [prevID])
            center.removePendingNotificationRequests(withIdentifiers: [prevID])
            UserDefaults.standard.removeObject(forKey: Self.lastBGNotificationIDKey)
        }
        center.getDeliveredNotifications { notifications in
            let staleIDs = notifications
                .map { $0.request.identifier }
                .filter { $0.hasPrefix(Self.backgroundConnectNotificationPrefix) }
            if !staleIDs.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: staleIDs)
            }
        }
    }

    private func deliverUrgentNotification(id: String, title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                self.applySettings(settings)
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                content.interruptionLevel = (settings.timeSensitiveSetting == .enabled) ? .timeSensitive : .active
                content.relevanceScore = 1.0

                let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
                center.add(request) { [weak self] error in
                    DispatchQueue.main.async {
                        if let error {
                            self?.trace.record(.alert, level: .error, "Failed to post urgent alert: \(error.localizedDescription)")
                        } else {
                            self?.lastAlertDescription = "\(title) (\(Date().formatted(.dateTime.hour().minute().second())))"
                            self?.trace.record(.alert, level: .warn, "Delivered urgent alert: \(title) | \(body)")
                            let haptic = UINotificationFeedbackGenerator()
                            haptic.notificationOccurred(.error)
                        }
                    }
                }
            }
        }
    }
}

extension BatteryAlertManager: UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.identifier.hasPrefix(Self.backgroundConnectNotificationPrefix) {
            trace.record(.alert, level: .debug, "Suppressed foreground presentation of background connect banner (id=\(notification.request.identifier))")
            completionHandler([])
            return
        }
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let id = response.notification.request.identifier
        trace.record(.alert, level: .info, "User tapped notification (id=\(id))")
        if id.hasPrefix(Self.backgroundConnectNotificationPrefix) {
            // Keep latch set until didBecomeActive completes so in-flight BLE frames do not repost during launch.
            clearBackgroundConnectNotification(resetLatch: false)
        }
        completionHandler()
    }
}
