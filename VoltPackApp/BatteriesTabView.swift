import Charts
import SwiftUI
import UIKit

/// Tab 3: Battery pack management, cell voltage charts, and system diagnostics.
struct BatteriesTabView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager
    @EnvironmentObject private var liveActivity: LiveActivityManager
    @EnvironmentObject private var alertManager: BatteryAlertManager
    @EnvironmentObject private var traceStore: DiagnosticTraceStore

    @State private var showScannerSheet = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if bleManager.settings.boundDevices.isEmpty {
                        Button {
                            showScannerSheet = true
                        } label: {
                            Label("Scan & Add Battery", systemImage: "plus.circle.fill")
                        }
                    } else {
                        ForEach(bleManager.settings.boundDevices) { bound in
                            NavigationLink {
                                PackDetailView(packID: bound.id)
                            } label: {
                                batteryListRow(bound: bound)
                            }
                        }

                        Button {
                            bleManager.connectAllBoundDevices(reason: "manual sync")
                        } label: {
                            Label("Sync / Reconnect All", systemImage: "arrow.clockwise")
                        }
                    }
                } header: {
                    Text(LF("Bound Batteries (%lld)", bleManager.settings.boundDevices.count))
                }

                if let state = bleManager.multiState, state.isDemoData {
                    Section("Demo Battery Preview") {
                        ForEach(state.packs) { pack in
                            NavigationLink {
                                PackDetailView(packID: pack.id)
                            } label: {
                                demoPackRow(pack: pack)
                            }
                        }
                    }
                }

                Section("Fuel Gauge & Diagnostics") {
                    NavigationLink {
                        AppDisplayNameSettingsView()
                    } label: {
                        LabeledContent {
                            Text(bleManager.settings.localizedDisplayName)
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Pack Name", systemImage: "tag.fill")
                        }
                    }

                    NavigationLink {
                        EfficiencyModelSettingsView()
                    } label: {
                        LabeledContent {
                            Text(String(format: "%.1f Wh/km", rideTelemetry.efficiencyProfile.ewmaWhPerKm))
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Self-Learning Range Model", systemImage: "location.north.circle.fill")
                        }
                    }

                    NavigationLink {
                        WidgetDiagnosticsView()
                    } label: {
                        LabeledContent {
                            Text(SharedBatteryStore.shared.hasAnySharedChannel ? L("OK") : L("Error"))
                                .foregroundStyle(SharedBatteryStore.shared.hasAnySharedChannel ? Color.green : Color.orange)
                        } label: {
                            Label("Widgets & Shared Storage", systemImage: "apps.iphone")
                        }
                    }

                    NavigationLink {
                        DebugAndTraceWorkbenchView()
                    } label: {
                        LabeledContent {
                            Text(traceStore.isTraceRecordingEnabled ? LF("Recording · %lld", traceStore.entries.count) : LF("%lld entries", traceStore.entries.count))
                                .foregroundStyle(traceStore.isTraceRecordingEnabled ? Color.indigo : Color.secondary)
                        } label: {
                            Label("Live Activity, Alerts & Trace", systemImage: "ladybug.fill")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Batteries")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Scan & Add Battery")
                }
            }
            .sheet(isPresented: $showScannerSheet) {
                BLEScannerSheet()
                    .environmentObject(bleManager)
            }
        }
    }

    private func batteryListRow(bound: BoundBatteryDevice) -> some View {
        let pack = bleManager.multiState?.packs.first(where: { $0.id == bound.id })
        let liveState = bleManager.connectionState(for: bound.id)
        let rssi = bleManager.rssi(for: bound.id)

        return HStack(spacing: 12) {
            if let snap = pack?.snapshot {
                MiniBatteryRing(soc: snap.displayPreciseSOC, tint: snap.accentColor, size: 42, lineWidth: 4.5)
            } else {
                Image(systemName: "battery.100")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 42, height: 42)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(bound.displayLabel)
                        .font(.body.weight(.semibold))
                    Circle()
                        .fill(liveState == .connected ? Color.green : (liveState == .disconnected ? Color(.systemGray3) : Color.orange))
                        .frame(width: 7, height: 7)
                    if let proto = bound.preferredProtocol {
                        Text(proto.displayName)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }

                if let snap = pack?.snapshot {
                    Text(String(format: "%.1f%% · %.2fV · %+.1fA · %.1f/%.0fAh", snap.displayPreciseSOC, snap.voltage, snap.current, snap.remainingAh, snap.nominalAh))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(liveState.displayText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let rssi, liveState == .connected {
                    Text(LF("Signal %lld dBm · %@", rssi, liveState.displayText))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func demoPackRow(pack: BatteryPackRecord) -> some View {
        let snap = pack.snapshot
        return HStack(spacing: 12) {
            MiniBatteryRing(soc: snap.displayPreciseSOC, tint: snap.accentColor, size: 42, lineWidth: 4.5)
            VStack(alignment: .leading, spacing: 3) {
                Text(pack.displayName)
                    .font(.body.weight(.semibold))
                Text(LF("%.1f%% · %.2fV · %.1f/%.0fAh · %lldS", snap.displayPreciseSOC, snap.voltage, snap.remainingAh, snap.nominalAh, snap.cellVoltages.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Single Pack Detail View

struct PackDetailView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @Environment(\.dismiss) private var dismiss

    let packID: String

    @State private var showRenameAlert = false
    @State private var aliasDraft = ""
    @State private var showAllCellsGrid = false

    private var boundDevice: BoundBatteryDevice? {
        bleManager.settings.boundDevices.first(where: { $0.id == packID })
    }

    private var packRecord: BatteryPackRecord? {
        bleManager.multiState?.packs.first(where: { $0.id == packID })
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let pack = packRecord {
                    let snap = pack.snapshot
                    let liveState = bleManager.connectionState(for: packID)

                    AppleHealthCard {
                        VStack(alignment: .leading, spacing: 14) {
                            AppleHealthCardHeader(
                                icon: "battery.100",
                                title: pack.displayName,
                                tint: snap.accentColor,
                                trailingText: snap.isDemoData ? L("Demo") : liveState.displayText
                            )

                            HStack(alignment: .lastTextBaseline) {
                                HStack(alignment: .firstTextBaseline, spacing: 2) {
                                    Text(String(format: "%.1f", snap.displayPreciseSOC))
                                        .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                                    Text("%")
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(String(format: "%.2f V", snap.voltage))
                                        .font(.title3.weight(.bold).monospacedDigit())
                                    Text(String(format: "%+.2f A · %.0f W", snap.current, abs(snap.powerWatts)))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Divider()

                            let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                            LazyVGrid(columns: cols, alignment: .leading, spacing: 10) {
                                miniKV(L("Remaining"), String(format: "%.2f/%.0fAh", snap.remainingAh, snap.nominalAh))
                                miniKV(L("Max Temp"), snap.maxTemperature.map { String(format: "%.1f°C", $0) } ?? "--")
                                miniKV(L("Cycles"), LF("%lld", snap.cycleCount))
                                miniKV(L("Charge MOS"), snap.chargeMosOn ? L("On") : L("Off"))
                                miniKV(L("Discharge MOS"), snap.dischargeMosOn ? L("On") : L("Off"))
                                miniKV(L("BLE Signal"), bleManager.rssi(for: packID).map { "\($0) dBm" } ?? "--")
                            }
                        }
                    }

                    if !snap.cellVoltages.isEmpty {
                        cellVoltageChartCard(snap: snap)
                    }
                } else {
                    AppleHealthCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(boundDevice?.displayLabel ?? L("Battery"))
                                .font(.headline)
                            Text(LF("Status: %@. Cell data syncs automatically when nearby.", bleManager.connectionState(for: packID).displayText))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let bound = boundDevice {
                    NavigationLink {
                        BMSConfigProbeView(packID: packID, packName: bound.displayLabel)
                    } label: {
                        AppleHealthCard {
                            HStack(spacing: 12) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.indigo)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("BMS Configuration (Read-Only)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Probe hardware version, balancing, and EEPROM support")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    AppleHealthCard {
                        VStack(spacing: 10) {
                            HStack(spacing: 10) {
                                Button {
                                    aliasDraft = bound.alias ?? bound.name
                                    showRenameAlert = true
                                } label: {
                                    Label("Rename", systemImage: "pencil")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)

                                let isOnline = bleManager.connectionState(for: packID) == .connected
                                Button {
                                    if isOnline {
                                        bleManager.disconnectDevice(idString: packID)
                                    } else {
                                        bleManager.reconnectDevice(idString: packID)
                                    }
                                } label: {
                                    Label(isOnline ? L("Disconnect") : L("Reconnect Now"), systemImage: isOnline ? "bolt.slash" : "arrow.clockwise")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                            }

                            Button(role: .destructive) {
                                bleManager.unbindDevice(idString: packID)
                                dismiss()
                            } label: {
                                Label("Unbind Battery", systemImage: "trash")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(boundDevice?.displayLabel ?? packRecord?.displayName ?? L("Battery Details"))
        .navigationBarTitleDisplayMode(.inline)
        .alert("Rename Battery", isPresented: $showRenameAlert) {
            TextField("e.g., Pack 1 / Main", text: $aliasDraft)
            Button("Save") {
                bleManager.renameDevice(idString: packID, alias: aliasDraft)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A short alias appears on the Summary screen and widgets.")
        }
    }

    private func cellVoltageChartCard(snap: BatterySnapshot) -> some View {
        let minV = snap.minCellVoltage ?? 3.0
        let maxV = snap.maxCellVoltage ?? 3.6
        let avgV = snap.cellVoltages.reduce(0, +) / Double(max(1, snap.cellVoltages.count))
        let diffMv = snap.cellDiffMillivolts ?? 0
        let yMin = max(2.0, (minV - 0.04))
        let yMax = min(4.3, (maxV + 0.04))

        return AppleHealthCard {
            VStack(alignment: .leading, spacing: 12) {
                AppleHealthCardHeader(
                    icon: "chart.bar.xaxis",
                    title: LF("Cell Voltages (%lldS)", snap.cellVoltages.count),
                    tint: .blue,
                    trailingText: LF("Delta %lld mV", diffMv)
                )

                HStack(spacing: 16) {
                    miniKV(L("Max Cell"), String(format: "%.3f V", maxV))
                    miniKV(L("Avg Cell"), String(format: "%.3f V", avgV))
                    miniKV(L("Min Cell"), String(format: "%.3f V", minV))
                }

                Chart {
                    ForEach(Array(snap.cellVoltages.enumerated()), id: \.offset) { idx, voltage in
                        let isMax = abs(voltage - maxV) < 0.0005 && diffMv > 2
                        let isMin = abs(voltage - minV) < 0.0005 && diffMv > 2
                        BarMark(
                            x: .value("Cell", idx + 1),
                            yStart: .value("Min", yMin),
                            yEnd: .value("Voltage", voltage)
                        )
                        .foregroundStyle(isMax ? Color.orange : (isMin ? Color.blue : Color.green))
                        .cornerRadius(3)
                    }
                    RuleMark(y: .value("Avg", avgV))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.secondary)
                }
                .chartYScale(domain: yMin...yMax)
                .chartXAxis {
                    AxisMarks(values: [1, 6, 12, 18, snap.cellVoltages.count]) { val in
                        AxisValueLabel {
                            if let n = val.as(Int.self) {
                                Text("#\(n)").font(.caption2)
                            }
                        }
                    }
                }
                .frame(height: 164)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showAllCellsGrid.toggle()
                    }
                } label: {
                    HStack {
                        Text(showAllCellsGrid ? L("Hide Cell Table") : LF("Show All %lld Cells", snap.cellVoltages.count))
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Image(systemName: showAllCellsGrid ? "chevron.up" : "chevron.down")
                            .font(.caption)
                    }
                }

                if showAllCellsGrid {
                    let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(Array(snap.cellVoltages.enumerated()), id: \.offset) { idx, voltage in
                            let isMax = abs(voltage - maxV) < 0.0005 && diffMv > 2
                            let isMin = abs(voltage - minV) < 0.0005 && diffMv > 2
                            HStack {
                                Text("#\(idx + 1)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(String(format: "%.3fV", voltage))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(isMax ? Color.orange : (isMin ? Color.blue : Color.primary))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private func miniKV(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(v)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

// MARK: - Read-Only BMS Configuration Probe View

struct BMSConfigProbeView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager

    let packID: String
    let packName: String

    @State private var copiedReport = false

    private var probe: BMSConfigProbeResult? {
        bleManager.bmsConfigProbes[packID]
    }

    private var isConnected: Bool {
        bleManager.connectionState(for: packID) == .connected
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    if probe?.isProbing == true {
                        ProgressView()
                    } else {
                        Image(systemName: statusIcon)
                            .font(.title3)
                            .foregroundStyle(statusColor)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusHeadline)
                            .font(.subheadline.weight(.semibold))
                        Text(statusSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)

                Button {
                    bleManager.probeBMSConfiguration(packID: packID)
                } label: {
                    Label(probe?.isProbing == true ? L("Probing...") : L("Probe BMS Registers (Read-Only)"), systemImage: "magnifyingglass")
                }
                .disabled(!isConnected || probe?.isProbing == true)

                if let probe, !probe.entries.isEmpty {
                    Button {
                        UIPasteboard.general.string = probe.formattedReport
                        copiedReport = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedReport = false }
                    } label: {
                        Label(copiedReport ? L("Report Copied") : L("Copy Probe Report"), systemImage: "doc.on.doc")
                    }
                }
            } header: {
                Text("Interface Compatibility")
            } footer: {
                Text("Read-only probe only. Exits factory session without saving so EEPROM is never modified.")
            }

            if let probe {
                if probe.hardwareVersion != nil || probe.designCapacityAh != nil || probe.configuredCellCount != nil {
                    Section("Hardware & Capacity") {
                        if let hw = probe.hardwareVersion {
                            LabeledContent("Hardware Version", value: hw)
                        }
                        if let cells = probe.configuredCellCount {
                            LabeledContent("Series Cells", value: "\(cells)S")
                        }
                        if let cap = probe.designCapacityAh {
                            LabeledContent("Design Capacity", value: String(format: "%.2f Ah", cap))
                        }
                        if let cyc = probe.cycleCapacityAh {
                            LabeledContent("Cycle Capacity", value: String(format: "%.2f Ah", cyc))
                        }
                        if let fullV = probe.fullCellVoltageV {
                            LabeledContent("Full Cell Voltage", value: String(format: "%.3f V", fullV))
                        }
                        if let cutV = probe.cutoffCellVoltageV {
                            LabeledContent("Cutoff Cell Voltage", value: String(format: "%.3f V", cutV))
                        }
                    }
                }

                if probe.balanceEnabled != nil || probe.balanceStartMv != nil || probe.balancePrecisionMv != nil {
                    Section("Cell Balancing") {
                        if let enabled = probe.balanceEnabled {
                            LabeledContent("Balance Function", value: enabled ? L("On") : L("Off"))
                        }
                        if let chargeOnly = probe.chargeOnlyBalance {
                            LabeledContent("Balance Mode", value: chargeOnly ? L("Charge Only") : L("Static + Charge"))
                        }
                        if let startMv = probe.balanceStartMv {
                            LabeledContent("Start Voltage", value: "\(startMv) mV")
                        }
                        if let winMv = probe.balancePrecisionMv {
                            LabeledContent("Balance Window", value: "\(winMv) mV")
                        }
                    }
                }

                if probe.packOvervoltageV != nil || probe.cellOvervoltageV != nil || probe.dischargeOvercurrentA != nil {
                    Section("Protection Thresholds") {
                        if let v = probe.packOvervoltageV {
                            LabeledContent("Pack Overvoltage", value: String(format: "%.2f V", v))
                        }
                        if let v = probe.packUndervoltageV {
                            LabeledContent("Pack Undervoltage", value: String(format: "%.2f V", v))
                        }
                        if let v = probe.cellOvervoltageV {
                            LabeledContent("Cell Overvoltage", value: String(format: "%.3f V", v))
                        }
                        if let v = probe.cellUndervoltageV {
                            LabeledContent("Cell Undervoltage", value: String(format: "%.3f V", v))
                        }
                        if let a = probe.chargeOvercurrentA {
                            LabeledContent("Charge Overcurrent", value: String(format: "%.1f A", a))
                        }
                        if let a = probe.dischargeOvercurrentA {
                            LabeledContent("Discharge Overcurrent", value: String(format: "%.1f A", a))
                        }
                    }
                }

                if !probe.entries.isEmpty {
                    Section(LF("Raw Register Responses (%lld)", probe.entries.count)) {
                        ForEach(probe.entries) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text("\(entry.registerHex) · \(entry.name)")
                                        .font(.caption.weight(.semibold).monospaced())
                                    Spacer()
                                    Text(entry.isOK ? entry.decodedValue : (entry.status.map { String(format: "ERR 0x%02X", $0) } ?? "TIMEOUT"))
                                        .font(.caption.weight(.medium).monospacedDigit())
                                        .foregroundStyle(entry.isOK ? Color.green : Color.orange)
                                }
                                if !entry.payloadHex.isEmpty {
                                    Text(entry.payloadHex)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("BMS Configuration")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if isConnected && probe == nil {
                bleManager.probeBMSConfiguration(packID: packID)
            }
        }
    }

    private var statusIcon: String {
        guard let probe else { return "antenna.radiowaves.left.and.right" }
        if probe.errorMessage != nil { return "exclamationmark.triangle.fill" }
        if probe.isConfigInterfaceOpen { return "checkmark.seal.fill" }
        return "lock.shield.fill"
    }

    private var statusColor: Color {
        guard let probe else { return .secondary }
        if probe.errorMessage != nil { return .orange }
        if probe.isConfigInterfaceOpen { return .green }
        return .orange
    }

    private var statusHeadline: String {
        if !isConnected { return L("Battery Offline") }
        guard let probe else { return L("Ready to Probe") }
        if probe.isProbing { return L("Probing BMS Registers...") }
        if let err = probe.errorMessage { return err }
        if probe.isConfigInterfaceOpen { return L("Standard JBD Config Interface Open") }
        if probe.hardwareVersion != nil { return L("EEPROM Locked by Firmware") }
        return L("No Standard Config Response")
    }

    private var statusSubtitle: String {
        guard let probe else {
            return L("Tap below to check whether this BMS exposes standard JBD config registers.")
        }
        if probe.isProbing {
            return LF("Read %lld register(s) so far...", probe.entries.count)
        }
        if probe.isConfigInterfaceOpen {
            return LF("Successfully read %lld EEPROM registers (zero writes).", probe.eepromReadableCount)
        }
        return L("Copy the probe report to inspect exact firmware responses.")
    }
}

// MARK: - BLE Scanner Sheet

struct BLEScannerSheet: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @Environment(\.dismiss) private var dismiss
    @State private var onlyLikelyBMS = false

    private var filteredDevices: [DiscoveredBMSDevice] {
        onlyLikelyBMS
            ? bleManager.discoveredDevices.filter { $0.isLikelyBMS || bleManager.isDeviceBound($0.id) }
            : bleManager.discoveredDevices
    }

    var body: some View {
        NavigationStack {
            List {
                if !bleManager.settings.boundDevices.isEmpty {
                    Section(LF("Bound Batteries (%lld, Auto-Reconnect)", bleManager.settings.boundDevices.count)) {
                        ForEach(bleManager.settings.boundDevices) { bound in
                            let state = bleManager.connectionState(for: bound.id)
                            HStack {
                                Circle()
                                    .fill(state == .connected ? Color.green : (state == .disconnected ? Color(.systemGray3) : Color.orange))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bound.displayLabel)
                                        .font(.body.weight(.medium))
                                    Text(state.displayText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    bleManager.unbindDevice(idString: bound.id)
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section {
                    Toggle("Only Show BMS Devices", isOn: $onlyLikelyBMS)
                }

                Section(LF("Nearby Bluetooth Devices (%lld)", filteredDevices.count)) {
                    if filteredDevices.isEmpty {
                        HStack {
                            ProgressView()
                                .padding(.trailing, 8)
                            Text("Searching for Bluetooth devices. Make sure your battery is awake and within 5 meters...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(filteredDevices) { device in
                            let bound = bleManager.isDeviceBound(device.id)
                            let state = bleManager.connectionState(for: device.id.uuidString)
                            Button {
                                bleManager.bindAndConnect(device: device)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(device.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                            if bound {
                                                Text(state == .connected ? L("Connected") : L("Bound"))
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(state == .connected ? Color.green : Color.blue, in: Capsule())
                                            } else if device.isLikelyBMS {
                                                Text("Recommended")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green, in: Capsule())
                                            }
                                        }
                                        Text("\(device.id.uuidString.prefix(18))...")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(device.rssi) dBm")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(device.rssi > -70 ? Color.green : Color.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Add Bluetooth Battery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        bleManager.stopScanning()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Rescan") {
                        bleManager.startScanning()
                    }
                }
            }
            .onAppear { bleManager.startScanning() }
            .onDisappear { bleManager.stopScanning() }
        }
    }
}

// MARK: - Settings Subviews

struct AppDisplayNameSettingsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @State private var displayName: String = ""

    var body: some View {
        Form {
            Section("Display Name (Home, Widgets & Live Activity)") {
                TextField("e.g., My Battery Pack", text: $displayName)
                Button("Save & Refresh Widgets") {
                    bleManager.updateSettings(displayName: displayName)
                }
            }
        }
        .navigationTitle("Pack Name")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { displayName = bleManager.settings.displayName }
    }
}

struct EfficiencyModelSettingsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var rideTelemetry: RideTelemetryManager

    var body: some View {
        let profile = rideTelemetry.efficiencyProfile
        Form {
            Section {
                LabeledContent("Calibration Status", value: profile.calibrationLabel)
                LabeledContent("Avg Efficiency", value: String(format: "%.1f Wh/km", profile.ewmaWhPerKm))
                LabeledContent("Tracked Distance", value: String(format: "%.2f km", profile.totalTrackedKm))
                if let nomWh = bleManager.multiState?.fuelGauge?.nominalWh ?? bleManager.multiState?.mergedSnapshot?.estimatedNominalWh {
                    LabeledContent("Est. Full Range", value: "~\(profile.estimatedFullRangeKm(nominalWh: nomWh)) km")
                }
            } header: {
                Text("Calibration Parameters")
            }

            Section("Actions") {
                if !rideTelemetry.hasLocationPermission {
                    Button("Authorize GPS") {
                        rideTelemetry.requestLocationPermission()
                    }
                }
                Button("Reset Learned Efficiency", role: .destructive) {
                    rideTelemetry.resetLearnedProfile()
                }
            }
        }
        .navigationTitle("Self-Learning Range Model")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct WidgetDiagnosticsView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager

    var body: some View {
        let store = SharedBatteryStore.shared
        Form {
            Section("Cross-Process Storage Status") {
                LabeledContent("Status", value: store.sharedChannelSummary)
                LabeledContent("App Group", value: store.isUsingSharedContainer ? L("OK") : L("Unavailable"))
                Text("Group ID: \(store.activeAppGroupID)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                LabeledContent("Keychain Sharing", value: store.isUsingSharedKeychain ? L("OK") : LF("Unavailable (%lld)", Int(store.keychainProbeStatus)))
                if let kc = store.activeKeychainGroup {
                    Text("KC Group: \(kc)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text("Bundle ID: \(Bundle.main.bundleIdentifier ?? "unknown")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                if !store.discoveredProvisionAppGroups.isEmpty {
                    Text("Profile Groups: \(store.discoveredProvisionAppGroups.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                if !store.discoveredProvisionKeychainGroups.isEmpty {
                    Text("Profile KC: \(store.discoveredProvisionKeychainGroups.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("Widget Preview (No Battery Needed)") {
                Button("Load Dual-Pack Demo (88% + 84%)") {
                    bleManager.applyDemoDualSnapshot(soc1: 88, soc2: 84, charging: false)
                }
                Button("Load Charging Demo (45% + 41%)") {
                    bleManager.applyDemoDualSnapshot(soc1: 45, soc2: 41, charging: true)
                }
                Button("Load Low-Battery Demo (15%)") {
                    bleManager.applyDemoSnapshot(soc: 15, charging: false)
                }
            }
        }
        .navigationTitle("Widgets & Shared Storage")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DebugAndTraceWorkbenchView: View {
    @EnvironmentObject private var bleManager: BLEBatteryManager
    @EnvironmentObject private var liveActivity: LiveActivityManager
    @EnvironmentObject private var alertManager: BatteryAlertManager
    @EnvironmentObject private var traceStore: DiagnosticTraceStore

    @State private var selectedCategory: TraceCategory? = nil
    @State private var copiedToast = false

    private var filteredEntries: [TraceEntry] {
        guard let selectedCategory else { return traceStore.entries }
        return traceStore.entries.filter { $0.category == selectedCategory }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Status", value: liveActivity.isRunning ? L("Running") : L("Stopped"))
                LabeledContent("Live Activity Permission", value: liveActivity.areActivitiesEnabled ? L("Enabled") : L("Disabled"))
                Text(liveActivity.lastStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Auto-Start Live Activity on Connect", isOn: $traceStore.autoStartLiveActivity)

                HStack(spacing: 12) {
                    Button(liveActivity.isRunning ? L("Update Live Activity") : L("Start Live Activity")) {
                        if bleManager.multiState == nil {
                            bleManager.applyDemoDualSnapshot(soc1: 88, soc2: 84, charging: false)
                        }
                        bleManager.startLiveActivityManually()
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    if liveActivity.isRunning {
                        Button("Stop Live Activity", role: .destructive) {
                            bleManager.stopLiveActivityManually()
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("Live Activity & Lock Screen")
            }

            Section {
                Picker("Low-Battery Alert Threshold", selection: $traceStore.lowBatteryAlertThreshold) {
                    Text("Off").tag(0)
                    Text("10%").tag(10)
                    Text("15% (Recommended)").tag(15)
                    Text("20%").tag(20)
                }

                LabeledContent("Notification Permission", value: notificationAuthText)
                LabeledContent("Banner Style", value: bannerStyleText)
                LabeledContent("Time Sensitive", value: timeSensitiveText)

                if alertManager.scheduledDeliverySetting == .enabled {
                    Text("Scheduled Summary is enabled for this app and suppresses immediate banners. Switch to Immediate Delivery in Notification Settings.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if alertManager.timeSensitiveSetting != .enabled {
                    Text("Free Apple ID signing cannot break through Focus. Add VoltPack under Settings -> Focus -> Allowed Apps, and set Banner Style to Persistent.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if alertManager.authorizationStatus != .authorized {
                    Button("Request Notification Permission") {
                        alertManager.requestPermissionIfNeeded()
                    }
                }

                Button("Open Notification Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }

                Button("Test Background Banner in 5s (Go Home / Lock)") {
                    let soc = bleManager.multiState?.displayPreciseSOC ?? 65.0
                    let km = bleManager.multiState?.autoEstimatedRangeKm ?? 42
                    let v = bleManager.multiState?.mergedSnapshot?.voltage ?? 79.2
                    alertManager.scheduleDelayedBackgroundConnectTest(
                        seconds: 5.0,
                        currentSOC: soc,
                        rangeKm: km,
                        voltage: v
                    )
                }

                Button("Send 15% Test Alert") {
                    let soc = bleManager.multiState?.displayPreciseSOC ?? 14.2
                    let km = bleManager.multiState?.autoEstimatedRangeKm ?? 11
                    alertManager.sendTestAlert(currentSOC: soc, rangeKm: km)
                }

                Button("Reset Alert Latch") {
                    alertManager.resetAlertLatch()
                }

                if let last = alertManager.lastAlertDescription {
                    Text(LF("Last alert: %@", last))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Low-Battery Alerts")
            }

            Section {
                Toggle("Record Trace to File", isOn: $traceStore.isTraceRecordingEnabled)
                Toggle("Log Raw BLE Hex Frames (TX/RX)", isOn: $traceStore.logRawHexFrames)
                Toggle("Force 1Hz Sampling (Even When Idle)", isOn: $traceStore.forceHighRateSampling)

                if let fileName = traceStore.currentTraceFileName {
                    LabeledContent("Active Trace File", value: fileName)
                        .font(.caption)
                }

                Button("Force Reconnect All Batteries") {
                    bleManager.forceReconnectAllForDebug()
                }

                Button("Load 14% Low-Battery Demo") {
                    bleManager.applyDemoDualSnapshot(soc1: 14, soc2: 14, charging: false)
                }

                Button("Reset Session Fuel Gauge Counters") {
                    bleManager.fuelGauge.resetSessionCounters()
                    traceStore.record(.fuelGauge, level: .info, "Reset session fuel gauge counters manually")
                }
            } header: {
                Text("Debug Options & Quick Tests")
            }

            Section {
                HStack(spacing: 12) {
                    Button(copiedToast ? L("Trace Copied") : L("Copy Trace")) {
                        UIPasteboard.general.string = traceStore.formattedClipboardDump(filter: selectedCategory)
                        copiedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedToast = false }
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    ShareLink(item: traceStore.prepareExportFileURL()) {
                        Label("Export .log File", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderless)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip(title: L("All"), category: nil)
                        ForEach(TraceCategory.allCases) { cat in
                            filterChip(title: cat.rawValue, category: cat)
                        }
                    }
                    .padding(.vertical, 2)
                }

                HStack {
                    Button("Clear In-Memory Log") {
                        traceStore.clearMemoryEntries()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)

                    Spacer()

                    let fileCount = traceStore.listTraceFiles().count
                    Button(LF("Delete Logs (%lld)", fileCount), role: .destructive) {
                        traceStore.deleteAllTraceFiles()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            } header: {
                Text(LF("Trace Export & Filter (%lld)", filteredEntries.count))
            }

            Section("Live Trace Timeline") {
                if filteredEntries.isEmpty {
                    Text("No matching trace entries")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredEntries.prefix(120)) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.shortTimeString)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(entry.category.rawValue)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(entry.category.badgeColor, in: Capsule())
                                if entry.level == .warn || entry.level == .error {
                                    Text(entry.level == .error ? "ERR" : "WARN")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(entry.level == .error ? Color.red : Color.orange)
                                }
                            }
                            Text(entry.message)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Diagnostics & Trace")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            liveActivity.refreshAuthorizationStatus()
            alertManager.refreshAuthorizationStatus()
        }
    }

    private var notificationAuthText: String {
        switch alertManager.authorizationStatus {
        case .authorized: return L("Allowed")
        case .provisional: return L("Provisional")
        case .denied: return L("Denied (Enable in Settings)")
        case .ephemeral: return L("Ephemeral")
        case .notDetermined: return L("Not Requested")
        @unknown default: return L("Unknown")
        }
    }

    private var bannerStyleText: String {
        if alertManager.alertSetting != .enabled {
            return L("Off (Banners Disabled)")
        }
        switch alertManager.alertStyle {
        case .alert: return L("Persistent")
        case .banner: return L("Temporary (Set Persistent)")
        case .none: return L("None")
        @unknown default: return L("Unknown")
        }
    }

    private var timeSensitiveText: String {
        switch alertManager.timeSensitiveSetting {
        case .enabled: return L("Enabled")
        case .disabled: return L("Disabled")
        case .notSupported: return L("Not Supported (Muted by Focus)")
        @unknown default: return L("Unknown")
        }
    }

    private func filterChip(title: String, category: TraceCategory?) -> some View {
        let isSelected = (selectedCategory == category)
        return Button {
            selectedCategory = category
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    isSelected ? (category?.badgeColor ?? Color.accentColor) : Color(.tertiarySystemFill),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}
