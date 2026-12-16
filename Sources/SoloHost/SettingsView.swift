import SwiftUI

final class SettingsModel: ObservableObject {
    @Published var draft = HostSettings()
    @Published var devices: [AudioDevice] = []
    @Published var plugins: [PluginID] = []
    @Published var status = ""
    @Published var inputLevel: Float = 0
    @Published var outputLevel: Float = 0
    @Published var levelNote = ""
    var onApply: (HostSettings) -> Void = { _ in }

    var inputDevices: [AudioDevice] { devices.filter { $0.inputChannels > 0 } }
    var outputDevices: [AudioDevice] { devices.filter { $0.outputChannels > 0 } }

    var inputChannelOptions: [ChannelSelection] {
        ChannelSelection.options(channelCount: devices.first { $0.uid == draft.inputDeviceUID }?.inputChannels ?? 0)
    }

    var outputChannelOptions: [ChannelSelection] {
        ChannelSelection.options(channelCount: devices.first { $0.uid == draft.outputDeviceUID }?.outputChannels ?? 0)
    }

    var inputDevice: Binding<String?> {
        Binding(get: { self.draft.inputDeviceUID }, set: { uid in
            self.draft.inputDeviceUID = uid
            // A guitar is usually plugged into the first input.
            self.draft.inputChannels = ChannelSelection(first: 0, second: nil)
        })
    }

    var outputDevice: Binding<String?> {
        Binding(get: { self.draft.outputDeviceUID }, set: { uid in
            self.draft.outputDeviceUID = uid
            let count = self.devices.first { $0.uid == uid }?.outputChannels ?? 0
            self.draft.outputChannels = ChannelSelection(first: 0, second: count > 1 ? 1 : nil)
        })
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    private let bufferSizes = [32, 64, 128, 256, 512, 1024]
    private let sampleRates: [Double] = [0, 44100, 48000, 88200, 96000]

    var body: some View {
        Form {
            Section("Plugin") {
                Picker("Plugin", selection: $model.draft.plugin) {
                    Text("None").tag(PluginID?.none)
                    ForEach(model.plugins) { Text($0.name).tag(PluginID?.some($0)) }
                }
            }

            Section {
                Picker("Device", selection: model.inputDevice) {
                    Text("None").tag(String?.none)
                    ForEach(model.inputDevices) { Text($0.name).tag(String?.some($0.uid)) }
                }
                Picker("Channel", selection: $model.draft.inputChannels) {
                    ForEach(model.inputChannelOptions, id: \.self) { option in
                        Text(option.isStereo ? "\(option.label) (stereo)" : option.label).tag(option)
                    }
                }
                .disabled(model.draft.inputDeviceUID == nil)
            } header: {
                Text("Input")
            } footer: {
                Text("Pick one channel for a guitar. A pair sends stereo into the plugin.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Output") {
                Picker("Device", selection: model.outputDevice) {
                    Text("None").tag(String?.none)
                    ForEach(model.outputDevices) { Text($0.name).tag(String?.some($0.uid)) }
                }
                Picker("Channels", selection: $model.draft.outputChannels) {
                    ForEach(model.outputChannelOptions, id: \.self) { option in
                        Text(option.isStereo ? "\(option.label) (stereo)" : "\(option.label) (mono)").tag(option)
                    }
                }
                .disabled(model.draft.outputDeviceUID == nil)
            }

            Section {
                Picker("Buffer size", selection: $model.draft.bufferSize) {
                    ForEach(bufferSizes, id: \.self) { Text("\($0) samples").tag($0) }
                }
                Picker("Sample rate", selection: $model.draft.sampleRate) {
                    ForEach(sampleRates, id: \.self) { rate in
                        Text(rate == 0 ? "Device setting" : "\(Int(rate)) Hz").tag(rate)
                    }
                }
            } header: {
                Text("Latency")
            } footer: {
                Text("Smaller buffers lower the delay. If you hear clicks, pick a larger one.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                LevelRow(title: "Input", level: model.inputLevel)
                LevelRow(title: "Plugin output", level: model.outputLevel)
            } header: {
                Text("Levels")
            } footer: {
                if !model.levelNote.isEmpty {
                    Text(model.levelNote).font(.caption).foregroundStyle(.orange)
                }
            }

            Section {
                HStack {
                    Text(model.status).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply") { model.onApply(model.draft) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize()
    }
}

/// A peak meter from -60 dBFS to 0 dBFS.
struct LevelRow: View {
    let title: String
    let level: Float

    private var db: Float { level > 0 ? 20 * log10(level) : -100 }

    var body: some View {
        LabeledContent(title) {
            HStack {
                // A plain bar: ProgressView animates its changes, which makes a meter lag.
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.2))
                        Capsule().fill(db > -1 ? Color.red : Color.green)
                            .frame(width: geo.size.width * CGFloat(max(0, min(1, (db + 60) / 60))))
                    }
                }
                .frame(width: 180, height: 6)
                .transaction { $0.animation = nil }
                Text(db <= -100 ? "silent" : String(format: "%.0f dB", db))
                    .font(.caption.monospacedDigit())
                    .frame(width: 50, alignment: .trailing)
            }
        }
    }
}
