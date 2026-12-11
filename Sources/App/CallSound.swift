import Accelerate
import CoreAudio
import Foundation
import OSLog

/// Hears whether somebody speaks in the call, so the Away avatar can nod along. It reads the
/// loudness of the sound this Mac plays, never a microphone, and keeps no sound. macOS asks the
/// person once; without that permission, or before macOS 14.2, it hears silence.
///
/// Listens for as long as it exists.
final class CallSound: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.lockedgaze.app.call-sound", qos: .utility)
    private let lock = NSLock()
    private var rhythm: SpeechRhythm
    private let tap = Tap()
    /// Used only on the sound queue.
    private var heard = false

    init(settings: SpeechRhythm.Settings = .init()) {
        rhythm = SpeechRhythm(settings: settings)
        // Starting may wait for the person's answer, so it never holds the caller up.
        queue.async { [weak self] in self?.listen(tries: 20) }
    }
    /// macOS does not say whether the person has allowed this: until then there is only silence,
    /// and a tap made before the answer may stay silent. So it starts again until it hears something.
    private func listen(tries: Int) {
        guard #available(macOS 14.2, *), !heard, tries > 0 else { return }
        tap.stop()
        tap.start(on: queue) { [weak self] level, seconds in
            guard let self else { return }
            if level > 0 { self.heard = true }
            self.lock.lock(); defer { self.lock.unlock() }
            self.rhythm.add(level: level, seconds: seconds)
        }
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in self?.listen(tries: tries - 1) }
    }
    deinit { queue.async { [tap] in if #available(macOS 14.2, *) { tap.stop() } } }

    var hearing: AvatarMotion.Hearing {
        lock.lock(); defer { lock.unlock() }
        return .init(speaking: rhythm.speaking, phrases: rhythm.phrases)
    }

    /// The Core Audio objects, used only on the sound queue.
    private final class Tap: @unchecked Sendable {
        private var tap = AudioObjectID(kAudioObjectUnknown), device = AudioObjectID(kAudioObjectUnknown)
        private var callback: AudioDeviceIOProcID?

        @available(macOS 14.2, *)
        func start(on queue: DispatchQueue, heard: @escaping (Double, Double) -> Void) {
            let log = Logger(subsystem: CameraContract.appID, category: "Away")
            func failed(_ step: String, _ status: OSStatus) {
                log.notice("Call sound is not available: \(step, privacy: .public) \(status)")
                stop()
            }
            let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
            description.name = "Locked Gaze Away"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            var status = AudioHardwareCreateProcessTap(description, &tap)
            guard status == noErr else { return failed("tap", status) }
            var format = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format)
            guard status == noErr, format.mSampleRate > 0, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
                return failed("format", status)
            }
            // Only the tap, no real device: a headset in it could switch to its call quality.
            let parts: [String: Any] = [kAudioAggregateDeviceNameKey: "Locked Gaze Away", kAudioAggregateDeviceUIDKey: UUID().uuidString,
                                        kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
                                        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]]
            status = AudioHardwareCreateAggregateDevice(parts as CFDictionary, &device)
            guard status == noErr else { return failed("device", status) }
            let rate = format.mSampleRate
            status = AudioDeviceCreateIOProcIDWithBlock(&callback, device, queue) { _, input, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard let first = buffers.first, let data = first.mData, first.mNumberChannels > 0 else { return }
                let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
                guard count > 0 else { return }
                var level: Float = 0
                vDSP_rmsqv(data.assumingMemoryBound(to: Float.self), 1, &level, vDSP_Length(count))
                heard(Double(level), Double(count / Int(first.mNumberChannels)) / rate)
            }
            guard status == noErr, let callback else { return failed("callback", status) }
            status = AudioDeviceStart(device, callback)
            guard status == noErr else { return failed("start", status) }
            log.notice("Away listens to the call's loudness")
        }

        @available(macOS 14.2, *)
        func stop() {
            if device != kAudioObjectUnknown {
                if let callback { AudioDeviceStop(device, callback); AudioDeviceDestroyIOProcID(device, callback) }
                AudioHardwareDestroyAggregateDevice(device)
            }
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            callback = nil; device = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
