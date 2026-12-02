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

struct Config: Codable {
    var displays: [String: DisplayConfig] = [:]
    var presets: [Preset] = []

    /// The switching methods the user picked, by display key. Only LG's is a pick: standard is the default and
    /// Gigabyte's is detected.
    var chosenProtocols: [String: InputProtocol] {
        displays.compactMapValues { $0.inputProtocol == .lg ? .lg : nil }
    }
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
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let id = Bundle.main.bundleIdentifier ?? productionBundleID
        return base.appendingPathComponent(id == productionBundleID ? "EasyDisplaySwitcher" : id, isDirectory: true)
    }

    func load() -> Config {
        guard let data = try? Data(contentsOf: fileURL),
              let config = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return config
    }

    func save(_ config: Config) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DDCDevice.log.error("Couldn’t save the configuration: \(error.localizedDescription, privacy: .public)")
        }
    }
}
