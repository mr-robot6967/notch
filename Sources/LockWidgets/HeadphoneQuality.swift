import AppKit
import Combine
import CoreAudio
import OSLog

private let hqLog = Logger(subsystem: "com.k2a.LockWidgets", category: "headphones")

/// Keeps Bluetooth headphones (AirPods and others) in high-quality music mode.
///
/// When headphones connect, macOS also makes them the microphone. As soon as any app then opens
/// the microphone (a call, a voice feature, dictation), the headphones switch to their two-way
/// voice codec and music gets quieter and duller. With this on, whenever a Bluetooth device
/// becomes the default input, the input goes back to the Mac's built-in microphone, so the
/// headphones only ever play audio.
@MainActor
final class HeadphoneQuality {
    static let shared = HeadphoneQuality()

    private var cancellables = Set<AnyCancellable>()
    private var listening = false
    private let block: AudioObjectPropertyListenerBlock = { _, _ in
        // Registered on the main queue.
        MainActor.assumeIsolated { HeadphoneQuality.shared.check() }
    }

    func start() {
        AppSettings.shared.$config
            .map(\.keepHeadphonesHighQuality)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in
                guard let self else { return }
                if on { self.listen(); self.check() } else { self.stopListening() }
            }
            .store(in: &cancellables)
    }

    // MARK: Listening

    private static var defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private func listen() {
        guard !listening else { return }
        var address = Self.defaultInputAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr {
            listening = true
        }
    }

    private func stopListening() {
        guard listening else { return }
        var address = Self.defaultInputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        listening = false
    }

    /// If the default input is a Bluetooth device, switch it to the built-in microphone.
    func check() {
        guard AppSettings.shared.config.keepHeadphonesHighQuality else { return }
        let input = Self.defaultInput()
        guard input != AudioObjectID(kAudioObjectUnknown), Self.isBluetooth(input),
              let builtIn = Self.builtInMicrophone(), builtIn != input else { return }
        if Self.setDefaultInput(builtIn) {
            hqLog.notice("Headphones: kept in high quality (input moved to the built-in microphone)")
        }
    }

    // MARK: CoreAudio helpers

    private static func defaultInput() -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = defaultInputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr
        else { return AudioObjectID(kAudioObjectUnknown) }
        return id
    }

    @discardableResult
    private static func setDefaultInput(_ id: AudioObjectID) -> Bool {
        var device = id
        var address = defaultInputAddress
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioObjectID>.size), &device) == noErr
    }

    private static func transportType(_ id: AudioObjectID) -> UInt32 {
        var type: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &type) == noErr else { return 0 }
        return type
    }

    private static func isBluetooth(_ id: AudioObjectID) -> Bool {
        let type = transportType(id)
        return type == kAudioDeviceTransportTypeBluetooth || type == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func hasInput(_ id: AudioObjectID) -> Bool {
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    /// The Mac's own microphone (built-in transport with an input stream).
    private static func builtInMicrophone() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return nil }
        return ids.first { transportType($0) == kAudioDeviceTransportTypeBuiltIn && hasInput($0) }
    }
}
