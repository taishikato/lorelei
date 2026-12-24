//
//  BuddyAudioCapture.swift
//  Lorelei
//
//  Where the user's voice comes from. The microphone in the app, a recording
//  or nothing at all in checks.
//

import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

@MainActor
protocol BuddyAudioCapturing: AnyObject {
    /// Whether macOS has to allow it first.
    var needsMicrophoneAccess: Bool { get }
    /// `onBuffer` runs on an audio thread.
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    func stop()
}

/// Stays on for minutes, so the microphone can go away meanwhile.
@MainActor
protocol LiveAudioCapturing: BuddyAudioCapturing {
    var onLost: (() -> Void)? { get set }
}

/// The first use of audio in a process waits until macOS has listed its audio
/// plug-ins. That can take 2 s, so it must not happen on the main thread.
nonisolated enum AudioPlugIns {
    private static let listing = Task.detached(priority: .userInitiated) {
        var any = AudioComponentDescription()
        _ = AudioComponentCount(&any)
    }

    /// Lists them once, however often it is called.
    static func list() async { await listing.value }
}

@MainActor
final class BuddyMicrophoneCapture: BuddyAudioCapturing {
    let needsMicrophoneAccess = true
    private let audioInputDeviceStore: AudioInputDeviceStore
    private let audioEngine = AVAudioEngine()

    init(audioInputDeviceStore: AudioInputDeviceStore) {
        self.audioInputDeviceStore = audioInputDeviceStore
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        let inputNode = audioEngine.inputNode
        applySelectedAudioInputDevice(to: inputNode)
        let inputFormat = inputNode.outputFormat(forBus: 0)

        // A device that provides no input (e.g. AirPods in output-only mode)
        // reports a zero-channel format. installTap raises an exception on
        // such a format, so bail out with a clean error instead of crashing.
        guard inputFormat.channelCount > 0 else {
            audioEngine.stop()
            throw BuddyDictationError.inputDeviceProvidesNoAudio
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            onBuffer(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
    }

    func stop() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func applySelectedAudioInputDevice(to inputNode: AVAudioInputNode) {
        // Re-enumerate at record time so a device hot-plugged since the
        // settings window was last open is still resolvable this session.
        audioInputDeviceStore.refreshDevices()
        // Always pin to the effective device (chosen when connected, else the
        // system default) so picking System Default or unplugging the chosen
        // device releases a previously pinned one - the long-lived engine
        // keeps the last set device otherwise.
        guard var deviceID = audioInputDeviceStore.effectiveInputDeviceID() else {
            return
        }

        guard let audioUnit = inputNode.audioUnit else {
            print("⚠️ BuddyMicrophoneCapture: unable to apply selected input device because input audio unit is unavailable")
            LoreleiDiagLog.log("dictation: selected input device unavailable because input audio unit is nil")
            return
        }

        // Pin AVAudioEngine input to the chosen Core Audio device before
        // reading its format. System Default leaves the input unpinned.
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )

        if status != noErr {
            print("⚠️ BuddyMicrophoneCapture: failed to apply selected input device (\(status))")
            LoreleiDiagLog.log("dictation: failed to apply selected input device status=\(status)")
        }
    }
}
