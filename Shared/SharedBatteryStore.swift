import Foundation
import Security

/// Dual-channel cross-process storage layer (App Group + Team Keychain fallback).
///
/// Designed to work seamlessly under both paid signing and free Apple ID sideloading
/// (SideStore / AltStore / Sideloadly):
/// 1. Resolves App Group containers across ALTAppGroups, embedded.mobileprovision,
///    parent app bundles, and rewritten bundle identifiers.
/// 2. Mirrors state to a Team Keychain access group (`<TeamID>.com.voltpack.shared`)
///    so widgets continue syncing even when free provisioning strips App Groups.
final class SharedBatteryStore {
    static let shared = SharedBatteryStore()

    static let fallbackAppGroupID = "group.com.voltpack.app"

    private let multiStateKey = "voltpack_multi_battery_state_v2"
    private let legacySnapshotKey = "voltpack_latest_battery_snapshot_v1"
    private let settingsKey = "voltpack_battery_user_settings_v1"
    private let efficiencyProfileKey = "voltpack_efficiency_profile_v1"

    private let keychainService = "com.voltpack.shared.store.v2"
    private let keychainStateAccount = "multi_battery_state"
    private let keychainSettingsAccount = "battery_user_settings"
    private let keychainEfficiencyAccount = "efficiency_profile"

    let activeAppGroupID: String
    let isUsingSharedContainer: Bool

    let activeKeychainGroup: String?
    let isUsingSharedKeychain: Bool
    let keychainProbeStatus: OSStatus

    let discoveredProvisionAppGroups: [String]
    let discoveredProvisionKeychainGroups: [String]

    var hasAnySharedChannel: Bool {
        isUsingSharedContainer || isUsingSharedKeychain
    }

    var sharedChannelSummary: String {
        switch (isUsingSharedContainer, isUsingSharedKeychain) {
        case (true, true):
            return L("App Group + Keychain Active")
        case (true, false):
            return L("App Group Active")
        case (false, true):
            return L("Keychain Shared Channel Active")
        case (false, false):
            return L("No Shared Container (Local Only)")
        }
    }

    private let defaults: UserDefaults
    private let containerURL: URL?

    private init() {
        let provisionInfo = Self.inspectMobileProvisions()
        self.discoveredProvisionAppGroups = provisionInfo.appGroups
        self.discoveredProvisionKeychainGroups = provisionInfo.keychainGroups

        // 1. Probe candidate App Group IDs and select the first accessible container.
        let candidates = Self.candidateAppGroupIDs(provisionAppGroups: provisionInfo.appGroups)
        var resolvedGroupID: String?
        var resolvedURL: URL?
        var resolvedDefaults: UserDefaults?

        for candidate in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate),
               let groupDefaults = UserDefaults(suiteName: candidate) {
                resolvedGroupID = candidate
                resolvedURL = url
                resolvedDefaults = groupDefaults
                break
            }
        }

        if let groupID = resolvedGroupID, let url = resolvedURL, let groupDefaults = resolvedDefaults {
            self.activeAppGroupID = groupID
            self.containerURL = url
            self.defaults = groupDefaults
            self.isUsingSharedContainer = true
        } else {
            self.activeAppGroupID = candidates.first ?? Self.fallbackAppGroupID
            self.containerURL = nil
            self.defaults = .standard
            self.isUsingSharedContainer = false
        }

        // 2. Probe Team Keychain sharing fallback for environments without App Group entitlements.
        let keychainCandidates = Self.candidateKeychainGroups(provisionInfo: provisionInfo)
        var resolvedKCGroup: String?
        var resolvedKCStatus: OSStatus = errSecMissingEntitlement

        for kcGroup in keychainCandidates {
            let status = Self.probeKeychainAccessGroup(kcGroup, service: keychainService)
            resolvedKCStatus = status
            if status == errSecSuccess || status == errSecItemNotFound {
                resolvedKCGroup = kcGroup
                break
            }
        }

        self.activeKeychainGroup = resolvedKCGroup
        self.isUsingSharedKeychain = (resolvedKCGroup != nil)
        self.keychainProbeStatus = resolvedKCStatus
    }

    // MARK: - Multi-Battery State

    func saveMultiState(_ state: MultiBatteryState) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }

        defaults.set(data, forKey: multiStateKey)
        defaults.synchronize()

        if let fileURL = multiStateFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }

        if let merged = state.mergedSnapshot,
           let snapData = try? encoder.encode(merged) {
            defaults.set(snapData, forKey: legacySnapshotKey)
            if let legacyURL = legacySnapshotFileURL {
                try? snapData.write(to: legacyURL, options: .atomic)
            }
        }

        if let kcGroup = activeKeychainGroup {
            _ = writeKeychainData(data, account: keychainStateAccount, accessGroup: kcGroup)
        }
    }

    func loadMultiState() -> MultiBatteryState? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var candidates: [MultiBatteryState] = []

        if let fileURL = multiStateFileURL,
           let data = try? Data(contentsOf: fileURL),
           let state = try? decoder.decode(MultiBatteryState.self, from: data) {
            candidates.append(state)
        }

        if let data = defaults.data(forKey: multiStateKey),
           let state = try? decoder.decode(MultiBatteryState.self, from: data) {
            candidates.append(state)
        }

        if let kcGroup = activeKeychainGroup,
           let data = readKeychainData(account: keychainStateAccount, accessGroup: kcGroup),
           let state = try? decoder.decode(MultiBatteryState.self, from: data) {
            candidates.append(state)
        }

        if let newest = candidates.max(by: { $0.updatedAt < $1.updatedAt }) {
            return newest
        }

        if let legacy = loadLegacySnapshot() {
            let record = BatteryPackRecord(
                id: legacy.peripheralUUID ?? "legacy-pack",
                displayName: legacy.deviceName,
                snapshot: legacy,
                isConnected: false
            )
            return MultiBatteryState(packs: [record], updatedAt: legacy.updatedAt)
        }

        return nil
    }

    func clearMultiState() {
        defaults.removeObject(forKey: multiStateKey)
        defaults.removeObject(forKey: legacySnapshotKey)
        if let fileURL = multiStateFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let legacyURL = legacySnapshotFileURL {
            try? FileManager.default.removeItem(at: legacyURL)
        }
        if let kcGroup = activeKeychainGroup {
            deleteKeychainData(account: keychainStateAccount, accessGroup: kcGroup)
        }
    }

    // MARK: - Single Snapshot Helpers

    func saveSnapshot(_ snapshot: BatterySnapshot) {
        let record = BatteryPackRecord(
            id: snapshot.peripheralUUID ?? "single-pack",
            displayName: snapshot.deviceName,
            snapshot: snapshot,
            isConnected: true
        )
        saveMultiState(MultiBatteryState(packs: [record], updatedAt: snapshot.updatedAt))
    }

    func loadSnapshot() -> BatterySnapshot? {
        loadMultiState()?.mergedSnapshot
    }

    private func loadLegacySnapshot() -> BatterySnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = legacySnapshotFileURL,
           let data = try? Data(contentsOf: fileURL),
           let snapshot = try? decoder.decode(BatterySnapshot.self, from: data) {
            return snapshot
        }

        if let data = defaults.data(forKey: legacySnapshotKey),
           let snapshot = try? decoder.decode(BatterySnapshot.self, from: data) {
            return snapshot
        }

        return nil
    }

    // MARK: - Settings

    func saveSettings(_ settings: BatteryUserSettings) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(settings) else { return }

        defaults.set(data, forKey: settingsKey)
        defaults.synchronize()

        if let fileURL = settingsFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }

        if let kcGroup = activeKeychainGroup {
            _ = writeKeychainData(data, account: keychainSettingsAccount, accessGroup: kcGroup)
        }
    }

    func loadSettings() -> BatteryUserSettings {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = settingsFileURL,
           let data = try? Data(contentsOf: fileURL),
           let settings = try? decoder.decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        if let data = defaults.data(forKey: settingsKey),
           let settings = try? decoder.decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        if let kcGroup = activeKeychainGroup,
           let data = readKeychainData(account: keychainSettingsAccount, accessGroup: kcGroup),
           let settings = try? decoder.decode(BatteryUserSettings.self, from: data) {
            return settings
        }

        return BatteryUserSettings()
    }

    // MARK: - Learned Efficiency Profile

    func saveEfficiencyProfile(_ profile: LearnedEfficiencyProfile) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(profile) else { return }

        defaults.set(data, forKey: efficiencyProfileKey)
        defaults.synchronize()

        if let fileURL = efficiencyProfileFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }

        if let kcGroup = activeKeychainGroup {
            _ = writeKeychainData(data, account: keychainEfficiencyAccount, accessGroup: kcGroup)
        }
    }

    func loadEfficiencyProfile() -> LearnedEfficiencyProfile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let fileURL = efficiencyProfileFileURL,
           let data = try? Data(contentsOf: fileURL),
           let profile = try? decoder.decode(LearnedEfficiencyProfile.self, from: data) {
            return profile
        }

        if let data = defaults.data(forKey: efficiencyProfileKey),
           let profile = try? decoder.decode(LearnedEfficiencyProfile.self, from: data) {
            return profile
        }

        if let kcGroup = activeKeychainGroup,
           let data = readKeychainData(account: keychainEfficiencyAccount, accessGroup: kcGroup),
           let profile = try? decoder.decode(LearnedEfficiencyProfile.self, from: data) {
            return profile
        }

        return LearnedEfficiencyProfile()
    }

    func clearEfficiencyProfile() {
        defaults.removeObject(forKey: efficiencyProfileKey)
        if let fileURL = efficiencyProfileFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let kcGroup = activeKeychainGroup {
            deleteKeychainData(account: keychainEfficiencyAccount, accessGroup: kcGroup)
        }
    }

    // MARK: - File Paths

    private var multiStateFileURL: URL? {
        containerURL?.appendingPathComponent("multi_battery_state_v2.json")
    }

    private var legacySnapshotFileURL: URL? {
        containerURL?.appendingPathComponent("battery_snapshot.json")
    }

    private var settingsFileURL: URL? {
        containerURL?.appendingPathComponent("battery_settings.json")
    }

    private var efficiencyProfileFileURL: URL? {
        containerURL?.appendingPathComponent("efficiency_profile_v1.json")
    }

    // MARK: - Keychain Helpers

    private static func probeKeychainAccessGroup(_ accessGroup: String, service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "probe_shared_access",
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    private func writeKeychainData(_ data: Data, account: String, accessGroup: String) -> OSStatus {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }

    private func readKeychainData(account: String, accessGroup: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteKeychainData(account: String, accessGroup: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Dynamic App Group & Keychain Discovery

    private struct ProvisionInspection {
        var appGroups: [String] = []
        var keychainGroups: [String] = []
        var teamIDs: [String] = []
    }

    /// Returns the host .app bundle when executing inside a WidgetKit .appex extension.
    private static func parentAppBundle() -> Bundle? {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "appex" else { return nil }
        let appURL = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: appURL)
    }

    private static func candidateAppGroupIDs(provisionAppGroups: [String]) -> [String] {
        var candidates: [String] = []
        func add(_ id: String?) {
            guard let id, !id.isEmpty, !candidates.contains(id) else { return }
            candidates.append(id)
        }

        if let altGroups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            altGroups.forEach { add($0) }
        }
        if let parentAltGroups = parentAppBundle()?.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            parentAltGroups.forEach { add($0) }
        }

        provisionAppGroups.forEach { add($0) }

        let bundleIDs = [Bundle.main.bundleIdentifier, parentAppBundle()?.bundleIdentifier].compactMap { $0 }
        for bid in bundleIDs {
            var baseID = bid
            if baseID.hasSuffix(".Widget") {
                baseID = String(baseID.dropLast(".Widget".count))
            } else if baseID.contains(".Widget.") {
                baseID = baseID.replacingOccurrences(of: ".Widget.", with: ".")
            }
            add("group.\(baseID)")
            add("group.\(bid)")
        }

        add(fallbackAppGroupID)
        return candidates
    }

    private static func candidateKeychainGroups(provisionInfo: ProvisionInspection) -> [String] {
        var candidates: [String] = []
        func add(_ group: String?) {
            guard let group, !group.isEmpty, !candidates.contains(group) else { return }
            candidates.append(group)
        }

        for entry in provisionInfo.keychainGroups {
            if entry.hasSuffix(".*") {
                let prefix = String(entry.dropLast(2))
                add("\(prefix).com.voltpack.shared")
                add("\(prefix).com.voltpack.app")
            } else {
                add(entry)
            }
        }

        for teamID in provisionInfo.teamIDs {
            add("\(teamID).com.voltpack.shared")
            add("\(teamID).com.voltpack.app")
            if let bid = Bundle.main.bundleIdentifier {
                var baseID = bid
                if baseID.hasSuffix(".Widget") {
                    baseID = String(baseID.dropLast(".Widget".count))
                } else if baseID.contains(".Widget.") {
                    baseID = baseID.replacingOccurrences(of: ".Widget.", with: ".")
                }
                add("\(teamID).\(baseID)")
            }
        }

        return candidates
    }

    private static func inspectMobileProvisions() -> ProvisionInspection {
        var info = ProvisionInspection()
        let bundles = [Bundle.main, parentAppBundle()].compactMap { $0 }

        for bundle in bundles {
            guard let plist = parseMobileProvisionPlist(in: bundle) else { continue }

            if let prefixes = plist["ApplicationIdentifierPrefix"] as? [String] {
                for p in prefixes where !p.isEmpty && !info.teamIDs.contains(p) {
                    info.teamIDs.append(p)
                }
            }
            if let teams = plist["TeamIdentifier"] as? [String] {
                for t in teams where !t.isEmpty && !info.teamIDs.contains(t) {
                    info.teamIDs.append(t)
                }
            }
            if let entitlements = plist["Entitlements"] as? [String: Any] {
                if let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                    for g in groups where !g.isEmpty && !info.appGroups.contains(g) {
                        info.appGroups.append(g)
                    }
                }
                if let kcGroups = entitlements["keychain-access-groups"] as? [String] {
                    for k in kcGroups where !k.isEmpty && !info.keychainGroups.contains(k) {
                        info.keychainGroups.append(k)
                    }
                }
                if let team = entitlements["com.apple.developer.team-identifier"] as? String,
                   !team.isEmpty, !info.teamIDs.contains(team) {
                    info.teamIDs.append(team)
                }
            }
        }
        return info
    }

    private static func parseMobileProvisionPlist(in bundle: Bundle) -> [String: Any]? {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let rawData = try? Data(contentsOf: url),
              let startRange = rawData.range(of: Data("<?xml".utf8)),
              let endRange = rawData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<rawData.endIndex) else {
            return nil
        }

        let xmlData = Data(rawData[startRange.lowerBound..<endRange.upperBound])
        return try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any]
    }
}
