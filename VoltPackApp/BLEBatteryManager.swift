import BackgroundTasks
import CoreBluetooth
import Foundation
import SwiftUI
import UIKit
import WidgetKit

/// Discovered BLE peripheral entry shown in the scanner sheet.
struct DiscoveredBMSDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let isLikelyBMS: Bool
    let advertisedServices: [String]
}

/// Live connection state of a single bound battery pack.
enum PackConnectionState: Equatable {
    case disconnected
    case connecting
    case reconnecting
    case connected

    var displayText: String {
        switch self {
        case .disconnected: return L("Disconnected")
        case .connecting: return L("Connecting...")
        case .reconnecting: return L("Auto-reconnect")
        case .connected: return L("Connected")
        }
    }

    var isConnected: Bool {
        self == .connected
    }
}

/// Aggregate connection status displayed in the Summary header.
enum BLEConnectionState: Equatable {
    case bluetoothUnavailable(String)
    case disconnected
    case scanning
    case connecting(String)
    case connected(String)

    var statusText: String {
        switch self {
        case .bluetoothUnavailable(let reason): return reason
        case .disconnected: return L("No Battery Bound")
        case .scanning: return L("Scanning nearby batteries...")
        case .connecting(let text): return text
        case .connected(let text): return text
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// Per-pack BLE session state:
/// - Re-entrancy-safe GATT discovery & single-shot notify subscription
/// - Multi-protocol auto-detection (JBD / Daly / JK-BMS) with half-duplex echo filtering
/// - Serialized command queue, timeout retries, and 5-second reconnect grace period
private final class BatterySession {
    let id: UUID
    var displayName: String
    var peripheral: CBPeripheral?
    var activeServiceUUID: String?
    var notifyCharacteristic: CBCharacteristic?
    var writeCharacteristic: CBCharacteristic?

    let jbdAssembler = JBDFrameAssembler()
    let dalyAssembler = DalyFrameAssembler()
    let jkAssembler = JKFrameAssembler()

    var activeProtocol: BMSProtocolType = .jbd
    var protocolLocked: Bool = false
    var probeStep: Int = 0
    var preferWriteWithResponse: Bool = false
    var unparsedRxTraceCount: Int = 0

    // Temporary Daly multi-frame fields
    var dalyVoltage: Double = 0
    var dalyCurrent: Double = 0
    var dalySOC: Int = 0
    var dalyTemps: [Double] = []
    var dalyChargeMos: Bool = true
    var dalyDischargeMos: Bool = true
    var dalyRemAh: Double = 0
    var dalyCellCount: Int = 0
    var dalyCycleCount: Int = 0

    var lastBasicInfo: JBDProtocol.BasicInfo?
    var lastCellVoltages: [Double] = []

    var rawState: PackConnectionState = .disconnected
    var displayState: PackConnectionState = .disconnected

    var connectInitiatedAt: Date?
    var lastConnectedAt: Date?
    var lastRxAt: Date?
    var lastRSSIReadAt: Date = .distantPast
    var pollStep: Int = 0
    var reconnectAttempt: Int = 0
    var recentDisconnects: [Date] = []

    var isDiscoveringGATT: Bool = false
    var notifySubscriptionRequested: Bool = false
    var fallbackFullServiceScanTried: Bool = false
    var fallbackFullCharScanTried: Bool = false
    var startupSyncScheduled: Bool = false

    // Half-duplex serialized command queue
    var commandQueue: [JBDProtocol.Command] = []
    var inFlightCommand: JBDProtocol.Command?
    var inFlightSentAt: Date?
    var inFlightRetries: Int = 0
    var consecutiveTimeouts: Int = 0

    var commandTimeoutWork: DispatchWorkItem?
    var interCommandDelayWork: DispatchWorkItem?
    var startupFallbackWork: DispatchWorkItem?
    var pendingReconnectWork: DispatchWorkItem?
    var gracePeriodWork: DispatchWorkItem?
    /// Waits for didDisconnectPeripheral after an explicit cancel before calling connect again.
    var awaitingCancelBeforeReconnect: Bool = false
    /// Tracks whether pending connect was armed in the background so foreground return can promote it once.
    var armedWhileBackground: Bool = false
    /// Minimum 15s cooldown between foreground promote resets.
    var lastForegroundPromoteAt: Date = .distantPast
    /// Last RSSI written to trace (logged on initial read or >= 6 dBm delta).
    var lastLoggedRSSI: Int? = nil
    /// Tracks whether the RSOC anchor divergence notice was logged for this session.
    var loggedRSOCAnchorNotice: Bool = false
    /// Active read-only BMS EEPROM configuration probe state (nil when idle).
    var activeConfigProbe: ConfigProbeContext? = nil

    enum ConfigProbeStep {
        case read(UInt8, String)
        case enterFactory
        case exitFactoryNoSave

        var expectedCommand: UInt8 {
            switch self {
            case .read(let reg, _): return reg
            case .enterFactory: return 0x00
            case .exitFactoryNoSave: return 0x01
            }
        }
    }

    final class ConfigProbeContext {
        var remainingSteps: [ConfigProbeStep]
        var currentStep: ConfigProbeStep?
        var didSendFactoryEnter: Bool = false
        var consecutiveEEPROMFailures: Int = 0
        var stepTimeoutWork: DispatchWorkItem?
        var result: BMSConfigProbeResult

        init(steps: [ConfigProbeStep], result: BMSConfigProbeResult) {
            self.remainingSteps = steps
            self.result = result
        }
    }

    init(id: UUID, displayName: String, preferredProtocol: BMSProtocolType?) {
        self.id = id
        self.displayName = displayName
        if let preferredProtocol {
            self.activeProtocol = preferredProtocol
            self.protocolLocked = true
        }
    }

    func resetTransferState() {
        commandTimeoutWork?.cancel()
        commandTimeoutWork = nil
        interCommandDelayWork?.cancel()
        interCommandDelayWork = nil
        startupFallbackWork?.cancel()
        startupFallbackWork = nil
        activeConfigProbe?.stepTimeoutWork?.cancel()
        activeConfigProbe?.stepTimeoutWork = nil
        activeConfigProbe = nil
        inFlightCommand = nil
        inFlightSentAt = nil
        inFlightRetries = 0
        commandQueue.removeAll()
        jbdAssembler.reset()
        dalyAssembler.reset()
        jkAssembler.reset()
        startupSyncScheduled = false
    }

    func resetLinkState() {
        resetTransferState()
        activeServiceUUID = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        isDiscoveringGATT = false
        notifySubscriptionRequested = false
        fallbackFullServiceScanTried = false
        fallbackFullCharScanTried = false
        consecutiveTimeouts = 0
        unparsedRxTraceCount = 0
        if !protocolLocked {
            probeStep = 0
            preferWriteWithResponse = false
        }
    }
}

/// CoreBluetooth multi-pack central manager with state restoration and seamless auto-reconnect.
final class BLEBatteryManager: NSObject, ObservableObject {
    static let backgroundRefreshTaskID = "com.voltpack.app.refresh"

    private let seamlessGracePeriod: TimeInterval = 5.0
    private let commandTimeoutSeconds: TimeInterval = 3.0
    private let interCommandGapSeconds: TimeInterval = 0.14

    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var discoveredDevices: [DiscoveredBMSDevice] = []
    @Published var multiState: MultiBatteryState?
    @Published var packConnectionStates: [String: PackConnectionState] = [:]
    @Published var packRSSIs: [String: Int] = [:]
    @Published var settings: BatteryUserSettings
    @Published var debugLogs: [String] = []
    @Published var lastErrorMessage: String?
    @Published var bmsConfigProbes: [String: BMSConfigProbeResult] = [:]

    let fuelGauge = SoftwareFuelGauge()
    let rideTelemetry = RideTelemetryManager()
    let liveActivity = LiveActivityManager()
    let alertManager = BatteryAlertManager()
    let traceStore = DiagnosticTraceStore.shared

    var snapshot: BatterySnapshot? {
        multiState?.mergedSnapshot
    }

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var sessions: [UUID: BatterySession] = [:]
    private var manualDisconnectIDs: Set<UUID> = []

    private var pollTimer: Timer?
    private var currentForegroundPollInterval: TimeInterval = 2.5
    private var assistScanDelayWork: DispatchWorkItem?
    private var autoScanStopWork: DispatchWorkItem?
    private var isUserScanning: Bool = false
    private var isAutoDiscoveryScanning: Bool = false
    private var lastAutoDiscoveryScanAt: Date = .distantPast

    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTaskEndWork: DispatchWorkItem?
    private var backgroundTaskDeadline: Date = .distantPast
    private var disconnectLocationStopWork: DispatchWorkItem?

    private var lastWidgetReloadAt: Date = .distantPast
    private var lastWidgetSignature: String = ""
    private var lastBackgroundHeartbeatPollAt: Date = .distantPast
    private var isInForeground: Bool = (UIApplication.shared.applicationState == .active)
    private var shouldAutoConnectWhenPoweredOn: Bool = true

    private var isActuallyInForeground: Bool {
        isInForeground && UIApplication.shared.applicationState == .active
    }

    private let ignoredStandardServiceUUIDs: Set<String> = ["1800", "1801", "180A", "180F"]

    override init() {
        self.settings = SharedBatteryStore.shared.loadSettings()
        self.multiState = SharedBatteryStore.shared.loadMultiState()
        super.init()

        for device in settings.boundDevices {
            if let uuid = UUID(uuidString: device.id) {
                sessions[uuid] = BatterySession(
                    id: uuid,
                    displayName: device.displayLabel,
                    preferredProtocol: device.preferredProtocol
                )
                packConnectionStates[device.id] = .reconnecting
            }
        }

        self.centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.voltpack.ble.central.v2",
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )

        let store = SharedBatteryStore.shared
        log("BLE engine initialized | mode=\(isInForeground ? "foreground" : "background-wake") | bound=\(settings.boundDevices.count) | storage=\(store.sharedChannelSummary)")
        rideTelemetry.onTelemetryUpdated = { [weak self] in
            self?.refreshFuelGaugeProjectionFromTelemetry()
        }
        rideTelemetry.onBackgroundLocationHeartbeat = { [weak self] in
            self?.handleBackgroundLocationHeartbeat()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.isInForeground else { return }
            self.handleScenePhaseChange(isActive: true)
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isInForeground else { return }
            self.handleScenePhaseChange(isActive: false)
        }
        refreshAggregateConnectionState()
    }

    // MARK: - Bound Device Helpers

    func isDeviceBound(_ id: UUID) -> Bool {
        let key = id.uuidString
        return settings.boundDevices.contains(where: { $0.id == key })
    }

    func boundDevice(for id: UUID) -> BoundBatteryDevice? {
        let key = id.uuidString
        return settings.boundDevices.first(where: { $0.id == key })
    }

    func connectionState(for deviceID: String) -> PackConnectionState {
        packConnectionStates[deviceID] ?? .disconnected
    }

    func rssi(for deviceID: String) -> Int? {
        packRSSIs[deviceID]
    }

    // MARK: - Public Actions

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            lastErrorMessage = L("Turn on Bluetooth in Settings")
            return
        }
        stopAutoDiscoveryScan()
        isUserScanning = true
        discoveredDevices.removeAll()
        lastErrorMessage = nil
        refreshAggregateConnectionState()

        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("Started manual BLE scan")
    }

    func stopScanning() {
        isUserScanning = false
        if !isAutoDiscoveryScanning && centralManager.isScanning {
            centralManager.stopScan()
            log("Stopped BLE scan")
        }
        refreshAggregateConnectionState()
    }

    func bindAndConnect(device: DiscoveredBMSDevice) {
        let key = device.id.uuidString
        manualDisconnectIDs.remove(device.id)

        if !settings.boundDevices.contains(where: { $0.id == key }) {
            let newBound = BoundBatteryDevice(
                id: key,
                name: device.name,
                alias: nil,
                preferredServiceUUID: nil,
                preferredProtocol: nil,
                addedAt: Date()
            )
            settings.boundDevices.append(newBound)
            if settings.savedPeripheralUUID == nil {
                settings.savedPeripheralUUID = key
                settings.savedPeripheralName = device.name
            }
            SharedBatteryStore.shared.saveSettings(settings)
            log("Bound new battery: \(device.name) (total=\(settings.boundDevices.count))")
        }

        let session = ensureSession(for: device.id, displayName: boundDevice(for: device.id)?.displayLabel ?? device.name)
        if let peripheral = peripheralsByID[device.id] ?? session.peripheral {
            initiateConnect(peripheral: peripheral, session: session, isReconnect: false)
        } else {
            connectBoundDevice(id: device.id, reason: "manual bind")
        }
        ensurePollingTimerRunning()
    }

    func unbindDevice(idString: String) {
        if let uuid = UUID(uuidString: idString) {
            manualDisconnectIDs.insert(uuid)
            if let session = sessions[uuid] {
                session.pendingReconnectWork?.cancel()
                session.pendingReconnectWork = nil
                session.gracePeriodWork?.cancel()
                session.gracePeriodWork = nil
                if let p = session.peripheral {
                    centralManager.cancelPeripheralConnection(p)
                }
                session.resetLinkState()
                sessions.removeValue(forKey: uuid)
            }
        }

        settings.boundDevices.removeAll(where: { $0.id == idString })
        settings.savedPeripheralUUID = settings.boundDevices.first?.id
        settings.savedPeripheralName = settings.boundDevices.first?.name
        SharedBatteryStore.shared.saveSettings(settings)

        packConnectionStates.removeValue(forKey: idString)
        packRSSIs.removeValue(forKey: idString)
        fuelGauge.removePack(packID: idString)

        if var current = multiState {
            current.packs.removeAll(where: { $0.id == idString })
            current.updatedAt = Date()
            if current.packs.isEmpty {
                multiState = nil
                SharedBatteryStore.shared.clearMultiState()
            } else {
                multiState = current
                SharedBatteryStore.shared.saveMultiState(current)
            }
            forceReloadWidgets(reason: "unbind")
        }

        log("Unbound battery: \(idString)")
        refreshAggregateConnectionState()
    }

    func renameDevice(idString: String, alias: String) {
        let cleaned = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idString }) else { return }
        settings.boundDevices[idx].alias = cleaned.isEmpty ? nil : cleaned
        let newLabel = settings.boundDevices[idx].displayLabel
        SharedBatteryStore.shared.saveSettings(settings)

        if let uuid = UUID(uuidString: idString) {
            sessions[uuid]?.displayName = newLabel
        }
        if var current = multiState,
           let pIdx = current.packs.firstIndex(where: { $0.id == idString }) {
            current.packs[pIdx].displayName = newLabel
            current.packs[pIdx].snapshot.deviceName = newLabel
            current.updatedAt = Date()
            multiState = current
            SharedBatteryStore.shared.saveMultiState(current)
        }
        forceReloadWidgets(reason: "rename")
        log("Renamed battery to: \(newLabel)")
    }

    func connectAllBoundDevices(reason: String = "auto-connect") {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }
        guard !settings.boundDevices.isEmpty else {
            refreshAggregateConnectionState()
            return
        }

        let serviceUUIDs = JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: serviceUUIDs)
        for p in systemConnected where isDeviceBound(p.identifier) {
            peripheralsByID[p.identifier] = p
        }

        let boundUUIDs = settings.boundDevices.compactMap { UUID(uuidString: $0.id) }
        let cachedPeripherals = centralManager.retrievePeripherals(withIdentifiers: boundUUIDs)
        for p in cachedPeripherals {
            peripheralsByID[p.identifier] = p
        }

        var missingImmediately = false
        var anyNotYetConnected = false
        var connectOrderIndex = 0

        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            manualDisconnectIDs.remove(uuid)
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            if let p = session.peripheral ?? peripheralsByID[uuid], p.state == .connected {
                session.peripheral = p
                p.delegate = self
                markSessionConnected(session)
                liveActivity.cancelDisconnectAutoEnd()
                if session.writeCharacteristic != nil && session.notifyCharacteristic != nil {
                    enqueueCommand(.basicInfo, for: session, urgent: true)
                } else if !session.isDiscoveringGATT {
                    attachCachedCharacteristicsOrDiscover(for: p, session: session)
                }
                continue
            }

            anyNotYetConnected = true
            // Promote background-demoted .connecting peripherals back to foreground priority safely.
            if isInForeground,
               let existingP = session.peripheral ?? peripheralsByID[uuid],
               existingP.state == .connecting,
               !session.awaitingCancelBeforeReconnect {
                let elapsed = session.connectInitiatedAt.map { Date().timeIntervalSince($0) } ?? 99
                let cooldownOK = Date().timeIntervalSince(session.lastForegroundPromoteAt) >= 15.0
                if (session.armedWhileBackground || elapsed > 6.0) && cooldownOK {
                    promoteStaleConnectingPeripheral(existingP, session: session, reason: "foreground promote")
                    continue
                }
            }

            let delay = Double(connectOrderIndex) * 0.12
            connectOrderIndex += 1
            if delay <= 0.01 {
                if !connectBoundDevice(id: uuid, reason: reason) {
                    missingImmediately = true
                }
            } else {
                if peripheralsByID[uuid] == nil && session.peripheral == nil {
                    missingImmediately = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.manualDisconnectIDs.contains(uuid) else { return }
                    _ = self.connectBoundDevice(id: uuid, reason: reason)
                }
            }
        }

        if isInForeground && (missingImmediately || anyNotYetConnected) {
            startAutoDiscoveryScanIfNeeded(
                reason: missingImmediately ? "cache-miss scan" : "foreground RF boost",
                force: true,
                targetedServicesOnly: !missingImmediately
            )
        }

        ensurePollingTimerRunning()
        refreshAggregateConnectionState()
    }

    func reconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.remove(uuid)
        if let session = sessions[uuid], let p = session.peripheral, p.state == .connecting || p.state == .connected {
            session.awaitingCancelBeforeReconnect = true
            centralManager.cancelPeripheralConnection(p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, session.awaitingCancelBeforeReconnect else { return }
                session.awaitingCancelBeforeReconnect = false
                if !self.connectBoundDevice(id: uuid, reason: "manual reconnect") && self.isInForeground {
                    self.startAutoDiscoveryScanIfNeeded(reason: "manual reconnect scan", force: true)
                }
            }
            return
        }
        if !connectBoundDevice(id: uuid, reason: "manual reconnect") && isInForeground {
            startAutoDiscoveryScanIfNeeded(reason: "manual reconnect scan", force: true)
        }
    }

    func disconnectDevice(idString: String) {
        guard let uuid = UUID(uuidString: idString) else { return }
        manualDisconnectIDs.insert(uuid)
        if let session = sessions[uuid] {
            session.pendingReconnectWork?.cancel()
            session.pendingReconnectWork = nil
            session.gracePeriodWork?.cancel()
            session.gracePeriodWork = nil
            if let p = session.peripheral {
                centralManager.cancelPeripheralConnection(p)
            }
            session.resetLinkState()
            session.rawState = .disconnected
            session.displayState = .disconnected
            packConnectionStates[idString] = .disconnected
            packRSSIs.removeValue(forKey: idString)
            markPackConnectionInMultiState(idString: idString, isConnected: false)
        }
        log("Manually disconnected battery: \(idString)")
        refreshAggregateConnectionState()
        checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: true)
    }

    func disconnectAll() {
        for bound in settings.boundDevices {
            disconnectDevice(idString: bound.id)
        }
        stopAutoDiscoveryScan()
        stopPolling()
    }

    func requestImmediateSync() {
        guard centralManager.state == .poweredOn else {
            shouldAutoConnectWhenPoweredOn = true
            return
        }

        var anyOffline = false
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  let session = sessions[uuid] else {
                anyOffline = true
                continue
            }
            if session.peripheral?.state == .connected && session.writeCharacteristic != nil {
                enqueueCommand(.basicInfo, for: session, urgent: true)
                enqueueCommand(.cellVoltages, for: session, urgent: false)
            } else {
                anyOffline = true
            }
        }

        if anyOffline {
            connectAllBoundDevices(reason: "immediate sync")
        }
    }

    func updateSettings(displayName: String) {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.displayName = trimmed.isEmpty ? "" : trimmed
        SharedBatteryStore.shared.saveSettings(settings)
        forceReloadWidgets(reason: "settings update")
        log("Saved settings and triggered widget reload")
    }

    func startLiveActivityManually() {
        let anyOnline = settings.boundDevices.contains { packConnectionStates[$0.id] == .connected }
        liveActivity.sync(
            multiState: multiState,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: anyOnline,
            isInForeground: true,
            forceStart: true
        )
    }

    func stopLiveActivityManually() {
        liveActivity.stopAll(reason: "stopped manually by user")
    }

    func forceReconnectAllForDebug() {
        traceStore.record(.ble, level: .warn, "Debug action: resetting connections and protocol locks for all packs")
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id) else { continue }
            if let session = sessions[uuid] {
                session.protocolLocked = false
                session.probeStep = 0
                if let p = session.peripheral, p.state != .disconnected {
                    centralManager.cancelPeripheralConnection(p)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.connectAllBoundDevices(reason: "debug force reconnect")
        }
    }

    func applyDemoSnapshot(soc: Int = 86, charging: Bool = false) {
        let single = BatterySnapshot.demoSample(soc: soc, charging: charging)
        let record = BatteryPackRecord(
            id: "demo-pack-1",
            displayName: "Pack 1 (Demo)",
            snapshot: single,
            isConnected: true
        )
        let state = MultiBatteryState(packs: [record], updatedAt: Date())
        self.multiState = state
        SharedBatteryStore.shared.saveMultiState(state)
        forceReloadWidgets(reason: "single demo snapshot")
        liveActivity.sync(
            multiState: state,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: true,
            isInForeground: isInForeground
        )
        log("Loaded single-pack demo snapshot (SOC=\(soc)%, charging=\(charging))")
    }

    func applyDemoDualSnapshot(soc1: Int = 88, soc2: Int = 84, charging: Bool = false) {
        let state = MultiBatteryState.demoDualSample(soc1: soc1, soc2: soc2, charging: charging)
        self.multiState = state
        SharedBatteryStore.shared.saveMultiState(state)
        forceReloadWidgets(reason: "dual demo snapshot")
        liveActivity.sync(
            multiState: state,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: true,
            isInForeground: isInForeground
        )
        log("Loaded dual-pack demo snapshot (\(soc1)% + \(soc2)% -> \(state.mergedSnapshot?.soc ?? 0)%)")
    }

    func handleScenePhaseChange(isActive: Bool) {
        guard isInForeground != isActive else { return }
        isInForeground = isActive
        traceStore.record(.lifecycle, level: .info, "App transitioned to \(isActive ? "foreground" : "background")")
        let anyOnline = settings.boundDevices.contains { bound in
            guard let u = UUID(uuidString: bound.id) else { return false }
            return sessions[u]?.rawState == .connected
        }
        if isActive {
            endBackgroundExecutionIfNeeded()
            connectAllBoundDevices(reason: "foreground resume")
            ensurePollingTimerRunning()
            alertManager.clearBackgroundConnectNotification(resetLatch: true)
            liveActivity.handleReturnToForeground(
                multiState: multiState,
                displayName: settings.localizedDisplayName,
                isAnyPackConnected: anyOnline
            )
        } else {
            assistScanDelayWork?.cancel()
            assistScanDelayWork = nil
            stopAutoDiscoveryScan()
            if anyOnline {
                rideTelemetry.setConnectedBackgroundKeepAlive(enabled: true)
            } else {
                rideTelemetry.stopAllLocationUpdatesForDisconnect(reason: "backgrounded while offline")
            }
            if let current = multiState {
                SharedBatteryStore.shared.saveMultiState(current)
                forceReloadWidgets(reason: "background entry")
                liveActivity.sync(
                    multiState: current,
                    displayName: settings.localizedDisplayName,
                    isAnyPackConnected: anyOnline,
                    isInForeground: false
                )
            }
            armPendingConnectionsForOfflineBoundDevices()
            restartPollingForBackground()
            scheduleBackgroundRefresh()
        }
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundRefreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log("Background refresh schedule note: \(error.localizedDescription)")
        }
    }

    func clearDebugLogs() {
        debugLogs.removeAll()
    }

    // MARK: - Read-Only BMS Configuration Probe (Zero EEPROM Writes)

    func probeBMSConfiguration(packID: String) {
        guard let uuid = UUID(uuidString: packID),
              let session = sessions[uuid] else {
            return
        }
        let label = boundDevice(for: uuid)?.displayLabel ?? session.displayName

        guard let peripheral = session.peripheral,
              peripheral.state == .connected,
              session.writeCharacteristic != nil else {
            var offline = BMSConfigProbeResult(packID: packID, packName: label, protocolType: session.activeProtocol)
            offline.isProbing = false
            offline.errorMessage = L("Battery is not connected. Move closer and try again.")
            bmsConfigProbes[packID] = offline
            return
        }

        guard session.activeProtocol == .jbd else {
            var unsupported = BMSConfigProbeResult(packID: packID, packName: label, protocolType: session.activeProtocol)
            unsupported.isProbing = false
            unsupported.errorMessage = L("Read-only EEPROM inspection is currently supported for JBD BMS packs.")
            bmsConfigProbes[packID] = unsupported
            return
        }

        // Cancel any previous probe cleanly and pause normal polling for this pack while probing.
        session.activeConfigProbe?.stepTimeoutWork?.cancel()
        session.commandTimeoutWork?.cancel()
        session.commandTimeoutWork = nil
        session.interCommandDelayWork?.cancel()
        session.interCommandDelayWork = nil
        session.inFlightCommand = nil
        session.commandQueue.removeAll()
        session.jbdAssembler.reset()

        var initial = BMSConfigProbeResult(packID: packID, packName: label, protocolType: session.activeProtocol)
        initial.isProbing = true
        initial.probedAt = Date()
        bmsConfigProbes[packID] = initial

        let steps: [BatterySession.ConfigProbeStep] = [
            .read(0x05, "Hardware Version"),
            .enterFactory,
            .read(0x10, "Design Capacity"),
            .read(0x11, "Cycle Capacity"),
            .read(0x12, "Full Cell Voltage"),
            .read(0x13, "Cutoff Cell Voltage"),
            .read(0x20, "Pack OV"),
            .read(0x22, "Pack UV"),
            .read(0x24, "Cell OV"),
            .read(0x26, "Cell UV"),
            .read(0x28, "Charge OC"),
            .read(0x29, "Discharge OC"),
            .read(0x2A, "Balance Start"),
            .read(0x2B, "Balance Window"),
            .read(0x2D, "Function Config"),
            .read(0x2F, "Cell Count"),
            .exitFactoryNoSave
        ]

        let ctx = BatterySession.ConfigProbeContext(steps: steps, result: initial)
        session.activeConfigProbe = ctx
        traceStore.record(.proto, level: .info, "[\(label)] Starting read-only JBD BMS configuration probe (\(steps.count) steps, zero EEPROM writes)")
        advanceConfigProbe(for: session)
    }

    private func advanceConfigProbe(for session: BatterySession) {
        guard let ctx = session.activeConfigProbe,
              let peripheral = session.peripheral,
              peripheral.state == .connected,
              let writeChar = session.writeCharacteristic else {
            finishConfigProbe(for: session, error: L("Bluetooth link disconnected during probe."))
            return
        }

        ctx.stepTimeoutWork?.cancel()
        ctx.stepTimeoutWork = nil

        guard !ctx.remainingSteps.isEmpty else {
            finishConfigProbe(for: session, error: nil)
            return
        }

        let step = ctx.remainingSteps.removeFirst()
        ctx.currentStep = step

        let packet: Data
        let timeoutSec: TimeInterval
        switch step {
        case .read(let reg, _):
            packet = JBDProtocol.buildRawReadCommand(register: reg)
            timeoutSec = 1.6
        case .enterFactory:
            ctx.didSendFactoryEnter = true
            packet = JBDProtocol.buildFactoryModeEnter()
            timeoutSec = 1.4
        case .exitFactoryNoSave:
            guard ctx.didSendFactoryEnter else {
                advanceConfigProbe(for: session)
                return
            }
            ctx.didSendFactoryEnter = false
            packet = JBDProtocol.buildFactoryModeExitNoSave()
            timeoutSec = 0.6
        }

        let writeType = resolvedWriteType(for: writeChar, session: session)
        peripheral.writeValue(packet, for: writeChar, type: writeType)
        traceStore.record(.proto, level: .debug, "[\(session.displayName)] PROBE TX: \(JBDProtocol.hexString(from: packet))")

        let work = DispatchWorkItem { [weak self] in
            self?.handleConfigProbeTimeout(for: session)
        }
        ctx.stepTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: work)
    }

    private func handleConfigProbeTimeout(for session: BatterySession) {
        guard let ctx = session.activeConfigProbe, let step = ctx.currentStep else { return }

        switch step {
        case .enterFactory:
            ctx.result.factoryUnlockAccepted = false
            traceStore.record(.proto, level: .warn, "[\(session.displayName)] PROBE 0x00 factory unlock timed out; attempting direct read")
        case .exitFactoryNoSave:
            finishConfigProbe(for: session, error: nil)
            return
        case .read(let reg, let name):
            ctx.result.entries.append(
                BMSRegisterProbeEntry(register: reg, name: name, status: nil, payloadHex: "", decodedValue: "timeout")
            )
            traceStore.record(.proto, level: .warn, "[\(session.displayName)] PROBE \(String(format: "0x%02X", reg)) (\(name)) timed out")
            if reg >= 0x10 {
                ctx.consecutiveEEPROMFailures += 1
            }
            bmsConfigProbes[session.id.uuidString] = ctx.result
            if ctx.consecutiveEEPROMFailures >= 4 && ctx.result.eepromReadableCount == 0 {
                // Fast-abort remaining EEPROM registers if firmware ignores/locks them, while still exiting factory session safely.
                ctx.remainingSteps.removeAll(where: {
                    if case .exitFactoryNoSave = $0 { return false }
                    return true
                })
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.advanceConfigProbe(for: session)
        }
    }

    private func handleConfigProbeFrame(_ frame: JBDProtocol.Frame, for session: BatterySession) -> Bool {
        guard let ctx = session.activeConfigProbe, let step = ctx.currentStep else { return false }
        guard frame.command == step.expectedCommand else { return false }

        ctx.stepTimeoutWork?.cancel()
        ctx.stepTimeoutWork = nil

        let hex = JBDProtocol.hexString(from: frame.payload)

        switch step {
        case .enterFactory:
            let accepted = (frame.status == 0x00)
            ctx.result.factoryUnlockAccepted = accepted
            traceStore.record(.proto, level: .info, "[\(session.displayName)] PROBE 0x00 factory unlock status=0x\(String(format: "%02X", frame.status)) (\(accepted ? "accepted" : "rejected"))")

        case .exitFactoryNoSave:
            traceStore.record(.proto, level: .info, "[\(session.displayName)] PROBE 0x01 factory exit (no-save) status=0x\(String(format: "%02X", frame.status))")
            finishConfigProbe(for: session, error: nil)
            return true

        case .read(let reg, let name):
            let decoded = decodeProbeRegister(reg: reg, status: frame.status, payload: frame.payload, into: &ctx.result)
            ctx.result.entries.append(
                BMSRegisterProbeEntry(register: reg, name: name, status: frame.status, payloadHex: hex, decodedValue: decoded)
            )
            traceStore.record(.proto, level: .info, "[\(session.displayName)] PROBE \(String(format: "0x%02X", reg)) (\(name)): status=0x\(String(format: "%02X", frame.status)) val=\(decoded) hex=\(hex)")
            if reg >= 0x10 {
                if frame.status == 0x00 {
                    ctx.consecutiveEEPROMFailures = 0
                } else {
                    ctx.consecutiveEEPROMFailures += 1
                    if ctx.consecutiveEEPROMFailures >= 4 && ctx.result.eepromReadableCount == 0 {
                        ctx.remainingSteps.removeAll(where: {
                            if case .exitFactoryNoSave = $0 { return false }
                            return true
                        })
                    }
                }
            }
            bmsConfigProbes[session.id.uuidString] = ctx.result
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.advanceConfigProbe(for: session)
        }
        return true
    }

    private func decodeProbeRegister(reg: UInt8, status: UInt8, payload: Data, into result: inout BMSConfigProbeResult) -> String {
        guard status == 0x00 else {
            return "status=0x\(String(format: "%02X", status))"
        }
        if reg == 0x05 {
            let text = String(bytes: payload.filter { $0 >= 0x20 && $0 <= 0x7E }, encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            result.hardwareVersion = text.isEmpty ? JBDProtocol.hexString(from: payload) : text
            return result.hardwareVersion ?? ""
        }
        guard payload.count >= 2 else {
            return JBDProtocol.hexString(from: payload)
        }
        let u16 = JBDProtocol.readUInt16(payload, at: 0)
        let i16 = Int16(bitPattern: u16)
        switch reg {
        case 0x10:
            let ah = Double(u16) / 100.0
            result.designCapacityAh = ah
            return String(format: "%.2f Ah", ah)
        case 0x11:
            let ah = Double(u16) / 100.0
            result.cycleCapacityAh = ah
            return String(format: "%.2f Ah", ah)
        case 0x12:
            let v = Double(u16) / 1000.0
            result.fullCellVoltageV = v
            return String(format: "%.3f V", v)
        case 0x13:
            let v = Double(u16) / 1000.0
            result.cutoffCellVoltageV = v
            return String(format: "%.3f V", v)
        case 0x20:
            let v = Double(u16) / 100.0
            result.packOvervoltageV = v
            return String(format: "%.2f V", v)
        case 0x22:
            let v = Double(u16) / 100.0
            result.packUndervoltageV = v
            return String(format: "%.2f V", v)
        case 0x24:
            let v = Double(u16) / 1000.0
            result.cellOvervoltageV = v
            return String(format: "%.3f V", v)
        case 0x26:
            let v = Double(u16) / 1000.0
            result.cellUndervoltageV = v
            return String(format: "%.3f V", v)
        case 0x28:
            let a = abs(Double(i16)) / 100.0
            result.chargeOvercurrentA = a
            return String(format: "%.1f A", a)
        case 0x29:
            let a = abs(Double(i16)) / 100.0
            result.dischargeOvercurrentA = a
            return String(format: "%.1f A", a)
        case 0x2A:
            result.balanceStartMv = Int(u16)
            return "\(u16) mV"
        case 0x2B:
            result.balancePrecisionMv = Int(u16)
            return "\(u16) mV"
        case 0x2D:
            result.functionConfigMask = u16
            return String(format: "0x%04X", u16)
        case 0x2F:
            result.configuredCellCount = Int(u16)
            return "\(u16)S"
        default:
            return String(format: "0x%04X (%u)", u16, u16)
        }
    }

    private func finishConfigProbe(for session: BatterySession, error: String?) {
        guard let ctx = session.activeConfigProbe else { return }
        ctx.stepTimeoutWork?.cancel()
        ctx.stepTimeoutWork = nil

        if ctx.didSendFactoryEnter,
           let peripheral = session.peripheral,
           peripheral.state == .connected,
           let writeChar = session.writeCharacteristic {
            ctx.didSendFactoryEnter = false
            let exitPkt = JBDProtocol.buildFactoryModeExitNoSave()
            peripheral.writeValue(exitPkt, for: writeChar, type: resolvedWriteType(for: writeChar, session: session))
        }

        ctx.result.isProbing = false
        ctx.result.probedAt = Date()
        ctx.result.errorMessage = error
        let finalResult = ctx.result
        session.activeConfigProbe = nil
        bmsConfigProbes[session.id.uuidString] = finalResult

        traceStore.record(.proto, level: .info, "[\(session.displayName)] Read-only config probe finished: hw=\(finalResult.hardwareVersion ?? "n/a"), eepromOK=\(finalResult.eepromReadableCount)")

        if session.peripheral?.state == .connected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.enqueueCommand(.basicInfo, for: session, urgent: true)
            }
        }
    }

    // MARK: - CoreBluetooth Options & Background Protection

    private func autoReconnectConnectOptions() -> [String: Any] {
        var options: [String: Any] = [
            CBConnectPeripheralOptionNotifyOnConnectionKey: false,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: false
        ]
        if #available(iOS 17.0, *) {
            options[CBConnectPeripheralOptionEnableAutoReconnect] = true
        }
        return options
    }

    private func extendBackgroundExecution(reason: String, duration: TimeInterval = 18.0) {
        guard !isInForeground else { return }
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "VoltPackBLESync") { [weak self] in
                self?.endBackgroundExecutionIfNeeded()
            }
            backgroundTaskDeadline = .distantPast
            log("Started background task window (\(reason))")
        }
        let requestedDeadline = Date().addingTimeInterval(duration)
        guard requestedDeadline > backgroundTaskDeadline else { return }
        backgroundTaskDeadline = requestedDeadline
        backgroundTaskEndWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.endBackgroundExecutionIfNeeded()
        }
        backgroundTaskEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func endBackgroundExecutionIfNeeded() {
        backgroundTaskEndWork?.cancel()
        backgroundTaskEndWork = nil
        backgroundTaskDeadline = .distantPast
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    // MARK: - Seamless State Management

    private func markSessionConnected(_ session: BatterySession) {
        session.gracePeriodWork?.cancel()
        session.gracePeriodWork = nil
        session.pendingReconnectWork?.cancel()
        session.pendingReconnectWork = nil
        session.rawState = .connected
        session.displayState = .connected
        session.reconnectAttempt = 0
        session.consecutiveTimeouts = 0
        packConnectionStates[session.id.uuidString] = .connected
        markPackConnectionInMultiState(idString: session.id.uuidString, isConnected: true)
        refreshAggregateConnectionState()
    }

    private func enterSeamlessReconnectGrace(for session: BatterySession, targetDisplayState: PackConnectionState) {
        session.rawState = targetDisplayState

        let wasConnected = (session.displayState == .connected)
        if wasConnected {
            session.gracePeriodWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, session.rawState != .connected else { return }
                session.displayState = session.rawState
                self.packConnectionStates[session.id.uuidString] = session.displayState
                self.markPackConnectionInMultiState(idString: session.id.uuidString, isConnected: false)
                self.refreshAggregateConnectionState()
            }
            session.gracePeriodWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seamlessGracePeriod, execute: work)
        } else {
            session.displayState = targetDisplayState
            packConnectionStates[session.id.uuidString] = targetDisplayState
            refreshAggregateConnectionState()
        }
    }

    // MARK: - Connection & Fast Discovery Engine

    private func ensureSession(for id: UUID, displayName: String) -> BatterySession {
        if let existing = sessions[id] {
            existing.displayName = displayName
            return existing
        }
        let created = BatterySession(
            id: id,
            displayName: displayName,
            preferredProtocol: boundDevice(for: id)?.preferredProtocol
        )
        sessions[id] = created
        return created
    }

    @discardableResult
    private func connectBoundDevice(id: UUID, reason: String) -> Bool {
        guard centralManager.state == .poweredOn else { return false }
        let label = boundDevice(for: id)?.displayLabel ?? "Battery Pack"
        let session = ensureSession(for: id, displayName: label)

        let peripheral: CBPeripheral? =
            session.peripheral
            ?? peripheralsByID[id]
            ?? centralManager.retrievePeripherals(withIdentifiers: [id]).first

        guard let target = peripheral else {
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
            log("[\(label)] \(reason): peripheral cache miss, starting discovery scan")
            return false
        }

        peripheralsByID[id] = target
        initiateConnect(peripheral: target, session: session, isReconnect: session.reconnectAttempt > 0)
        return true
    }

    private func initiateConnect(peripheral: CBPeripheral, session: BatterySession, isReconnect: Bool) {
        session.pendingReconnectWork?.cancel()
        session.pendingReconnectWork = nil
        session.peripheral = peripheral
        peripheral.delegate = self

        if peripheral.state == .connected {
            markSessionConnected(session)
            liveActivity.cancelDisconnectAutoEnd()
            alertManager.cancelScheduledBackgroundConnectClear()
            cancelScheduledDisconnectLocationStop()
            rideTelemetry.setConnectedBackgroundKeepAlive(enabled: true)
            if session.writeCharacteristic != nil && session.notifyCharacteristic != nil {
                enqueueCommand(.basicInfo, for: session, urgent: true)
            } else if !session.isDiscoveringGATT {
                attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
            }
            return
        }

        if peripheral.state == .connecting {
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
            return
        }

        session.connectInitiatedAt = Date()
        session.armedWhileBackground = !isInForeground
        enterSeamlessReconnectGrace(for: session, targetDisplayState: isReconnect ? .reconnecting : .connecting)
        centralManager.connect(peripheral, options: autoReconnectConnectOptions())
        log("[\(session.displayName)] Armed \(isReconnect ? "auto-reconnect" : "fast connect")")
    }

    private func promoteStaleConnectingPeripheral(_ peripheral: CBPeripheral, session: BatterySession, reason: String) {
        guard !session.awaitingCancelBeforeReconnect else { return }
        session.lastForegroundPromoteAt = Date()
        session.awaitingCancelBeforeReconnect = true
        session.armedWhileBackground = false
        log("[\(session.displayName)] \(reason): resetting stale pending connect to foreground priority")
        centralManager.cancelPeripheralConnection(peripheral)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, session.awaitingCancelBeforeReconnect else { return }
            session.awaitingCancelBeforeReconnect = false
            if !self.manualDisconnectIDs.contains(session.id) {
                self.initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            }
        }
    }

    private func armPendingConnectionsForOfflineBoundDevices() {
        guard centralManager.state == .poweredOn else { return }
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)
            if let p = session.peripheral ?? peripheralsByID[uuid] ?? centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                if p.state == .disconnected {
                    initiateConnect(peripheral: p, session: session, isReconnect: true)
                }
            }
        }
    }

    private func scheduleReconnect(for session: BatterySession, delay: TimeInterval) {
        guard isDeviceBound(session.id), !manualDisconnectIDs.contains(session.id) else { return }
        session.pendingReconnectWork?.cancel()
        enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)

        if delay <= 0.05 {
            if centralManager.state == .poweredOn,
               let p = session.peripheral ?? peripheralsByID[session.id] ?? centralManager.retrievePeripherals(withIdentifiers: [session.id]).first {
                initiateConnect(peripheral: p, session: session, isReconnect: true)
            } else if isInForeground {
                startAutoDiscoveryScanIfNeeded(reason: "reconnect cache miss", force: true)
            }
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.centralManager.state == .poweredOn,
                  self.isDeviceBound(session.id),
                  !self.manualDisconnectIDs.contains(session.id) else { return }

            if let p = session.peripheral ?? self.peripheralsByID[session.id] ?? self.centralManager.retrievePeripherals(withIdentifiers: [session.id]).first {
                self.initiateConnect(peripheral: p, session: session, isReconnect: true)
            } else if self.isInForeground {
                self.startAutoDiscoveryScanIfNeeded(reason: "delayed reconnect cache miss", force: true)
            }
        }
        session.pendingReconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleForegroundAssistScan() {
        guard isInForeground else { return }
        assistScanDelayWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isInForeground else { return }
            let hasUnarmedOffline = self.settings.boundDevices.contains { bound in
                guard let uuid = UUID(uuidString: bound.id),
                      !self.manualDisconnectIDs.contains(uuid) else { return false }
                let session = self.sessions[uuid]
                let state = session?.peripheral?.state
                return state != .connected && state != .connecting
            }
            if hasUnarmedOffline {
                self.startAutoDiscoveryScanIfNeeded(reason: "offline pack assist", force: false)
            }
        }
        assistScanDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: work)
    }

    private func startAutoDiscoveryScanIfNeeded(reason: String, force: Bool, targetedServicesOnly: Bool = true) {
        guard centralManager.state == .poweredOn,
              isInForeground,
              !isUserScanning,
              !isAutoDiscoveryScanning else { return }
        if !force && Date().timeIntervalSince(lastAutoDiscoveryScanAt) < 18.0 { return }

        lastAutoDiscoveryScanAt = Date()
        isAutoDiscoveryScanning = true
        let serviceFilter: [CBUUID]? = targetedServicesOnly
            ? JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
            : nil
        centralManager.scanForPeripherals(
            withServices: serviceFilter,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("Started short assist scan (\(reason))")

        autoScanStopWork?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            self?.stopAutoDiscoveryScan()
        }
        autoScanStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: stopWork)
    }

    private func stopAutoDiscoveryScan() {
        autoScanStopWork?.cancel()
        autoScanStopWork = nil
        guard isAutoDiscoveryScanning else { return }
        isAutoDiscoveryScanning = false
        if !isUserScanning && centralManager.isScanning {
            centralManager.stopScan()
        }
    }

    // MARK: - GATT Caching & Targeted Discovery

    private func handleConnectedPeripheral(_ peripheral: CBPeripheral, session: BatterySession) {
        session.peripheral = peripheral
        peripheral.delegate = self
        session.lastConnectedAt = Date()
        session.lastRxAt = nil
        session.resetLinkState()
        markSessionConnected(session)
        liveActivity.cancelDisconnectAutoEnd()
        alertManager.cancelScheduledBackgroundConnectClear()
        cancelScheduledDisconnectLocationStop()
        rideTelemetry.setConnectedBackgroundKeepAlive(enabled: true)

        if alertManager.authorizationStatus == .notDetermined {
            alertManager.requestPermissionIfNeeded()
        }

        let allConnected = settings.boundDevices.allSatisfy { bound in
            guard let uuid = UUID(uuidString: bound.id) else { return true }
            return sessions[uuid]?.rawState == .connected
        }
        if allConnected {
            assistScanDelayWork?.cancel()
            assistScanDelayWork = nil
            stopAutoDiscoveryScan()
        } else {
            armPendingConnectionsForOfflineBoundDevices()
            if isInForeground {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                    self?.promoteLaggingSecondPackIfNeeded()
                }
            }
        }

        if isInForeground {
            peripheral.readRSSI()
            session.lastRSSIReadAt = Date()
        } else {
            extendBackgroundExecution(reason: "background BLE sync")
        }

        attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
    }

    private func promoteLaggingSecondPackIfNeeded() {
        guard centralManager.state == .poweredOn, isInForeground else { return }
        let now = Date()
        var promotedAny = false
        for bound in settings.boundDevices {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)
            guard session.rawState != .connected, !session.awaitingCancelBeforeReconnect else { continue }
            guard now.timeIntervalSince(session.lastForegroundPromoteAt) >= 15.0 else { continue }
            if let p = session.peripheral ?? peripheralsByID[uuid] ?? centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                peripheralsByID[uuid] = p
                if p.state == .connecting,
                   let initAt = session.connectInitiatedAt,
                   now.timeIntervalSince(initAt) >= 4.0 {
                    promoteStaleConnectingPeripheral(p, session: session, reason: "second-pack boost")
                    promotedAny = true
                } else if p.state == .disconnected {
                    initiateConnect(peripheral: p, session: session, isReconnect: true)
                    promotedAny = true
                }
            }
        }
        if promotedAny {
            startAutoDiscoveryScanIfNeeded(reason: "second-pack assist", force: true, targetedServicesOnly: true)
        }
    }

    private func attachCachedCharacteristicsOrDiscover(for peripheral: CBPeripheral, session: BatterySession) {
        guard !session.isDiscoveringGATT else { return }

        if let cachedServices = peripheral.services, !cachedServices.isEmpty {
            if let matched = findBestCharacteristicPair(in: cachedServices) {
                session.activeServiceUUID = matched.service.uuid.uuidString
                session.notifyCharacteristic = matched.notify
                session.writeCharacteristic = matched.write
                log("[\(session.displayName)] GATT cache hit (\(matched.service.uuid.uuidString))")
                activateNotificationAndStartSync(peripheral: peripheral, session: session)
                return
            }
        }

        var targetUUIDs: [CBUUID] = []
        if let savedService = boundDevice(for: session.id)?.preferredServiceUUID, !savedService.isEmpty {
            targetUUIDs = [CBUUID(string: savedService)]
        } else {
            targetUUIDs = JBDProtocol.fallbackServiceUUIDs.map { CBUUID(string: $0) }
        }

        session.isDiscoveringGATT = true
        session.fallbackFullServiceScanTried = false
        log("[\(session.displayName)] Connected; discovering BMS GATT service...")
        peripheral.discoverServices(targetUUIDs)
    }

    private func findBestCharacteristicPair(in services: [CBService]) -> (service: CBService, notify: CBCharacteristic, write: CBCharacteristic)? {
        let ordered = prioritizeServices(services)
        for service in ordered {
            guard let chars = service.characteristics, !chars.isEmpty else { continue }
            if let pair = extractPairedCharacteristics(from: chars) {
                return (service, pair.notify, pair.write)
            }
        }
        return nil
    }

    private func prioritizeServices(_ services: [CBService]) -> [CBService] {
        func score(_ svc: CBService) -> Int {
            let u = svc.uuid.uuidString.uppercased()
            if u.contains(JBDProtocol.primaryServiceUUID) { return 0 }
            if u.contains("6E400001") { return 1 }
            if u.contains("FFE0") { return 2 }
            if u.contains("FFF0") { return 3 }
            if ignoredStandardServiceUUIDs.contains(u) { return 99 }
            return 10
        }
        return services.sorted { score($0) < score($1) }
    }

    private func extractPairedCharacteristics(from chars: [CBCharacteristic]) -> (notify: CBCharacteristic, write: CBCharacteristic)? {
        var notifyChar: CBCharacteristic?
        var writeChar: CBCharacteristic?

        for char in chars {
            let uuid = char.uuid.uuidString.uppercased()
            if uuid.contains(JBDProtocol.notifyCharacteristicUUID) || uuid.contains("6E400003") {
                notifyChar = char
            } else if notifyChar == nil && (char.properties.contains(.notify) || char.properties.contains(.indicate)) {
                notifyChar = char
            }

            if uuid.contains(JBDProtocol.writeCharacteristicUUID) || uuid.contains("6E400002") {
                writeChar = char
            } else if writeChar == nil && (char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write)) {
                writeChar = char
            }
        }

        if let n = notifyChar, let w = writeChar {
            return (n, w)
        }
        return nil
    }

    private func savePreferredServiceUUID(_ uuidString: String, for deviceID: UUID) {
        let idStr = deviceID.uuidString
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idStr }) else { return }
        if settings.boundDevices[idx].preferredServiceUUID != uuidString {
            settings.boundDevices[idx].preferredServiceUUID = uuidString
            SharedBatteryStore.shared.saveSettings(settings)
        }
    }

    private func savePreferredProtocol(_ proto: BMSProtocolType, for deviceID: UUID) {
        let idStr = deviceID.uuidString
        guard let idx = settings.boundDevices.firstIndex(where: { $0.id == idStr }) else { return }
        if settings.boundDevices[idx].preferredProtocol != proto {
            settings.boundDevices[idx].preferredProtocol = proto
            SharedBatteryStore.shared.saveSettings(settings)
        }
    }

    private func activateNotificationAndStartSync(peripheral: CBPeripheral, session: BatterySession) {
        guard let notifyChar = session.notifyCharacteristic,
              session.writeCharacteristic != nil else { return }

        session.isDiscoveringGATT = false

        if notifyChar.isNotifying {
            if !session.startupSyncScheduled {
                session.startupSyncScheduled = true
                enqueueCommand(.basicInfo, for: session, urgent: true)
                if isInForeground && session.protocolLocked {
                    enqueueCommand(.cellVoltages, for: session, urgent: false)
                }
                ensurePollingTimerRunning()
            }
            return
        }

        if !session.notifySubscriptionRequested {
            session.notifySubscriptionRequested = true
            peripheral.setNotifyValue(true, for: notifyChar)
            log("[\(session.displayName)] Subscribed to notify \(notifyChar.uuid.uuidString) (protocol=\(session.activeProtocol.rawValue))")
        }

        if !session.startupSyncScheduled {
            session.startupSyncScheduled = true
            session.startupFallbackWork?.cancel()
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, session.peripheral?.state == .connected else { return }
                self.enqueueCommand(.basicInfo, for: session, urgent: true)
                if self.isInForeground && session.protocolLocked {
                    self.enqueueCommand(.cellVoltages, for: session, urgent: false)
                }
                self.ensurePollingTimerRunning()
            }
            session.startupFallbackWork = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: fallback)
        }
    }

    // MARK: - Serialized Multi-Protocol Command Queue

    private func enqueueCommand(_ command: JBDProtocol.Command, for session: BatterySession, urgent: Bool) {
        guard session.activeConfigProbe == nil,
              session.peripheral?.state == .connected,
              session.writeCharacteristic != nil else { return }

        if session.inFlightCommand == command || session.commandQueue.contains(command) {
            return
        }

        if urgent {
            session.commandQueue.insert(command, at: 0)
        } else {
            session.commandQueue.append(command)
        }

        pumpCommandQueue(for: session)
    }

    private func pumpCommandQueue(for session: BatterySession) {
        guard session.inFlightCommand == nil,
              session.interCommandDelayWork == nil,
              !session.commandQueue.isEmpty,
              let peripheral = session.peripheral,
              peripheral.state == .connected,
              let writeChar = session.writeCharacteristic else { return }

        let command = session.commandQueue.removeFirst()
        session.inFlightCommand = command
        session.inFlightSentAt = Date()
        session.inFlightRetries = 0

        transmit(command, peripheral: peripheral, writeChar: writeChar, session: session)
    }

    private func buildPackets(for command: JBDProtocol.Command, protocolType: BMSProtocolType) -> [Data] {
        switch protocolType {
        case .jbd:
            return [JBDProtocol.buildReadCommand(command)]
        case .daly:
            if command == .basicInfo {
                return [DalyProtocol.buildReadCommand(.socVoltageCurrent)]
            } else {
                return [DalyProtocol.buildReadCommand(.mosAndCapacity)]
            }
        case .jk:
            return [JKProtocol.buildCellInfoCommand()]
        }
    }

    private func resolvedWriteType(for writeChar: CBCharacteristic, session: BatterySession) -> CBCharacteristicWriteType {
        let supportsWithout = writeChar.properties.contains(.writeWithoutResponse)
        let supportsWith = writeChar.properties.contains(.write)
        if session.preferWriteWithResponse && supportsWith {
            return .withResponse
        }
        if supportsWithout {
            return .withoutResponse
        }
        return .withResponse
    }

    private func transmit(_ command: JBDProtocol.Command, peripheral: CBPeripheral, writeChar: CBCharacteristic, session: BatterySession) {
        let packets = buildPackets(for: command, protocolType: session.activeProtocol)
        let writeType = resolvedWriteType(for: writeChar, session: session)
        for packet in packets {
            peripheral.writeValue(packet, for: writeChar, type: writeType)
            if traceStore.logRawHexFrames || !session.protocolLocked {
                traceStore.record(.proto, level: .debug, "[\(session.displayName)] TX(\(session.activeProtocol.rawValue),\(writeType == .withResponse ? "WR" : "WNR")): \(JBDProtocol.hexString(from: packet))")
            }
        }

        session.commandTimeoutWork?.cancel()
        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.handleCommandTimeout(command, for: session)
        }
        session.commandTimeoutWork = timeoutWork
        let rssi = packRSSIs[session.id.uuidString] ?? -60
        let effectiveTimeout: TimeInterval = (rssi < -85 || !isInForeground) ? 3.8 : commandTimeoutSeconds
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutWork)
    }

    private func handleCommandTimeout(_ command: JBDProtocol.Command, for session: BatterySession) {
        guard session.inFlightCommand == command,
              let peripheral = session.peripheral,
              peripheral.state == .connected else { return }

        session.jbdAssembler.reset()
        session.dalyAssembler.reset()
        session.jkAssembler.reset()
        session.consecutiveTimeouts += 1

        if !session.protocolLocked, let writeChar = session.writeCharacteristic {
            session.probeStep += 1
            let supportsBothWriteModes = writeChar.properties.contains(.write) && writeChar.properties.contains(.writeWithoutResponse)

            switch session.probeStep % 5 {
            case 1 where supportsBothWriteModes:
                session.activeProtocol = .jbd
                session.preferWriteWithResponse = !session.preferWriteWithResponse
                traceStore.record(.proto, level: .info, "[\(session.displayName)] Auto-probe: toggling JBD write mode to \(session.preferWriteWithResponse ? "withResponse" : "withoutResponse")")
            case 2:
                session.activeProtocol = .daly
                session.preferWriteWithResponse = false
                traceStore.record(.proto, level: .info, "[\(session.displayName)] Auto-probe: trying Daly BMS (0xA5 40 90)")
            case 3:
                session.activeProtocol = .jk
                session.preferWriteWithResponse = false
                traceStore.record(.proto, level: .info, "[\(session.displayName)] Auto-probe: trying JK-BMS (AA 55 90 EB)")
            case 4:
                session.activeProtocol = .daly
                session.preferWriteWithResponse = true
                traceStore.record(.proto, level: .info, "[\(session.displayName)] Auto-probe: trying Daly BMS (withResponse)")
            default:
                session.activeProtocol = .jbd
                session.preferWriteWithResponse = false
                traceStore.record(.proto, level: .info, "[\(session.displayName)] Auto-probe: falling back to JBD")
            }

            session.inFlightCommand = nil
            session.inFlightSentAt = nil
            session.inFlightRetries = 0
            enqueueCommand(.basicInfo, for: session, urgent: true)
            return
        }

        if session.inFlightRetries < 1, let writeChar = session.writeCharacteristic {
            session.inFlightRetries += 1
            log("[\(session.displayName)] Command 0x\(String(format: "%02X", command.rawValue)) timed out; retrying...")
            transmit(command, peripheral: peripheral, writeChar: writeChar, session: session)
            return
        }

        session.inFlightCommand = nil
        session.inFlightSentAt = nil
        session.inFlightRetries = 0

        if session.consecutiveTimeouts == 3, let notifyChar = session.notifyCharacteristic {
            log("[\(session.displayName)] 3 consecutive timeouts; re-subscribing to notify channel")
            peripheral.setNotifyValue(false, for: notifyChar)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if peripheral.state == .connected {
                    peripheral.setNotifyValue(true, for: notifyChar)
                }
            }
        } else if session.consecutiveTimeouts >= 6 {
            log("[\(session.displayName)] Link stalled (6 timeouts); resetting BLE connection")
            session.consecutiveTimeouts = 0
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }

        scheduleNextQueuePump(for: session)
    }

    private func completeInFlightCommand(for session: BatterySession) {
        session.consecutiveTimeouts = 0
        session.commandTimeoutWork?.cancel()
        session.commandTimeoutWork = nil
        session.inFlightCommand = nil
        session.inFlightSentAt = nil
        session.inFlightRetries = 0
        scheduleNextQueuePump(for: session)
    }

    private func scheduleNextQueuePump(for session: BatterySession) {
        guard !session.commandQueue.isEmpty else { return }
        session.interCommandDelayWork?.cancel()
        let delayWork = DispatchWorkItem { [weak self] in
            session.interCommandDelayWork = nil
            self?.pumpCommandQueue(for: session)
        }
        session.interCommandDelayWork = delayWork
        DispatchQueue.main.asyncAfter(deadline: .now() + interCommandGapSeconds, execute: delayWork)
    }

    // MARK: - Polling & Keep-Alive

    private func ensurePollingTimerRunning() {
        if isInForeground {
            startForegroundPolling()
        } else {
            restartPollingForBackground()
        }
    }

    private func startForegroundPolling() {
        let desiredInterval: TimeInterval = isHighRateSamplingNeeded ? 1.0 : 2.5
        currentForegroundPollInterval = desiredInterval
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: desiredInterval, repeats: true) { [weak self] _ in
            self?.performPollingTick(isBackground: false)
        }
    }

    private var isHighRateSamplingNeeded: Bool {
        if traceStore.forceHighRateSampling { return true }
        if rideTelemetry.isActivelyRiding { return true }
        let totalI = abs(multiState?.mergedSnapshot?.current ?? 0)
        return totalI >= 0.5
    }

    private func adjustForegroundPollingRateIfNeeded() {
        guard isInForeground, pollTimer != nil else { return }
        let desired: TimeInterval = isHighRateSamplingNeeded ? 1.0 : 2.5
        if abs(desired - currentForegroundPollInterval) > 0.1 {
            log("Sampling rate switched to \(desired == 1.0 ? "1Hz active" : "0.4Hz idle")")
            startForegroundPolling()
        }
    }

    private func restartPollingForBackground() {
        pollTimer?.invalidate()
        guard !settings.boundDevices.isEmpty else { return }
        let interval: TimeInterval = isHighRateSamplingNeeded ? 5.0 : 10.0
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.performPollingTick(isBackground: true)
        }
    }

    private func handleBackgroundLocationHeartbeat() {
        guard !isActuallyInForeground, centralManager.state == .poweredOn else { return }
        let anyConnected = settings.boundDevices.contains { bound in
            guard let u = UUID(uuidString: bound.id) else { return false }
            return sessions[u]?.rawState == .connected
        }
        guard anyConnected else { return }
        let minGap: TimeInterval = isHighRateSamplingNeeded ? 4.5 : 9.5
        let now = Date()
        guard now.timeIntervalSince(lastBackgroundHeartbeatPollAt) >= minGap else { return }
        lastBackgroundHeartbeatPollAt = now
        performPollingTick(isBackground: true)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func performPollingTick(isBackground: Bool) {
        guard centralManager.state == .poweredOn else { return }
        let now = Date()

        for (packIndex, bound) in settings.boundDevices.enumerated() {
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { continue }
            let session = ensureSession(for: uuid, displayName: bound.displayLabel)

            guard let peripheral = session.peripheral ?? peripheralsByID[uuid] else {
                continue
            }

            if peripheral.state == .connected {
                if session.writeCharacteristic == nil {
                    if !session.isDiscoveringGATT {
                        attachCachedCharacteristicsOrDiscover(for: peripheral, session: session)
                    }
                    continue
                }

                if !isBackground && session.protocolLocked,
                   let connectedAt = session.lastConnectedAt,
                   now.timeIntervalSince(session.lastRxAt ?? connectedAt) > 20.0 {
                    log("[\(session.displayName)] No RX for 20s; cycling BLE link")
                    centralManager.cancelPeripheralConnection(peripheral)
                    continue
                }

                session.pollStep += 1
                let staggerDelay = Double(packIndex) * 0.25
                let weakSignal = (packRSSIs[bound.id] ?? -60) < -85
                let cellModulo = (currentForegroundPollInterval <= 1.2 || weakSignal) ? 12 : 5
                let shouldPollCells = !isBackground && session.protocolLocked && session.pollStep % cellModulo == 0

                if staggerDelay <= 0.01 {
                    enqueueCommand(.basicInfo, for: session, urgent: false)
                    if shouldPollCells {
                        enqueueCommand(.cellVoltages, for: session, urgent: false)
                    }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + staggerDelay) { [weak self] in
                        guard let self, session.peripheral?.state == .connected else { return }
                        self.enqueueCommand(.basicInfo, for: session, urgent: false)
                        if shouldPollCells {
                            self.enqueueCommand(.cellVoltages, for: session, urgent: false)
                        }
                    }
                }

                if !isBackground && now.timeIntervalSince(session.lastRSSIReadAt) >= 15.0 {
                    peripheral.readRSSI()
                    session.lastRSSIReadAt = now
                }
            } else {
                if peripheral.state == .disconnected && session.pendingReconnectWork == nil && !session.awaitingCancelBeforeReconnect {
                    initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
                }
            }
        }

        let anyMissingPeripheral = settings.boundDevices.contains { bound in
            guard let uuid = UUID(uuidString: bound.id),
                  !manualDisconnectIDs.contains(uuid) else { return false }
            let p = sessions[uuid]?.peripheral ?? peripheralsByID[uuid]
            return p == nil || p?.state == .disconnected
        }
        if anyMissingPeripheral && !isBackground && Date().timeIntervalSince(lastAutoDiscoveryScanAt) >= 25.0 {
            startAutoDiscoveryScanIfNeeded(reason: "periodic offline assist", force: false)
        }
    }

    // MARK: - Multi-Protocol Frame Handling & Snapshot Publishing

    private func handleIncomingData(_ data: Data, for session: BatterySession) {
        if traceStore.logRawHexFrames {
            traceStore.record(.proto, level: .debug, "[\(session.displayName)] RAW RX (\(data.count)B): \(JBDProtocol.hexString(from: data))")
        }

        var decodedAny = false

        let jbdResult = session.jbdAssembler.append(data)
        if jbdResult.droppedEchoes > 0 {
            traceStore.record(.proto, level: .debug, "[\(session.displayName)] Filtered \(jbdResult.droppedEchoes) half-duplex TX echo frame(s)")
        }
        for frame in jbdResult.frames {
            decodedAny = true
            lockProtocol(.jbd, for: session)
            handleParsedJBDFrame(frame, for: session)
        }

        let dalyFrames = session.dalyAssembler.append(data)
        for frame in dalyFrames {
            decodedAny = true
            lockProtocol(.daly, for: session)
            handleParsedDalyFrame(frame, for: session)
        }

        let jkFrames = session.jkAssembler.append(data)
        for parsed in jkFrames {
            decodedAny = true
            lockProtocol(.jk, for: session)
            session.lastRxAt = Date()
            completeInFlightCommand(for: session)
            session.lastBasicInfo = parsed.basicInfo
            session.lastCellVoltages = parsed.cellVoltages
            publishUpdatedSnapshot(from: parsed.basicInfo, cellVoltages: parsed.cellVoltages, for: session)
        }

        if !decodedAny && !session.protocolLocked && jbdResult.droppedEchoes == 0 && session.unparsedRxTraceCount < 6 {
            session.unparsedRxTraceCount += 1
            traceStore.record(.proto, level: .warn, "[\(session.displayName)] Unrecognized RX (\(data.count)B): \(JBDProtocol.hexString(from: data))")
        }
    }

    private func lockProtocol(_ proto: BMSProtocolType, for session: BatterySession) {
        if !session.protocolLocked || session.activeProtocol != proto {
            session.activeProtocol = proto
            session.protocolLocked = true
            savePreferredProtocol(proto, for: session.id)
            log("[\(session.displayName)] Locked BMS protocol: \(proto.rawValue)")
        }
    }

    private func handleParsedJBDFrame(_ frame: JBDProtocol.Frame, for session: BatterySession) {
        session.lastRxAt = Date()
        if handleConfigProbeFrame(frame, for: session) {
            return
        }
        if session.inFlightCommand?.rawValue == frame.command {
            completeInFlightCommand(for: session)
        }

        guard frame.status == 0x00 else {
            traceStore.record(.proto, level: .warn, "[\(session.displayName)] Non-zero JBD status: cmd=0x\(String(format: "%02X", frame.command)) status=0x\(String(format: "%02X", frame.status))")
            return
        }

        switch frame.command {
        case JBDProtocol.Command.basicInfo.rawValue:
            if let info = JBDProtocol.parseBasicInfo(payload: frame.payload) {
                session.lastBasicInfo = info
                publishUpdatedSnapshot(from: info, cellVoltages: session.lastCellVoltages, for: session)
            } else {
                traceStore.record(.proto, level: .warn, "[\(session.displayName)] Unexpected JBD 0x03 payload length: \(frame.payload.count)B")
            }

        case JBDProtocol.Command.cellVoltages.rawValue:
            let cells = JBDProtocol.parseCellVoltages(payload: frame.payload)
            if !cells.isEmpty {
                session.lastCellVoltages = cells
                if let info = session.lastBasicInfo {
                    publishUpdatedSnapshot(from: info, cellVoltages: cells, for: session)
                }
            }

        default:
            break
        }
    }

    private func handleParsedDalyFrame(_ frame: DalyProtocol.Frame, for session: BatterySession) {
        session.lastRxAt = Date()
        completeInFlightCommand(for: session)

        let p = frame.payload
        guard p.count >= 8 else { return }

        switch frame.command {
        case DalyProtocol.Command.socVoltageCurrent.rawValue:
            session.dalyVoltage = Double(JBDProtocol.readUInt16(p, at: 0)) / 10.0
            let rawCurrent = Int(JBDProtocol.readUInt16(p, at: 4))
            session.dalyCurrent = Double(rawCurrent - 30000) / 10.0
            let socTenths = Double(JBDProtocol.readUInt16(p, at: 6)) / 10.0
            session.dalySOC = max(0, min(100, Int(socTenths.rounded())))

            let estNomAh = session.dalyRemAh > 0 && session.dalySOC > 5
                ? (session.dalyRemAh / (Double(session.dalySOC) / 100.0))
                : 20.0
            let remAh = session.dalyRemAh > 0 ? session.dalyRemAh : (estNomAh * Double(session.dalySOC) / 100.0)
            let info = JBDProtocol.BasicInfo(
                voltage: session.dalyVoltage,
                current: session.dalyCurrent,
                remainingAh: (remAh * 100).rounded() / 100.0,
                nominalAh: (estNomAh * 100).rounded() / 100.0,
                cycleCount: session.dalyCycleCount,
                protectionMask: 0,
                softwareVersion: 0,
                soc: session.dalySOC,
                chargeMosOn: session.dalyChargeMos,
                dischargeMosOn: session.dalyDischargeMos,
                cellCount: session.dalyCellCount,
                temperatures: session.dalyTemps
            )
            session.lastBasicInfo = info
            publishUpdatedSnapshot(from: info, cellVoltages: session.lastCellVoltages, for: session)

        case DalyProtocol.Command.minMaxTemp.rawValue:
            let maxT = Double(Int(p[p.startIndex]) - 40)
            let minT = Double(Int(p[p.startIndex + 2]) - 40)
            session.dalyTemps = [maxT, minT].filter { $0 > -50 && $0 < 130 }

        case DalyProtocol.Command.mosAndCapacity.rawValue:
            session.dalyChargeMos = p[p.startIndex + 1] != 0
            session.dalyDischargeMos = p[p.startIndex + 2] != 0
            let b4 = UInt32(p[p.startIndex + 4])
            let b5 = UInt32(p[p.startIndex + 5])
            let b6 = UInt32(p[p.startIndex + 6])
            let b7 = UInt32(p[p.startIndex + 7])
            let remMah = (b4 << 24) | (b5 << 16) | (b6 << 8) | b7
            session.dalyRemAh = Double(remMah) / 1000.0

        case DalyProtocol.Command.statusInfo.rawValue:
            session.dalyCellCount = Int(p[p.startIndex])
            session.dalyCycleCount = Int(JBDProtocol.readUInt16(p, at: 5))

        default:
            break
        }
    }

    private func publishUpdatedSnapshot(from info: JBDProtocol.BasicInfo, cellVoltages: [Double], for session: BatterySession) {
        let idString = session.id.uuidString
        let label = boundDevice(for: session.id)?.displayLabel ?? session.displayName
        let now = Date()

        let delta = fuelGauge.ingest(
            packID: idString,
            info: info,
            fallbackCellCount: cellVoltages.count,
            timestamp: now
        )

        if delta.usedRSOCAnchor && !session.loggedRSOCAnchorNotice {
            session.loggedRSOCAnchorNotice = true
            traceStore.record(.fuelGauge, level: .info, "[\(label)] BMS raw remainingAh (\(String(format: "%.2f", info.remainingAh))Ah) diverged > 3% from RSOC (\(info.soc)%); anchored to RSOC (\(String(format: "%.2f", delta.packPreciseRemainingAh))Ah)")
        } else if !delta.usedRSOCAnchor {
            session.loggedRSOCAnchorNotice = false
        }

        let packSnapshot = BatterySnapshot(
            soc: Int(delta.packPreciseSOC.rounded()),
            preciseSOC: (delta.packPreciseSOC * 10.0).rounded() / 10.0,
            voltage: info.voltage,
            current: info.current,
            remainingAh: (delta.packPreciseRemainingAh * 100.0).rounded() / 100.0,
            nominalAh: info.nominalAh > 0 ? info.nominalAh : 20.0,
            cycleCount: info.cycleCount,
            temperatures: info.temperatures,
            cellCount: info.cellCount > 0 ? info.cellCount : cellVoltages.count,
            cellVoltages: cellVoltages,
            chargeMosOn: info.chargeMosOn,
            dischargeMosOn: info.dischargeMosOn,
            protectionMask: info.protectionMask,
            deviceName: label,
            updatedAt: now,
            isDemoData: false,
            peripheralUUID: idString
        )

        var existingPacks = (multiState?.isDemoData == true) ? [] : (multiState?.packs ?? [])
        let record = BatteryPackRecord(
            id: idString,
            displayName: label,
            snapshot: packSnapshot,
            isConnected: true
        )

        if let idx = existingPacks.firstIndex(where: { $0.id == idString }) {
            existingPacks[idx] = record
        } else {
            existingPacks.append(record)
        }

        let orderMap = Dictionary(uniqueKeysWithValues: settings.boundDevices.enumerated().map { ($1.id, $0) })
        existingPacks.sort { lhs, rhs in
            (orderMap[lhs.id] ?? Int.max) < (orderMap[rhs.id] ?? Int.max)
        }

        let totals = fuelGauge.combinedTotals(packs: existingPacks)
        let livePacks = existingPacks.filter { $0.isConnected || now.timeIntervalSince($0.snapshot.updatedAt) <= 90 }
        let activePacks = livePacks.isEmpty ? existingPacks : livePacks
        let totalCurrent = activePacks.reduce(0.0) { $0 + $1.snapshot.current }
        let totalPower = activePacks.reduce(0.0) { $0 + $1.snapshot.powerWatts }

        let anyOnline = existingPacks.contains(where: { $0.isConnected })
        let allBoundOnline: Bool = {
            guard !settings.boundDevices.isEmpty else { return anyOnline }
            return settings.boundDevices.allSatisfy { bound in
                guard let uuid = UUID(uuidString: bound.id) else { return false }
                return sessions[uuid]?.rawState == .connected
            }
        }()

        rideTelemetry.ingestBatterySample(
            dischargedWh: delta.dischargedWh,
            dischargedAh: delta.dischargedAh,
            chargedWh: delta.chargedWh,
            dtSeconds: delta.dtSeconds,
            totalCurrent: totalCurrent,
            totalPowerWatts: totalPower,
            mergedPreciseSOC: totals.preciseSOC,
            anyPackOnline: anyOnline,
            allBoundOnline: allBoundOnline
        )

        let fgSnapshot = rideTelemetry.buildFuelGaugeSnapshot(
            gauge: fuelGauge,
            mergedPreciseSOC: totals.preciseSOC,
            totalRemainingWh: totals.remainingWh,
            totalNominalWh: totals.nominalWh
        )

        let newState = MultiBatteryState(packs: existingPacks, updatedAt: now, fuelGauge: fgSnapshot)
        self.multiState = newState
        SharedBatteryStore.shared.saveMultiState(newState)
        adjustForegroundPollingRateIfNeeded()

        let currentlyInForeground = isActuallyInForeground
        liveActivity.sync(
            multiState: newState,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: anyOnline,
            isInForeground: currentlyInForeground
        )

        if let merged = newState.mergedSnapshot {
            alertManager.evaluate(
                preciseSOC: totals.preciseSOC,
                estimatedRangeKm: fgSnapshot.estimatedRangeKm,
                voltage: merged.voltage,
                isCharging: merged.chargeState == .charging,
                isDemoData: false
            )

            if !currentlyInForeground && anyOnline && !liveActivity.isRunning && traceStore.autoStartLiveActivity {
                extendBackgroundExecution(reason: "background connect banner", duration: 6.0)
                alertManager.notifyBackgroundConnectedIfNeeded(
                    preciseSOC: totals.preciseSOC,
                    estimatedRangeKm: fgSnapshot.estimatedRangeKm,
                    voltage: merged.voltage,
                    isCharging: merged.chargeState == .charging
                )
            }
        }

        if delta.dischargedWh > 0.01 || delta.chargedWh > 0.01 {
            traceStore.record(.fuelGauge, level: .debug, "[\(label)] SOC=\(String(format: "%.1f", delta.packPreciseSOC))% V=\(String(format: "%.2f", info.voltage))V I=\(String(format: "%+.2f", info.current))A dWh=\(String(format: "%.3f", delta.dischargedWh)) merged=\(String(format: "%.1f", totals.preciseSOC))% range=\(fgSnapshot.estimatedRangeKm)km")
        }

        let mergedSOC = Int(totals.preciseSOC.rounded())
        let packSOCSignature = existingPacks.map { "\($0.id):\($0.snapshot.soc)" }.joined(separator: ",")
        let signature = "\(mergedSOC)|\(fgSnapshot.estimatedRangeKm)|\(existingPacks.count)|\(packSOCSignature)"
        let signatureChanged = (signature != lastWidgetSignature)
        let intervalElapsed = now.timeIntervalSince(lastWidgetReloadAt) >= (isInForeground ? 30.0 : 180.0)

        if signatureChanged || intervalElapsed {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReloadAt = now
            lastWidgetSignature = signature
            traceStore.record(.widget, level: .info, "Reloaded widgets: merged=\(String(format: "%.1f", totals.preciseSOC))% range=\(fgSnapshot.estimatedRangeKm)km (\(String(format: "%.1f", fgSnapshot.effectiveWhPerKm))Wh/km)")
        }
    }

    private func refreshFuelGaugeProjectionFromTelemetry() {
        guard var current = multiState, !current.packs.isEmpty, !current.isDemoData else { return }
        let totals = fuelGauge.combinedTotals(packs: current.packs)
        let fgSnapshot = rideTelemetry.buildFuelGaugeSnapshot(
            gauge: fuelGauge,
            mergedPreciseSOC: totals.preciseSOC,
            totalRemainingWh: totals.remainingWh,
            totalNominalWh: totals.nominalWh
        )
        let oldRange = current.fuelGauge?.estimatedRangeKm
        current.fuelGauge = fgSnapshot
        current.updatedAt = Date()
        self.multiState = current
        SharedBatteryStore.shared.saveMultiState(current)
        adjustForegroundPollingRateIfNeeded()

        let anyOnline = current.packs.contains(where: { $0.isConnected })
        liveActivity.sync(
            multiState: current,
            displayName: settings.localizedDisplayName,
            isAnyPackConnected: anyOnline,
            isInForeground: isActuallyInForeground
        )

        if oldRange != fgSnapshot.estimatedRangeKm, Date().timeIntervalSince(lastWidgetReloadAt) >= 20.0 {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReloadAt = Date()
        }
    }

    private func markPackConnectionInMultiState(idString: String, isConnected: Bool) {
        guard var current = multiState,
              let idx = current.packs.firstIndex(where: { $0.id == idString }) else { return }
        if current.packs[idx].isConnected != isConnected {
            current.packs[idx].isConnected = isConnected
            multiState = current
            SharedBatteryStore.shared.saveMultiState(current)
        }
    }

    private func forceReloadWidgets(reason: String) {
        WidgetCenter.shared.reloadAllTimelines()
        lastWidgetReloadAt = Date()
        traceStore.record(.widget, level: .info, "Triggered widget reload (\(reason))")
    }

    private func refreshAggregateConnectionState() {
        switch centralManager.state {
        case .poweredOff:
            connectionState = .bluetoothUnavailable(L("Bluetooth is Off"))
            return
        case .unauthorized:
            connectionState = .bluetoothUnavailable(L("Bluetooth permission denied"))
            return
        case .unsupported:
            connectionState = .bluetoothUnavailable(L("BLE not supported"))
            return
        case .unknown, .resetting:
            connectionState = .bluetoothUnavailable(L("Starting Bluetooth..."))
            return
        case .poweredOn:
            lastErrorMessage = nil
        @unknown default:
            break
        }

        if isUserScanning {
            connectionState = .scanning
            return
        }

        let total = settings.boundDevices.count
        guard total > 0 else {
            connectionState = .disconnected
            return
        }

        let states = settings.boundDevices.map { packConnectionStates[$0.id] ?? .reconnecting }
        let connectedCount = states.filter { $0 == .connected }.count
        let reconnectingCount = states.filter { $0 == .connecting || $0 == .reconnecting }.count

        if connectedCount == total {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connected(LF("Connected · %@", only.displayLabel))
            } else {
                connectionState = .connected(LF("%lld/%lld Connected", connectedCount, total))
            }
        } else if connectedCount > 0 {
            let suffix = reconnectingCount > 0
                ? LF(" · %lld Connecting", reconnectingCount)
                : LF(" · %lld Offline", total - connectedCount)
            connectionState = .connected(LF("Online %lld/%lld%@", connectedCount, total, suffix))
        } else if reconnectingCount > 0 {
            if total == 1, let only = settings.boundDevices.first {
                connectionState = .connecting(LF("Auto-connect · %@", only.displayLabel))
            } else {
                connectionState = .connecting(LF("Auto-connect · %lld Ready", total))
            }
        } else {
            connectionState = .disconnected
        }
    }

    private func handlePeripheralDisconnected(_ peripheral: CBPeripheral, isSystemReconnecting: Bool, error: Error?) {
        let id = peripheral.identifier
        let idString = id.uuidString
        let label = boundDevice(for: id)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: id, displayName: label)

        if session.activeConfigProbe != nil {
            finishConfigProbe(for: session, error: L("Bluetooth link disconnected during probe."))
        }
        session.resetLinkState()
        packRSSIs.removeValue(forKey: idString)

        if !isInForeground {
            extendBackgroundExecution(reason: "background disconnect cleanup", duration: 24.0)
        }

        if session.awaitingCancelBeforeReconnect {
            session.awaitingCancelBeforeReconnect = false
            log("[\(label)] Previous connect canceled; initiating fresh connect")
            initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            return
        }

        let bound = isDeviceBound(id)
        let manual = manualDisconnectIDs.contains(id)

        if !bound || manual {
            session.gracePeriodWork?.cancel()
            session.gracePeriodWork = nil
            session.rawState = .disconnected
            session.displayState = .disconnected
            packConnectionStates[idString] = .disconnected
            markPackConnectionInMultiState(idString: idString, isConnected: false)
            refreshAggregateConnectionState()
            checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: manual)
            return
        }

        let now = Date()
        session.recentDisconnects.append(now)
        session.recentDisconnects.removeAll(where: { now.timeIntervalSince($0) > 6.0 })
        let isFlapping = isInForeground && session.recentDisconnects.count >= 3

        if isSystemReconnecting {
            log("[\(label)] Link dropped; iOS auto-reconnect active")
            enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
        } else {
            let delay: TimeInterval = isFlapping ? 1.2 : 0.0
            log("[\(label)] Disconnected (\(error?.localizedDescription ?? "peripheral closed")); \(delay == 0 ? "immediate reconnect" : "1.2s backoff reconnect")")
            scheduleReconnect(for: session, delay: delay)
        }

        checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: false)
    }

    private func cancelScheduledDisconnectLocationStop() {
        disconnectLocationStopWork?.cancel()
        disconnectLocationStopWork = nil
    }

    private func checkAndScheduleLiveActivityAutoEndIfAllOffline(immediate: Bool) {
        guard multiState?.isDemoData != true else { return }
        let anyRawConnected = settings.boundDevices.contains { bound in
            guard let u = UUID(uuidString: bound.id) else { return false }
            return sessions[u]?.rawState == .connected
        }
        if !anyRawConnected {
            let grace: TimeInterval = immediate ? 0.0 : 18.0
            liveActivity.scheduleDisconnectAutoEnd(
                graceSeconds: grace,
                reason: immediate ? "disconnected manually" : "all packs disconnected for 18s"
            )
            alertManager.scheduleClearBackgroundConnectNotification(after: grace)
            cancelScheduledDisconnectLocationStop()
            if grace <= 0.1 {
                rideTelemetry.stopAllLocationUpdatesForDisconnect(reason: "manual disconnect")
            } else {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.disconnectLocationStopWork = nil
                    let stillOffline = !self.settings.boundDevices.contains { bound in
                        guard let u = UUID(uuidString: bound.id) else { return false }
                        return self.sessions[u]?.rawState == .connected
                    }
                    if stillOffline {
                        self.rideTelemetry.stopAllLocationUpdatesForDisconnect(reason: "all packs offline for 18s")
                    }
                }
                disconnectLocationStopWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + grace, execute: work)
            }
        }
    }

    private func isLikelyBMSName(_ name: String, services: [String]) -> Bool {
        if services.contains(where: {
            let up = $0.uppercased()
            return up.contains("FF00") || up.contains("FFE0") || up.contains("FFF0") || up.contains("6E400001")
        }) {
            return true
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if lower.hasPrefix("yd") && trimmed.count >= 6 {
            let suffix = lower.dropFirst(2)
            if suffix.allSatisfy({ $0.isHexDigit }) {
                return true
            }
        }

        let keywords = ["jbd", "xiaoxiang", "daly", "dl-", "jk-", "jk_", "ant-", "bms", "sp24", "sp20", "dp24", "lithium", "battery", "lifepo4"]
        return keywords.contains(where: { lower.contains($0) })
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        debugLogs.insert(line, at: 0)
        if debugLogs.count > 180 {
            debugLogs.removeLast(debugLogs.count - 180)
        }
        traceStore.record(.ble, level: .info, message)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEBatteryManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        isInForeground = (UIApplication.shared.applicationState == .active)
        log("Restored CoreBluetooth state (foreground=\(isInForeground))")
        shouldAutoConnectWhenPoweredOn = true
        if !isInForeground {
            extendBackgroundExecution(reason: "BLE state restoration", duration: 15.0)
        }

        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for restored in peripherals {
                peripheralsByID[restored.identifier] = restored
                let label = boundDevice(for: restored.identifier)?.displayLabel ?? restored.name ?? "Battery Pack"
                let session = ensureSession(for: restored.identifier, displayName: label)
                session.peripheral = restored
                restored.delegate = self

                switch restored.state {
                case .connected:
                    session.lastConnectedAt = Date()
                    markSessionConnected(session)
                    liveActivity.cancelDisconnectAutoEnd()
                    alertManager.cancelScheduledBackgroundConnectClear()
                    cancelScheduledDisconnectLocationStop()
                    rideTelemetry.setConnectedBackgroundKeepAlive(enabled: true)
                    log("[\(label)] Restored connected state; re-attaching GATT channel")
                    attachCachedCharacteristicsOrDiscover(for: restored, session: session)
                case .connecting:
                    enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
                    log("[\(label)] Restored pending auto-reconnect state")
                default:
                    enterSeamlessReconnectGrace(for: session, targetDisplayState: .reconnecting)
                }
            }
        }
        refreshAggregateConnectionState()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("Bluetooth powered on; restoring bound battery connections")
            shouldAutoConnectWhenPoweredOn = false
            connectAllBoundDevices(reason: "bluetooth ready")
        case .poweredOff:
            for bound in settings.boundDevices {
                if let u = UUID(uuidString: bound.id) {
                    sessions[u]?.rawState = .disconnected
                    sessions[u]?.displayState = .disconnected
                    packConnectionStates[bound.id] = .disconnected
                }
            }
            if multiState?.isDemoData != true {
                liveActivity.stopAll(reason: "Bluetooth powered off")
                alertManager.clearBackgroundConnectNotification(resetLatch: true)
            }
            cancelScheduledDisconnectLocationStop()
            rideTelemetry.stopAllLocationUpdatesForDisconnect(reason: "Bluetooth powered off")
            refreshAggregateConnectionState()
        default:
            refreshAggregateConnectionState()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        peripheralsByID[peripheral.identifier] = peripheral

        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (advName ?? peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if let matchedBound = settings.boundDevices.first(where: {
            $0.id == peripheral.identifier.uuidString || (!name.isEmpty && $0.name.caseInsensitiveCompare(name) == .orderedSame)
        }), let boundUUID = UUID(uuidString: matchedBound.id), !manualDisconnectIDs.contains(boundUUID) {
            let session = ensureSession(for: peripheral.identifier, displayName: matchedBound.displayLabel)
            if peripheral.state == .disconnected && !session.awaitingCancelBeforeReconnect {
                log("[\(matchedBound.displayLabel)] Discovered advertisement (\(RSSI.intValue) dBm); connecting immediately")
                initiateConnect(peripheral: peripheral, session: session, isReconnect: true)
            }
        }

        guard isUserScanning, !name.isEmpty else { return }

        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString }
        let likelyBMS = isLikelyBMSName(name, services: serviceUUIDs)

        let item = DiscoveredBMSDevice(
            id: peripheral.identifier,
            name: name,
            rssi: RSSI.intValue,
            isLikelyBMS: likelyBMS,
            advertisedServices: serviceUUIDs
        )

        if let index = discoveredDevices.firstIndex(where: { $0.id == item.id }) {
            discoveredDevices[index] = item
        } else {
            discoveredDevices.append(item)
        }

        discoveredDevices.sort { lhs, rhs in
            let lBound = isDeviceBound(lhs.id)
            let rBound = isDeviceBound(rhs.id)
            if lBound != rBound { return lBound }
            if lhs.isLikelyBMS != rhs.isLikelyBMS { return lhs.isLikelyBMS }
            return lhs.rssi > rhs.rssi
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        handleConnectedPeripheral(peripheral, session: session)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        let msg = error?.localizedDescription ?? "Connection timed out"
        log("[\(label)] Failed to connect: \(msg)")

        if isDeviceBound(peripheral.identifier) && !manualDisconnectIDs.contains(peripheral.identifier) {
            session.reconnectAttempt += 1
            let delay = min(8.0, Double(min(session.reconnectAttempt, 4)) * 1.5)
            scheduleReconnect(for: session, delay: delay)
        } else {
            session.rawState = .disconnected
            session.displayState = .disconnected
            packConnectionStates[peripheral.identifier.uuidString] = .disconnected
            lastErrorMessage = "\(label): \(msg)"
            refreshAggregateConnectionState()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: Error?
    ) {
        handlePeripheralDisconnected(peripheral, isSystemReconnecting: isReconnecting, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        handlePeripheralDisconnected(peripheral, isSystemReconnecting: false, error: error)
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBatteryManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let val = RSSI.intValue
        if val < 0 && val > -120 {
            packRSSIs[peripheral.identifier.uuidString] = val
            if let session = sessions[peripheral.identifier] {
                if session.lastLoggedRSSI == nil || abs((session.lastLoggedRSSI ?? val) - val) >= 6 {
                    session.lastLoggedRSSI = val
                    log("[\(session.displayName)] RSSI = \(val) dBm")
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            session.isDiscoveringGATT = false
            log("[\(label)] Service discovery failed: \(error.localizedDescription)")
            return
        }

        guard let services = peripheral.services, !services.isEmpty else {
            if !session.fallbackFullServiceScanTried {
                session.fallbackFullServiceScanTried = true
                log("[\(label)] Targeted service miss; running full service discovery")
                peripheral.discoverServices(nil)
            } else {
                session.isDiscoveringGATT = false
                log("[\(label)] No usable GATT services found")
            }
            return
        }

        let ordered = prioritizeServices(services)
        let uuidList = ordered.map { $0.uuid.uuidString }.joined(separator: ", ")
        log("[\(label)] Discovered services: \(uuidList)")

        if let primary = ordered.first(where: { $0.uuid.uuidString.uppercased().contains(JBDProtocol.primaryServiceUUID) }) {
            savePreferredServiceUUID(primary.uuid.uuidString, for: peripheral.identifier)
            peripheral.discoverCharacteristics(
                [CBUUID(string: JBDProtocol.notifyCharacteristicUUID), CBUUID(string: JBDProtocol.writeCharacteristicUUID)],
                for: primary
            )
            return
        }

        if let nus = ordered.first(where: { $0.uuid.uuidString.uppercased().contains("6E400001") }) {
            savePreferredServiceUUID(nus.uuid.uuidString, for: peripheral.identifier)
            peripheral.discoverCharacteristics(
                [CBUUID(string: JBDProtocol.nordicUARTWriteUUID), CBUUID(string: JBDProtocol.nordicUARTNotifyUUID)],
                for: nus
            )
            return
        }

        let nonStandard = ordered.filter { !ignoredStandardServiceUUIDs.contains($0.uuid.uuidString.uppercased()) }
        let targets = nonStandard.isEmpty ? ordered : nonStandard
        for service in targets {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] Characteristic discovery failed (\(service.uuid.uuidString)): \(error.localizedDescription)")
            return
        }

        if session.notifyCharacteristic != nil && session.writeCharacteristic != nil {
            return
        }

        guard let chars = service.characteristics, !chars.isEmpty else {
            if !session.fallbackFullCharScanTried {
                session.fallbackFullCharScanTried = true
                peripheral.discoverCharacteristics(nil, for: service)
            }
            return
        }

        let charDesc = chars.map { "\($0.uuid.uuidString)(p=\($0.properties.rawValue))" }.joined(separator: ", ")
        log("[\(label)] Service \(service.uuid.uuidString) chars: \(charDesc)")

        if let pair = extractPairedCharacteristics(from: chars) {
            session.activeServiceUUID = service.uuid.uuidString
            session.notifyCharacteristic = pair.notify
            session.writeCharacteristic = pair.write
            savePreferredServiceUUID(service.uuid.uuidString, for: peripheral.identifier)
            activateNotificationAndStartSync(peripheral: peripheral, session: session)
        } else if !session.fallbackFullCharScanTried {
            session.fallbackFullCharScanTried = true
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: peripheral.identifier, displayName: label)
        if let error {
            log("[\(label)] Failed to subscribe to notifications: \(error.localizedDescription)")
            return
        }
        if characteristic.isNotifying && session.writeCharacteristic != nil {
            session.startupFallbackWork?.cancel()
            session.startupFallbackWork = nil
            enqueueCommand(.basicInfo, for: session, urgent: true)
            if isInForeground && session.protocolLocked {
                enqueueCommand(.cellVoltages, for: session, urgent: false)
            }
            ensurePollingTimerRunning()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let label = boundDevice(for: peripheral.identifier)?.displayLabel ?? peripheral.name ?? "Battery Pack"
        let session = ensureSession(for: peripheral.identifier, displayName: label)

        if let error {
            log("[\(label)] Notification read error: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        handleIncomingData(data, for: session)
    }
}
