import Foundation

struct InputLabel: Codable, Identifiable, Hashable {
    var code: UInt16; var name: String; var hidden: Bool = false
    var id: UInt16 { code }
}

struct DisplayConfig: Codable, Hashable {
    var key: String; var productName: String; var customName: String = ""
    var inputs: [InputLabel] = []; var inputProtocol: InputProtocol?; var port: String?
    var displayName: String { customName.isEmpty ? productName : customName }
}

struct HotKey: Codable, Hashable {
    var keyCode: UInt32; var carbonModifiers: UInt32; var label: String
    struct Combo: Hashable { let keyCode: UInt32; let carbonModifiers: UInt32 }
    var combo: Combo { Combo(keyCode: keyCode, carbonModifiers: carbonModifiers) }
    var shownLabel: String {
        label.hasSuffix(HotKeyCenter.spaceName) ? label.dropLast(HotKeyCenter.spaceName.count) + String(localized: "Space") : label
    }
}

struct Preset: Codable, Identifiable, Hashable {
    var id = UUID(); var name: String; var targets: [String: UInt16] = [:]; var hotKey: HotKey?
}

struct Config: Codable, Equatable {
    var displays: [String: DisplayConfig] = [:]; var presets: [Preset] = []
    /// The switching method set for each display key, for the scan. Gigabyte's is detected, never a pick.
    var chosenProtocols: [String: InputProtocol] { displays.compactMapValues { $0.inputProtocol == .gigabyte ? nil : $0.inputProtocol ?? .mccs } }
}

struct ConfigStore {
    let directoryURL: URL
    var fileURL: URL { directoryURL.appendingPathComponent("config.json") }
    var exists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }
    init(directoryURL: URL = ConfigStore.defaultDirectoryURL) { self.directoryURL = directoryURL }

    static let productionBundleID = "de.sakros.EasyDisplaySwitcher"
    static var defaultDirectoryURL: URL {
        let id = Bundle.main.bundleIdentifier ?? productionBundleID
        return URL.applicationSupportDirectory.appendingPathComponent(id == productionBundleID ? "EasyDisplaySwitcher" : id, isDirectory: true)
    }

    func load() throws -> Config? {
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch CocoaError.fileReadNoSuchFile { return nil }
        do {
            var config = try JSONDecoder().decode(Config.self, from: data), ids = Set<UUID>()
            for i in config.presets.indices where !ids.insert(config.presets[i].id).inserted { config.presets[i].id = UUID() }
            for (key, var display) in config.displays {
                var codes = Set<UInt16>(); display.key = key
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

    @discardableResult func save(_ config: Config) -> Bool {
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(config)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic); return true
        } catch {
            DDCDevice.log.error("Couldn’t save the configuration: \(error.localizedDescription, privacy: .public)"); return false
        }
    }
}

final class ConfigWriter {
    private let queue = DispatchQueue(label: "config.write", qos: .utility), save: (Config) -> Bool
    private var saved: Config
    init(saved: Config, save: @escaping (Config) -> Bool) { self.saved = saved; self.save = save }
    func write(_ value: Config, flush: Bool) {
        let work = DispatchWorkItem { if self.saved != value, self.save(value) { self.saved = value } }
        if flush { queue.sync(execute: work) } else { queue.async(execute: work) }
    }
}
