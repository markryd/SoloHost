import AppKit
import AudioToolbox
import AudioToolbox.AUCocoaUIView
import AVFoundation
import CoreAudioKit

/// Loads one Audio Unit, sets its channel layout, and provides its editor view.
final class PluginHost {
    let id: PluginID
    let avUnit: AVAudioUnit
    var audioUnit: AUAudioUnit { avUnit.auAudioUnit }
    private(set) var viewController: NSViewController?

    private init(id: PluginID, avUnit: AVAudioUnit) {
        self.id = id
        self.avUnit = avUnit
    }

    /// All installed effect plugins.
    static func installedEffects() -> [PluginID] {
        let manager = AVAudioUnitComponentManager.shared()
        let types = [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]
        return types.flatMap { type -> [AVAudioUnitComponent] in
            let desc = AudioComponentDescription(componentType: type, componentSubType: 0,
                                                 componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
            return manager.components(matching: desc)
        }
        .map { c in
            let d = c.audioComponentDescription
            return PluginID(type: d.componentType, subType: d.componentSubType,
                            manufacturer: d.componentManufacturer, name: "\(c.manufacturerName): \(c.name)")
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func load(_ id: PluginID, completion: @escaping (Result<PluginHost, Error>) -> Void) {
        AVAudioUnit.instantiate(with: id.componentDescription, options: []) { unit, error in
            DispatchQueue.main.async {
                guard let unit else {
                    completion(.failure(error ?? AudioIOError("Could not load \(id.name)")))
                    return
                }
                let host = PluginHost(id: id, avUnit: unit)
                // Allocate once so the plugin is initialised before we restore its state.
                _ = try? host.configure(sampleRate: 48000, stereoInput: false)
                if let state = PluginStateStore.load(for: id) {
                    host.audioUnit.fullState = state
                }
                completion(.success(host))
            }
        }
    }

    func saveState() {
        if let state = audioUnit.fullState { PluginStateStore.save(state, for: id) }
    }

    /// Sets the plugin's bus formats and allocates it. Returns the input and output channel counts used.
    func configure(sampleRate: Double, stereoInput: Bool) throws -> (Int, Int) {
        let au = audioUnit
        if au.renderResourcesAllocated { au.deallocateRenderResources() }
        au.maximumFramesToRender = AUAudioFrameCount(AudioIO.maxFrames)

        let hasInput = au.inputBusses.count > 0
        let wanted: [(Int, Int)] = stereoInput ? [(2, 2), (2, 1), (1, 2), (1, 1)] : [(1, 2), (1, 1), (2, 2), (2, 1)]
        var lastError: Error = AudioIOError("\(id.name) does not accept mono or stereo audio")
        for (inCh, outCh) in wanted where supports(inCh, outCh) {
            do {
                if hasInput { try au.inputBusses[0].setFormat(Self.format(sampleRate, inCh)) }
                try au.outputBusses[0].setFormat(Self.format(sampleRate, outCh))
                try au.allocateRenderResources()
                return (hasInput ? inCh : 0, outCh)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func supports(_ inCh: Int, _ outCh: Int) -> Bool {
        guard let caps = audioUnit.channelCapabilities, caps.count >= 2 else { return true }
        for i in stride(from: 0, to: caps.count - 1, by: 2) {
            let a = caps[i].intValue, b = caps[i + 1].intValue
            switch (a, b) {
            case (-1, -1): if inCh == outCh { return true }
            case _ where a < 0 && b < 0: return true
            case _ where a < 0: if outCh == b { return true }
            case _ where b < 0: if inCh == a { return true }
            default: if inCh == a && outCh == b { return true }
            }
        }
        return false
    }

    private static func format(_ rate: Double, _ channels: Int) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))!
    }

    // MARK: Editor view

    func requestView(completion: @escaping (NSView?) -> Void) {
        audioUnit.requestViewController { [weak self] vc in
            DispatchQueue.main.async {
                guard let self else { return completion(nil) }
                if let vc {
                    self.viewController = vc
                    let view = vc.view
                    if view.frame.size == .zero, vc.preferredContentSize != .zero {
                        view.setFrameSize(vc.preferredContentSize)
                    }
                    completion(view)
                } else {
                    completion(self.cocoaView())
                }
            }
        }
    }

    /// Fallback for older plugins that publish a Cocoa view factory instead of a view controller.
    private func cocoaView() -> NSView? {
        let unit = avUnit.audioUnit
        var size: UInt32 = 0
        var writable: DarwinBoolean = false
        guard AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, &writable) == noErr,
              size >= UInt32(MemoryLayout<AudioUnitCocoaViewInfo>.size) else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioUnitCocoaViewInfo>.alignment)
        defer { raw.deallocate() }
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, raw, &size) == noErr
        else { return nil }
        let info = raw.assumingMemoryBound(to: AudioUnitCocoaViewInfo.self).pointee
        let bundleURL = info.mCocoaAUViewBundleLocation.takeRetainedValue() as URL
        let className = info.mCocoaAUViewClass.takeRetainedValue() as String
        guard let bundle = Bundle(url: bundleURL), bundle.load(),
              let cls = bundle.classNamed(className) as? NSObject.Type,
              let factory = cls.init() as? AUCocoaUIBase else { return nil }
        return factory.uiView(forAudioUnit: unit, with: NSSize(width: 800, height: 600))
    }
}
