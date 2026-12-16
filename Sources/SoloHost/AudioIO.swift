import Accelerate
import AudioToolbox
import AVFoundation
import CoreAudio

struct AudioIOError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
    init(_ what: String, _ status: OSStatus) { self.message = "\(what) failed (\(status))" }
}

/// Drives the plugin from one Core Audio device: reads the chosen input channels,
/// runs the plugin, and writes its output to the chosen output channels.
final class AudioIO {
    private(set) var isRunning = false
    private(set) var statusText = "Audio is off"

    private var unit: AudioUnit?
    private var aggregateID: AudioDeviceID?
    private var context: RenderContext?

    static let maxFrames = 4096

    func start(settings: HostSettings, plugin: PluginHost) throws {
        stop()
        do {
            try startUnchecked(settings: settings, plugin: plugin)
        } catch {
            stop()
            statusText = error.localizedDescription
            throw error
        }
    }

    private func startUnchecked(settings: HostSettings, plugin: PluginHost) throws {
        guard let output = AudioDevices.device(uid: settings.outputDeviceUID) else {
            throw AudioIOError("Choose an output device")
        }
        let input = AudioDevices.device(uid: settings.inputDeviceUID)

        // Pick the device the audio unit will run on, and where our channels sit on it.
        var deviceID = output.id
        var outputOffset = 0
        if let input, input.uid != output.uid {
            guard let agg = AudioDevices.createAggregate(inputUID: input.uid, outputUID: output.uid) else {
                throw AudioIOError("Could not combine \(input.name) and \(output.name)")
            }
            aggregateID = agg
            deviceID = agg
            outputOffset = input.outputChannels
        }

        if settings.sampleRate > 0 { AudioDevices.setSampleRate(deviceID, settings.sampleRate) }
        AudioDevices.setBufferSize(deviceID, UInt32(settings.bufferSize))
        let sampleRate = AudioDevices.sampleRate(deviceID)
        guard sampleRate > 0 else { throw AudioIOError("The device reports no sample rate") }

        let deviceIn = input == nil ? 0 : AudioDevices.channelCount(deviceID, scope: kAudioObjectPropertyScopeInput)
        let deviceOut = AudioDevices.channelCount(deviceID, scope: kAudioObjectPropertyScopeOutput)
        guard deviceOut > 0 else { throw AudioIOError("\(output.name) has no output channels") }

        let (pluginIn, pluginOut) = try plugin.configure(
            sampleRate: sampleRate, stereoInput: settings.inputChannels.isStereo)

        let ctx = RenderContext(
            deviceInputs: deviceIn,
            pluginInputs: pluginIn,
            pluginOutputs: pluginOut,
            inputRoute: input == nil ? [] : [settings.inputChannels.first, settings.inputChannels.second].compactMap { $0 },
            outputRoute: [settings.outputChannels.first, settings.outputChannels.second].compactMap { $0 }
                .map { $0 + outputOffset },
            pluginUnit: plugin.avUnit.audioUnit)

        // Feed the plugin through the Audio Unit C API. The AUAudioUnit render block does not
        // connect the input of v2 plugins such as Helix, which then fail with "no connection".
        var feed = AURenderCallbackStruct(
            inputProc: pluginInputCallback, inputProcRefCon: Unmanaged.passUnretained(ctx).toOpaque())
        let feedStatus = AudioUnitSetProperty(ctx.pluginUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                              0, &feed, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        if pluginIn > 0 && feedStatus != noErr { throw AudioIOError("Connecting the plugin input", feedStatus) }
        self.context = ctx

        let unit = try makeOutputUnit(deviceID: deviceID, sampleRate: sampleRate,
                                      inputs: deviceIn, outputs: deviceOut, context: ctx)
        ctx.unit = unit
        self.unit = unit

        var status = AudioUnitInitialize(unit)
        guard status == noErr else { throw AudioIOError("Starting the audio device", status) }
        status = AudioOutputUnitStart(unit)
        guard status == noErr else { throw AudioIOError("Starting the audio device", status) }

        isRunning = true
        let frames = AudioDevices.bufferSize(deviceID)
        let ms = Double(frames) / sampleRate * 1000
        statusText = String(format: "Running at %.0f Hz, %d samples (%.1f ms per buffer)", sampleRate, frames, ms)
    }

    /// Peak levels since the last call, and the last input read status. For the meters.
    func takePeaks() -> (input: Float, output: Float, inputStatus: OSStatus) {
        guard let context else { return (0, 0, 0) }
        let peaks = (context.inputPeak, context.outputPeak, context.inputStatus)
        context.inputPeak = 0
        context.outputPeak = 0
        return peaks
    }

    var debugText: String {
        guard let c = context else { return "no context" }
        return "plugin status \(c.pluginStatus), pulls \(c.pullCount), input status \(c.inputStatus), route in \(c.inputRoute) out \(c.outputRoute), plugin in \(c.pluginInputBuffers.count) out \(c.pluginOutputBuffers.count)"
    }

    func stop() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        if let context {
            var none = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
            AudioUnitSetProperty(context.pluginUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                 0, &none, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        context = nil
        if let aggregateID { AudioDevices.destroyAggregate(aggregateID) }
        aggregateID = nil
        isRunning = false
        statusText = "Audio is off"
    }

    private func makeOutputUnit(deviceID: AudioDeviceID, sampleRate: Double, inputs: Int, outputs: Int,
                                context: RenderContext) throws -> AudioUnit {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw AudioIOError("No audio output unit") }
        var maybeUnit: AudioUnit?
        let status = AudioComponentInstanceNew(component, &maybeUnit)
        guard status == noErr, let unit = maybeUnit else { throw AudioIOError("Creating the audio unit", status) }

        func set<T>(_ prop: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
                    _ value: T, _ what: String) throws {
            var v = value
            let st = AudioUnitSetProperty(unit, prop, scope, element, &v, UInt32(MemoryLayout<T>.size))
            if st != noErr {
                AudioComponentInstanceDispose(unit)
                throw AudioIOError(what, st)
            }
        }

        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(inputs > 0 ? 1 : 0), "Enabling input")
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1), "Enabling output")
        try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, deviceID, "Selecting the device")
        try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(Self.maxFrames), "Setting max frames")
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                Self.floatFormat(sampleRate, outputs), "Setting the output format")
        if inputs > 0 {
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                    Self.floatFormat(sampleRate, inputs), "Setting the input format")
        }
        let callback = AURenderCallbackStruct(
            inputProc: renderCallback, inputProcRefCon: Unmanaged.passUnretained(context).toOpaque())
        try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, callback, "Installing the render callback")
        return unit
    }

    private static func floatFormat(_ rate: Double, _ channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    }
}

private let renderCallback: AURenderCallback = { refCon, flags, timeStamp, _, frames, ioData in
    let ctx = Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue()
    return ctx.render(flags: flags, timeStamp: timeStamp, frames: frames, output: ioData)
}

private let pluginInputCallback: AURenderCallback = { refCon, _, _, _, frames, ioData in
    let ctx = Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue()
    return ctx.fillPluginInput(frames: frames, list: ioData)
}

/// Everything the real-time audio thread touches. All buffers are allocated up front.
private final class RenderContext {
    var unit: AudioUnit?
    let inputRoute: [Int]
    let outputRoute: [Int]
    let pluginUnit: AudioUnit

    let deviceInputList: UnsafeMutableAudioBufferListPointer
    let deviceInputBuffers: [UnsafeMutablePointer<Float>]
    let pluginInputBuffers: [UnsafeMutablePointer<Float>]
    let pluginOutputList: UnsafeMutableAudioBufferListPointer
    let pluginOutputBuffers: [UnsafeMutablePointer<Float>]

    // Written on the audio thread, read by the meters. A torn read only affects a meter.
    var inputPeak: Float = 0
    var outputPeak: Float = 0
    var inputStatus: OSStatus = 0
    var pluginStatus: OSStatus = 0
    var pullCount = 0

    init(deviceInputs: Int, pluginInputs: Int, pluginOutputs: Int,
         inputRoute: [Int], outputRoute: [Int], pluginUnit: AudioUnit) {
        let n = AudioIO.maxFrames
        func alloc() -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        self.inputRoute = inputRoute.filter { $0 < deviceInputs }
        self.outputRoute = outputRoute
        self.pluginUnit = pluginUnit
        deviceInputBuffers = (0..<deviceInputs).map { _ in alloc() }
        deviceInputList = AudioBufferList.allocate(maximumBuffers: max(deviceInputs, 1))
        pluginInputBuffers = (0..<max(pluginInputs, 1)).map { _ in alloc() }
        pluginOutputBuffers = (0..<pluginOutputs).map { _ in alloc() }
        pluginOutputList = AudioBufferList.allocate(maximumBuffers: pluginOutputs)
    }

    /// Called by the plugin when it wants its input for the current cycle.
    func fillPluginInput(frames: UInt32, list: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        pullCount &+= 1
        guard let list, Int(frames) <= AudioIO.maxFrames else { return noErr }
        let abl = UnsafeMutableAudioBufferListPointer(list)
        let bytes = Int(frames) * MemoryLayout<Float>.size
        for i in 0..<abl.count {
            let src = pluginInputBuffers[min(i, pluginInputBuffers.count - 1)]
            if let dst = abl[i].mData {
                memcpy(dst, src, bytes)
            } else {
                abl[i].mData = UnsafeMutableRawPointer(src)
            }
            abl[i].mDataByteSize = UInt32(bytes)
        }
        return noErr
    }

    deinit {
        (deviceInputBuffers + pluginInputBuffers + pluginOutputBuffers).forEach { $0.deallocate() }
        free(deviceInputList.unsafeMutablePointer)
        free(pluginOutputList.unsafeMutablePointer)
    }

    func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, timeStamp: UnsafePointer<AudioTimeStamp>,
                frames: UInt32, output: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let output else { return noErr }
        let out = UnsafeMutableAudioBufferListPointer(output)
        for buf in out { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }

        let n = Int(frames)
        guard n <= AudioIO.maxFrames, let unit else { return noErr }
        let bytes = n * MemoryLayout<Float>.size

        // 1. Read the device's input channels.
        var haveInput = false
        if !deviceInputBuffers.isEmpty && !inputRoute.isEmpty {
            for i in 0..<deviceInputBuffers.count {
                deviceInputList[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes),
                                                 mData: UnsafeMutableRawPointer(deviceInputBuffers[i]))
            }
            inputStatus = AudioUnitRender(unit, flags, timeStamp, 1, frames, deviceInputList.unsafeMutablePointer)
            haveInput = inputStatus == noErr
        }

        // 2. Copy the chosen channels into the plugin's input.
        for (i, dst) in pluginInputBuffers.enumerated() {
            if haveInput {
                let src = deviceInputBuffers[inputRoute[min(i, inputRoute.count - 1)]]
                memcpy(dst, src, bytes)
            } else {
                memset(dst, 0, bytes)
            }
        }

        var peak: Float = 0
        for buf in pluginInputBuffers { var p: Float = 0; vDSP_maxmgv(buf, 1, &p, vDSP_Length(n)); peak = max(peak, p) }
        inputPeak = max(inputPeak, peak)

        // 3. Run the plugin.
        for i in 0..<pluginOutputBuffers.count {
            pluginOutputList[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes),
                                              mData: UnsafeMutableRawPointer(pluginOutputBuffers[i]))
        }
        var pluginFlags = AudioUnitRenderActionFlags()
        let status = AudioUnitRender(pluginUnit, &pluginFlags, timeStamp, 0, frames, pluginOutputList.unsafeMutablePointer)
        pluginStatus = status
        guard status == noErr else { return noErr }
        peak = 0
        for buf in pluginOutputList {
            guard let d = buf.mData else { continue }
            var p: Float = 0
            vDSP_maxmgv(d.assumingMemoryBound(to: Float.self), 1, &p, vDSP_Length(n))
            peak = max(peak, p)
        }
        outputPeak = max(outputPeak, peak)

        // 4. Write the plugin's output to the chosen channels.
        let pluginOut = pluginOutputList.count
        guard pluginOut > 0, !outputRoute.isEmpty else { return noErr }
        if outputRoute.count == 1 {
            // Mono output: average the plugin's channels.
            guard outputRoute[0] < out.count, let d = out[outputRoute[0]].mData else { return noErr }
            let dst = d.assumingMemoryBound(to: Float.self)
            let gain = 1 / Float(pluginOut)
            for c in 0..<pluginOut {
                guard let s = pluginOutputList[c].mData else { continue }
                let src = s.assumingMemoryBound(to: Float.self)
                for f in 0..<n { dst[f] += src[f] * gain }
            }
        } else {
            for (i, channel) in outputRoute.enumerated() {
                guard channel < out.count, let d = out[channel].mData,
                      let s = pluginOutputList[min(i, pluginOut - 1)].mData else { continue }
                memcpy(d, s, bytes)
            }
        }
        return noErr
    }
}
