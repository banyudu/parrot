import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let uid: String
    let name: String
    let deviceID: AudioDeviceID
    let isDefault: Bool
    var id: String { uid }
}

final class AudioRecorder {
    static let sampleRate: Double = 16_000

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var accumulatedSamples: [Float] = []
    private let sampleLock = NSLock()
    private let deviceQueue = DispatchQueue(label: "com.parrot.audio.watchdog", qos: .userInteractive)
    private var watchToken = 0
    private var activeDeviceID: AudioDeviceID = 0
    private var activeSampleRate: Double = 0
    private var silentStarts = 0
    private var isReopening = false
    private var preferredDeviceUID: String?
    private(set) var isRecording = false
    private(set) var level: Float = 0

    var onSamples: (([Float]) -> Void)?
    var onLost: (() -> Void)?

    private let monoFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    var sampleCount: Int {
        sampleLock.withLock { accumulatedSamples.count }
    }

    func samples(from start: Int = 0, to end: Int? = nil) -> [Float] {
        sampleLock.withLock {
            let stop = min(end ?? accumulatedSamples.count, accumulatedSamples.count)
            guard start >= 0, start < stop else { return [] }
            return Array(accumulatedSamples[start..<stop])
        }
    }

    func discardSamples() {
        sampleLock.withLock { accumulatedSamples.removeAll() }
    }

    func restoreSamples(_ restored: [Float]) {
        sampleLock.withLock { accumulatedSamples = restored }
    }

    func start(preferredDeviceUID: String? = nil, startupTrace trace: RecordingStartupTrace? = nil) throws {
        guard !isRecording else { return }

        sampleLock.lock()
        accumulatedSamples.removeAll()
        sampleLock.unlock()
        silentStarts = 0
        isReopening = false
        level = 0
        let trimmedUID = preferredDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferredDeviceUID = (trimmedUID?.isEmpty == false) ? trimmedUID : nil

        try openEngine(startupTrace: trace)
        isRecording = true
        startWatchdog()
    }

    private func openEngine(startupTrace trace: RecordingStartupTrace?) throws {
        teardownEngine()

        let eng = AVAudioEngine()
        trace?.mark("Audio engine created")
        let node = eng.inputNode
        trace?.mark("Microphone input node acquired")

        var selectedDeviceID = Self.defaultInputDeviceID()
        if let targetUID = preferredDeviceUID,
           let matched = Self.availableInputDevices().first(where: { $0.uid == targetUID }),
           let audioUnit = node.audioUnit {
            var devID = matched.deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status == noErr {
                selectedDeviceID = matched.deviceID
                trace?.mark("Pinned input device: \(matched.name)")
            } else {
                NSLog("[Rec] Failed to pin audio device %@ (OSStatus %d); falling back to default", matched.name, status)
            }
        }

        let hwFormat = node.outputFormat(forBus: 0)
        trace?.mark("Microphone format read (\(hwFormat.sampleRate) Hz, \(hwFormat.channelCount) channels)")

        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let conv = AVAudioConverter(from: hwFormat, to: monoFormat) else {
            throw NSError(
                domain: "AudioRecorder",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No valid microphone input format available"]
            )
        }
        trace?.mark("Audio converter created")
        converter = conv
        activeDeviceID = selectedDeviceID
        activeSampleRate = Self.inputSampleRate(of: activeDeviceID) ?? hwFormat.sampleRate

        // These flags are confined to this tap callback, never read on main.
        var receivedFirstBuffer = false
        var receivedFirstSamples = false
        node.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) {
            [weak self] buffer, _ in
            guard let self else { return }
            if !receivedFirstBuffer {
                receivedFirstBuffer = true
                let timestamp = ProcessInfo.processInfo.systemUptime
                // Keep logging off the audio thread; retain the arrival time.
                DispatchQueue.main.async { trace?.mark("First microphone buffer", at: timestamp) }
            }

            if let samples = buffer.floatChannelData?[0] {
                var sum: Float = 0
                let count = Int(buffer.frameLength)
                for i in 0..<count { sum += abs(samples[i]) }
                self.level = sum / max(Float(count), 1)
            }

            let ratio = 16000.0 / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: self.monoFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            conv.convert(to: outBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .haveData
                return buffer
            }
            if error != nil { return }

            let count = Int(outBuffer.frameLength)
            guard count > 0, let ptr = outBuffer.floatChannelData?[0] else { return }
            let samples16k = Array(UnsafeBufferPointer(start: ptr, count: count))
            if !receivedFirstSamples {
                receivedFirstSamples = true
                let timestamp = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async { trace?.mark("First converted audio samples", at: timestamp) }
            }
            self.sampleLock.lock()
            self.accumulatedSamples.append(contentsOf: samples16k)
            self.sampleLock.unlock()
            self.onSamples?(samples16k)
        }
        trace?.mark("Microphone tap installed")

        try eng.start()
        trace?.mark("Audio engine start returned")
        engine = eng
    }

    private func teardownEngine() {
        guard let eng = engine else { return }
        eng.stop()
        eng.inputNode.removeTap(onBus: 0)
        engine = nil
        converter = nil
    }

    /// Watches for microphone hot-plug, sample-rate changes, or wireless headset silent-start stalls.
    private func startWatchdog() {
        watchToken += 1
        let token = watchToken
        scheduleWatch(token: token, previousCount: sampleCount, since: Date())
    }

    private func scheduleWatch(token: Int, previousCount: Int, since: Date) {
        deviceQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                guard self.isRecording, self.watchToken == token, !self.isReopening else { return }
                let count = self.sampleCount
                if count > previousCount { self.silentStarts = 0 }

                let isSilentStall = count == previousCount
                    && self.silentStarts < 3
                    && Date().timeIntervalSince(since) > (1.0 + Double(self.silentStarts))
                let targetDevice: AudioDeviceID
                if let pinnedUID = self.preferredDeviceUID {
                    targetDevice = Self.availableInputDevices().first(where: { $0.uid == pinnedUID })?.deviceID
                        ?? Self.defaultInputDeviceID()
                } else {
                    targetDevice = Self.defaultInputDeviceID()
                }
                let currentRate = Self.inputSampleRate(of: targetDevice)
                let deviceChanged = targetDevice != 0 && self.activeDeviceID != 0 && targetDevice != self.activeDeviceID
                let rateChanged = currentRate != nil && self.activeSampleRate > 0 && currentRate != self.activeSampleRate

                if isSilentStall || deviceChanged || rateChanged {
                    if isSilentStall { self.silentStarts += 1 }
                    NSLog("[Rec] Microphone change/stall detected (silent=%d device=%d rate=%d); reopening",
                          isSilentStall ? 1 : 0, deviceChanged ? 1 : 0, rateChanged ? 1 : 0)
                    self.reopenEngine(token: token, attempt: 0)
                    return
                }
                self.scheduleWatch(token: token, previousCount: count, since: count > previousCount ? Date() : since)
            }
        }
    }

    private func reopenEngine(token: Int, attempt: Int) {
        guard isRecording, watchToken == token else { return }
        if (try? openEngine(startupTrace: nil)) != nil {
            isReopening = false
            scheduleWatch(token: token, previousCount: sampleCount, since: Date())
            return
        }
        guard attempt < 16 else {
            isReopening = false
            NSLog("[Rec] Microphone failed to recover after hot-plug")
            onLost?()
            return
        }
        isReopening = true
        deviceQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            DispatchQueue.main.async {
                self?.reopenEngine(token: token, attempt: attempt + 1)
            }
        }
    }

    func stopReturningSamples() -> [Float] {
        watchToken += 1
        isReopening = false
        teardownEngine()
        isRecording = false
        level = 0

        sampleLock.lock()
        let samples = accumulatedSamples
        accumulatedSamples.removeAll()
        sampleLock.unlock()
        return samples
    }

    func stop() -> URL? {
        let samples = stopReturningSamples()
        guard !samples.isEmpty else { return nil }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("parrot_\(UUID().uuidString).wav")
        guard let buffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        _ = samples.withUnsafeBufferPointer { ptr in
            memcpy(buffer.floatChannelData![0], ptr.baseAddress!, samples.count * MemoryLayout<Float>.size)
        }

        do {
            let file = try AVAudioFile(forWriting: url, settings: monoFormat.settings)
            try file.write(from: buffer)
            return url
        } catch {
            NSLog("[Rec] Failed to write audio file: %@", error.localizedDescription)
            return nil
        }
    }

    // MARK: - CoreAudio device queries

    static func availableInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else { return [] }

        let defaultID = defaultInputDeviceID()
        var result: [AudioInputDevice] = []
        for id in deviceIDs {
            guard hasInputChannels(deviceID: id),
                  let uid = stringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID: id, selector: kAudioObjectPropertyName) else {
                continue
            }
            result.append(AudioInputDevice(uid: uid, name: name, deviceID: id, isDefault: id == defaultID))
        }
        return result.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private static func hasInputChannels(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPtr) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.contains { $0.mNumberChannels > 0 }
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr, let cf = value?.takeRetainedValue() else { return nil }
        return cf as String
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : 0
    }

    private static func inputSampleRate(of deviceID: AudioDeviceID) -> Double? {
        guard deviceID != 0 else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var desc = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &desc)
        return status == noErr && desc.mSampleRate > 0 ? desc.mSampleRate : nil
    }
}
