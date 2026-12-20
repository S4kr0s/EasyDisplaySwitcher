import AppKit
import EasyKit

enum LegacyNotice {
    static let oldBundleID = "com.philipp.DisplaySwitcher"
    static let dismissedKey = "legacyLoginNoticeDismissed", migratedKey = "legacyDataMigrated"

    static func oldAppInstalled() -> Bool { !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: oldBundleID).isEmpty }
    static func shouldShow(defaults: UserDefaults, oldAppInstalled: Bool) -> Bool {
        !defaults.bool(forKey: dismissedKey) && (oldAppInstalled || defaults.bool(forKey: migratedKey))
    }
    static func dismiss(defaults: UserDefaults) { defaults.set(true, forKey: dismissedKey) }
    static func hasLegacyData(defaults: UserDefaults, legacyFolder: URL, oldDomain: String = oldBundleID) -> Bool {
        !(defaults.persistentDomain(forName: oldDomain) ?? [:]).isEmpty || FileManager.default.fileExists(atPath: legacyFolder.path)
    }

    @MainActor static func migrate(oldDomain: String = oldBundleID, newDomain: String, legacy: URL, destination: URL,
                                   defaults: UserDefaults = .standard) throws {
        let moved = try moveLegacyFolder(legacy: legacy, destination: destination)
        let firstRun = try LegacyMigration.run(oldDomain: oldDomain, newDomain: newDomain)
        if moved || (firstRun && hasLegacyData(defaults: defaults, legacyFolder: legacy, oldDomain: oldDomain)) {
            defaults.set(true, forKey: migratedKey)
        }
    }

    static func moveLegacyFolder(legacy: URL, destination: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path),
              !fm.fileExists(atPath: destination.appendingPathComponent("config.json").path) else { return false }
        guard fm.fileExists(atPath: destination.path) else {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: legacy, to: destination); return true
        }
        var moved = false
        for name in try fm.contentsOfDirectory(atPath: legacy.path)
        where !fm.fileExists(atPath: destination.appendingPathComponent(name).path) {
            try fm.moveItem(at: legacy.appendingPathComponent(name), to: destination.appendingPathComponent(name)); moved = true
        }
        return moved
    }
}
