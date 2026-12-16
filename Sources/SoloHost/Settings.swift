import AudioToolbox
import Foundation

/// Identifies an Audio Unit by its four-character codes.
struct PluginID: Codable, Hashable, Identifiable {
    var type: UInt32
    var subType: UInt32
    var manufacturer: UInt32
    var name: String

    var id: String { key }

    /// A stable string used for file names, for example "aumf-6C63-LSIX".
    var key: String { "\(fourCC(type))-\(fourCC(subType))-\(fourCC(manufacturer))" }

    var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: type, componentSubType: subType,
            componentManufacturer: manufacturer, componentFlags: 0, componentFlagsMask: 0)
    }

    static func == (a: PluginID, b: PluginID) -> Bool { a.key == b.key }
    func hash(into h: inout Hasher) { h.combine(key) }
}

func fourCC(_ v: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) }
    return String(bytes: bytes, encoding: .macOSRoman) ?? String(v)
}

/// One channel, or a pair of channels, on an audio device. Indices start at 0.
struct ChannelSelection: Codable, Hashable {
    var first: Int
    var second: Int?

    var isStereo: Bool { second != nil }

    var label: String {
        if let second { return "\(first + 1) + \(second + 1)" }
        return "\(first + 1)"
    }

    /// Mono choices first, then consecutive pairs.
    static func options(channelCount: Int) -> [ChannelSelection] {
        let mono = (0..<channelCount).map { ChannelSelection(first: $0, second: nil) }
        let pairs = stride(from: 0, to: channelCount - 1, by: 2).map {
            ChannelSelection(first: $0, second: $0 + 1)
        }
        return mono + pairs
    }
}

struct HostSettings: Codable, Equatable {
    var plugin: PluginID?
    var inputDeviceUID: String?
    var outputDeviceUID: String?
    var inputChannels = ChannelSelection(first: 0, second: nil)
    var outputChannels = ChannelSelection(first: 0, second: 1)
    var bufferSize = 128
    /// 0 means "leave the device at its current rate".
    var sampleRate: Double = 0

    private static let defaultsKey = "settings"

    static func load() -> HostSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(HostSettings.self, from: data)
        else { return HostSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Saves and restores the plugin's own state (its presets and current tone).
enum PluginStateStore {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SoloHost", isDirectory: true)
    }

    static func url(for plugin: PluginID) -> URL {
        directory.appendingPathComponent("\(plugin.key).plist")
    }

    static func load(for plugin: PluginID) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url(for: plugin)) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    static func save(_ state: [String: Any], for plugin: PluginID) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
            try data.write(to: url(for: plugin), options: .atomic)
        } catch {
            hostLog("Could not save plugin state: \(error)")
        }
    }
}

/// Appends a line to ~/Library/Logs/SoloHost.log.
func hostLog(_ message: String) {
    NSLog("SoloHost: %@", message)
    let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/SoloHost.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}
