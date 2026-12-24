//
//  BuddyLiveMicrophoneCapture.swift
//  Lorelei
//
//  The microphone in small pieces. AVAudioEngine's tap holds sound back for
//  about a tenth of a second, which a correction would have to wait for.
//

import AVFoundation
import Combine
import Foundation
import os

@MainActor
final class BuddyLiveMicrophoneCapture: LiveAudioCapturing {
    let needsMicrophoneAccess = true
    var onLost: (() -> Void)?
    private let audioInputDeviceStore: AudioInputDeviceStore
    private var session: AVCaptureSession?
    private var receiver: Receiver?
    private var losses: Set<AnyCancellable> = []
    /// Starting and stopping block, so they stay off the main thread, in order.
    private let queue = DispatchQueue(label: "dev.taishi.lorelei.microphone", qos: .userInteractive)

    init(audioInputDeviceStore: AudioInputDeviceStore) {
        self.audioInputDeviceStore = audioInputDeviceStore
    }

    static func requestAccess() async -> Bool {
        // `start` looks for the microphone on the main thread.
        await AudioPlugIns.list()
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        stop()
        audioInputDeviceStore.refreshDevices()
        let chosen = audioInputDeviceStore.selectedDeviceUID.flatMap(AVCaptureDevice.init(uniqueID:))
        guard let device = chosen ?? AVCaptureDevice.default(for: .audio) else {
            throw BuddyDictationError.inputDeviceProvidesNoAudio
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw BuddyDictationError.inputDeviceProvidesNoAudio
        }
        session.addInput(input)
        session.addOutput(output)
        let receiver = Receiver(onBuffer: onBuffer)
        output.setSampleBufferDelegate(receiver, queue: DispatchQueue(label: "dev.taishi.lorelei.sound", qos: .userInteractive))
        self.session = session
        self.receiver = receiver
        for (name, object) in [
            (AVCaptureSession.runtimeErrorNotification, session as AnyObject), (AVCaptureDevice.wasDisconnectedNotification, device)
        ] {
            NotificationCenter.default.publisher(for: name, object: object)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak session] _ in self?.lose(session) }
                .store(in: &losses)
        }
        nonisolated(unsafe) let starting = session
        queue.async { [weak self] in
            starting.startRunning()
            guard !starting.isRunning else { return }
            Task { @MainActor [weak self] in self?.lose(starting) }
        }
    }

    private func lose(_ lost: AVCaptureSession?) {
        guard let lost, lost === session else { return }
        stop()
        onLost?()
    }

    func stop() {
        guard let session else { return }
        receiver?.isStopped.withLock { $0 = true }
        self.session = nil
        receiver = nil
        losses = []
        nonisolated(unsafe) let stopping = session
        queue.async { stopping.stopRunning() }
    }

    private nonisolated final class Receiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
        /// Nothing said after Mute may get through, however long stopping takes.
        let isStopped = OSAllocatedUnfairLock(initialState: false)
        private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void

        init(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
            self.onBuffer = onBuffer
        }

        func captureOutput(
            _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
        ) {
            guard !isStopped.withLock({ $0 }), let buffer = Self.pcm(sampleBuffer) else { return }
            onBuffer(buffer)
        }

        static func pcm(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
            guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
            buffer.frameLength = frames
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
            )
            return status == noErr ? buffer : nil
        }
    }
}
