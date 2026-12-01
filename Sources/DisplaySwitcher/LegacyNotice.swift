import AppKit
import EasyKit

/// The old app ("Display Switcher", `com.philipp.DisplaySwitcher`) registered its own login item, which this
/// bundle can neither read nor remove. Until the user dismisses it, the panel asks them to turn Launch at login
/// on again and remove the old entry. This state is separate from EasyKit's migration marker, because users who
/// already ran an earlier de.sakros build have that marker set.
enum LegacyNotice {
    static let oldBundleID = "com.philipp.DisplaySwitcher"
    static let dismissedKey = "legacyLoginNoticeDismissed"
    /// Set when the first launch found the old app's preferences or configuration folder.
    static let migratedKey = "legacyDataMigrated"

    static func oldAppInstalled() -> Bool {
        !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: oldBundleID).isEmpty
    }

    static func shouldShow(defaults: UserDefaults, oldAppInstalled: Bool) -> Bool {
        guard !defaults.bool(forKey: dismissedKey) else { return false }
        return oldAppInstalled || defaults.bool(forKey: migratedKey)
    }

    static func dismiss(defaults: UserDefaults) {
        defaults.set(true, forKey: dismissedKey)
    }

    /// Whether the old app left anything to migrate: preferences in its domain or its configuration folder.
    static func hasLegacyData(defaults: UserDefaults, legacyFolder: URL, oldDomain: String = oldBundleID) -> Bool {
        let domain = defaults.persistentDomain(forName: oldDomain) ?? [:]
        return !domain.isEmpty || FileManager.default.fileExists(atPath: legacyFolder.path)
    }

    /// Moves the old app's preferences and configuration to `newDomain` and `destination`. The folder is checked on
    /// every launch, not only on the migration's first run: a launch that set EasyKit's marker but never saved a
    /// configuration (quit before the first scan) mustn't strand the old one. Records the notice when anything
    /// came over.
    @MainActor static func migrate(oldDomain: String = oldBundleID, newDomain: String, legacy: URL, destination: URL,
                        defaults: UserDefaults = .standard) throws {
        let hadLegacyData = hasLegacyData(defaults: defaults, legacyFolder: legacy, oldDomain: oldDomain)
        let moved = try moveLegacyFolder(legacy: legacy, destination: destination)
        let firstRun = try LegacyMigration.run(oldDomain: oldDomain, newDomain: newDomain)
        if moved || (firstRun && hadLegacyData) { defaults.set(true, forKey: migratedKey) }
    }

    /// Nothing when the new folder already has a configuration: both stay for recovery. Otherwise the old folder
    /// moves over, or, when the new folder exists without a configuration, the old files it doesn't have do.
    /// Returns whether anything moved.
    static func moveLegacyFolder(legacy: URL, destination: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path),
              !fm.fileExists(atPath: destination.appendingPathComponent("config.json").path) else { return false }
        guard fm.fileExists(atPath: destination.path) else {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: legacy, to: destination)
            return true
        }
        var moved = false
        for name in try fm.contentsOfDirectory(atPath: legacy.path)
        where !fm.fileExists(atPath: destination.appendingPathComponent(name).path) {
            try fm.moveItem(at: legacy.appendingPathComponent(name), to: destination.appendingPathComponent(name))
            moved = true
        }
        return moved
    }
}
