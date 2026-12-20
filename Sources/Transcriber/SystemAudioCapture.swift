import AVFoundation
import CoreAudio

/// Captures everything the Mac plays (minus this app) through a Core Audio process tap.
/// Requires macOS 14.4+ and the "System Audio Recording" permission (no Screen Recording needed).
final class SystemAudioCapture: AudioCapture {
    enum CaptureError: LocalizedError {
        case coreAudio(String, OSStatus)
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case let .coreAudio(step, status): return "\(step) failed (OSStatus \(status))."
            case .unsupportedFormat: return "The system audio tap returned an unsupported audio format."
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var rateListener: AudioObjectPropertyListenerBlock?
    private static var rateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private let ioQueue = DispatchQueue(label: "Transcriber.SystemAudioCapture", qos: .userInitiated)

    /// `onBuffer` runs on a background queue. The buffer is only valid for the duration of the call.
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        stop()
        do {
            let ownProcess = try? Self.processObjectID(for: getpid())
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcess.map { [$0] } ?? [])
            description.uuid = UUID()
            description.name = "Transcriber System Audio Tap"
            description.isPrivate = true
            description.muteBehavior = .unmuted

            try check(AudioHardwareCreateProcessTap(description, &tapID), "Creating the system audio tap")

            let tapDescription = try Self.readProperty(tapID, kAudioTapPropertyFormat, as: AudioStreamBasicDescription())

            // The aggregate device provides the clock; its main sub-device is the current output device.
            let outputUID = try Self.defaultOutputDeviceUID()
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Transcriber Tap",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ]],
            ]
            try check(AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID),
                      "Creating the aggregate audio device")

            // The tap reports its own rate (usually 48 kHz), but its samples arrive at the aggregate device's clock,
            // which is the output device's: 16 kHz for a Bluetooth headset in call mode. Labelling those samples
            // with the tap's rate made recordings play 3× too fast and fed Whisper distorted audio.
            let aggregate = aggregateID
            func currentFormat() -> AVAudioFormat? {
                let rate = (try? Self.readProperty(aggregate, kAudioDevicePropertyNominalSampleRate, as: Float64(0))) ?? 0
                var description = tapDescription
                if rate > 0 { description.mSampleRate = rate }
                return AVAudioFormat(streamDescription: &description)
            }
            guard let initialFormat = currentFormat() else { throw CaptureError.unsupportedFormat }
            // Read and replaced only on `ioQueue` once capture runs (the headset can switch modes mid-recording).
            let format = FormatBox(initialFormat)
            let listener: AudioObjectPropertyListenerBlock = { _, _ in
                if let updated = currentFormat() { format.value = updated }
            }
            var rateAddress = Self.rateAddress
            try check(AudioObjectAddPropertyListenerBlock(aggregateID, &rateAddress, ioQueue, listener),
                      "Watching the audio sample rate")
            rateListener = listener

            try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, ioQueue) { _, inputData, _, _, _ in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format.value, bufferListNoCopy: inputData,
                                                    deallocator: nil) else { return }
                onBuffer(buffer)
            }, "Registering the audio callback")

            try check(AudioDeviceStart(aggregateID, ioProcID), "Starting audio capture")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let rateListener {
                var rateAddress = Self.rateAddress
                AudioObjectRemovePropertyListenerBlock(aggregateID, &rateAddress, ioQueue, rateListener)
            }
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        rateListener = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { stop() }

    // MARK: - Core Audio helpers

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw CaptureError.coreAudio(step, status) }
    }

    private static func processObjectID(for pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = pid
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &objectID)
        guard status == noErr, objectID != kAudioObjectUnknown else {
            throw CaptureError.coreAudio("Looking up the Transcriber process", status)
        }
        return objectID
    }

    private static func defaultOutputDeviceUID() throws -> String {
        let deviceID = try readProperty(AudioObjectID(kAudioObjectSystemObject),
                                        kAudioHardwarePropertyDefaultOutputDevice,
                                        as: AudioObjectID(kAudioObjectUnknown))
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr, let value else {
            throw CaptureError.coreAudio("Reading audio property \(kAudioDevicePropertyDeviceUID)", status)
        }
        return value.takeRetainedValue() as String
    }

    private static func readProperty<T>(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                        as initial: T) throws -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
        }
        guard status == noErr else { throw CaptureError.coreAudio("Reading audio property \(selector)", status) }
        return value
    }
}

/// The capture format, shared between the audio callback and the sample-rate listener (both on `ioQueue`).
private final class FormatBox: @unchecked Sendable {
    var value: AVAudioFormat
    init(_ value: AVAudioFormat) { self.value = value }
}
