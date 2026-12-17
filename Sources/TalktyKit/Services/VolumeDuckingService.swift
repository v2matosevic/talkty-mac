import Foundation
import CoreAudio

/// All changes are serialized on one queue and tied to the device we lowered.
public final class VolumeDuckingService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "hr.version2.talkty.volumeduck", qos: .userInitiated)
    private var lowered: (device: AudioDeviceID, original: Float, target: Float)?
    private let device: () -> AudioDeviceID?
    private let read: (AudioDeviceID) -> Float?
    private let write: (AudioDeviceID, Float) -> Bool

    public convenience init() {
        self.init(device: Self.defaultOutputDevice, read: Self.getVolume, write: Self.setVolume)
    }

    init(device: @escaping () -> AudioDeviceID?, read: @escaping (AudioDeviceID) -> Float?,
         write: @escaping (AudioDeviceID, Float) -> Bool) {
        self.device = device
        self.read = read
        self.write = write
    }

    public func duck(to level: Float) {
        queue.async { [self] in
            guard lowered == nil, let id = device(), let original = read(id) else { return }
            let target = original * min(1, max(0, level))
            guard target < original - 0.001, write(id, target) else { return }
            lowered = (id, original, target)
        }
    }

    public func restore(fadeSteps: Int = 12, stepInterval: TimeInterval = 0.021) {
        queue.async { [self] in restore(steps: max(1, fadeSteps), interval: stepInterval) }
    }

    private func restore(steps: Int, interval: TimeInterval) {
        guard let lowered else { return }
        self.lowered = nil
        var expected = lowered.target
        for i in 1...steps {
            // Hardware may round the scalar slightly. A manual adjustment wins,
            // including one made while the fade is in progress.
            guard let actual = read(lowered.device), abs(actual - expected) < 0.012 else { return }
            expected = lowered.target + (lowered.original - lowered.target) * Float(i) / Float(steps)
            guard write(lowered.device, expected) else { return }
            if i < steps && interval > 0 { Thread.sleep(forTimeInterval: interval) }
        }
    }

    public func restoreImmediately() {
        queue.sync { restore(steps: 1, interval: 0) }
    }

    // MARK: CoreAudio plumbing

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr
        else { return nil }
        return id
    }

    private static func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: CoreAudioSupport.virtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func getVolume(_ device: AudioDeviceID) -> Float32? {
        var vol = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = volumeAddress()
        guard AudioObjectHasProperty(device, &addr),
              AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &vol) == noErr
        else { return nil }
        return vol
    }

    @discardableResult
    private static func setVolume(_ device: AudioDeviceID, _ value: Float32) -> Bool {
        var v = max(0, min(1, value))
        var addr = volumeAddress()
        guard AudioObjectHasProperty(device, &addr) else { return false }
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }
}
