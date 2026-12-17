import Foundation

struct InputLabel: Codable, Identifiable, Hashable {
    var code: UInt16
    var name: String
    var hidden: Bool = false
    var id: UInt16 { code }
}

struct DisplayConfig: Codable, Hashable {
    var key: String
    var productName: String
    var customName: String = ""
    var inputs: [InputLabel] = []
    var inputProtocol: InputProtocol?
    /// The port a plain (model) record's monitor was last seen on, so its name goes to the right twin when an
    /// identical one is there at the next launch. Nil in records saved before 1.0.
    var port: String?
    var displayName: String { customName.isEmpty ? productName : customName }
}

struct HotKey: Codable, Hashable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    var label: String

    /// The key and modifiers, without the label, so two presets with the same shortcut compare equal.
    struct Combo: Hashable {
        let keyCode: UInt32
        let carbonModifiers: UInt32
    }
    var combo: Combo { Combo(keyCode: keyCode, carbonModifiers: carbonModifiers) }

    /// The label in the app's language. It is saved with the English key name ("⌃Space"), so a shortcut recorded
    /// in one language reads right in another.
    var shownLabel: String {
        label.hasSuffix(HotKeyCenter.spaceName) ? label.dropLast(HotKeyCenter.spaceName.count) + String(localized: "Space") : label
    }
}

struct Preset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// Display key -> input code. Displays not listed are left alone.
    var targets: [String: UInt16] = [:]
    var hotKey: HotKey?
}

struct Config: Codable, Equatable {
    var displays: [String: DisplayConfig] = [:]
    var presets: [Preset] = []
}

/// Reads and writes `config.json`. Tests point it at a temporary folder.
struct ConfigStore {
    let directoryURL: URL
    var fileURL: URL { directoryURL.appendingPathComponent("config.json") }
    var exists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    init(directoryURL: URL = ConfigStore.defaultDirectoryURL) {
        self.directoryURL = directoryURL
    }

    static let productionBundleID = "de.sakros.EasyDisplaySwitcher"

    /// `~/Library/Application Support/EasyDisplaySwitcher`. Builds with another bundle ID (test copies such as
    /// `de.sakros.EasyDisplaySwitcher.updatetest`) use a folder named after their ID, so they never touch the
    /// real configuration.
    static var defaultDirectoryURL: URL {
        let base = URL.applicationSupportDirectory
        let id = Bundle.main.bundleIdentifier ?? productionBundleID
        return base.appendingPathComponent(id == productionBundleID ? "EasyDisplaySwitcher" : id, isDirectory: true)
    }

    /// Distinguish a missing configuration from a read failure. Preserve malformed files for recovery.
    func load() throws -> Config? {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        do {
            var config = try JSONDecoder().decode(Config.self, from: data)
            // SwiftUI needs unique, stable row identities even in hand-edited files.
            var ids = Set<UUID>()
            for i in config.presets.indices where !ids.insert(config.presets[i].id).inserted {
                config.presets[i].id = UUID()
            }
            for (key, var display) in config.displays {
                var codes = Set<UInt16>()
                display.key = key
                display.inputs.removeAll { !codes.insert($0.code).inserted }
                config.displays[key] = display
            }
            return config
        } catch {
            try FileManager.default.moveItem(at: fileURL, to: fileURL.appendingPathExtension("invalid-\(UUID())"))
            DDCDevice.log.error("Saved an invalid configuration for recovery: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func save(_ config: Config) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            DDCDevice.log.error("Couldn’t save the configuration: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

/// Serialize background writes and synchronous close/quit flushes. Failed writes stay dirty.
final class ConfigWriter {
    private let queue = DispatchQueue(label: "config.write", qos: .utility)
    private let save: (Config) -> Bool
    private var saved: Config

    init(saved: Config, save: @escaping (Config) -> Bool) {
        self.saved = saved
        self.save = save
    }

    func write(_ value: Config, flush: Bool) {
        let work = DispatchWorkItem {
            if self.saved != value, self.save(value) { self.saved = value }
        }
        if flush { queue.sync(execute: work) } else { queue.async(execute: work) }
    }
}
