import AVFoundation
import Foundation
import MusicGenerateCore

/// Plays a song while the engine is still writing it.
///
/// ACE Music commits each rendered window to the session's `audio.f32`, so the frames that exist
/// are played as they appear instead of waiting for the finished file. Nothing is decoded: the
/// samples are already 48 kHz stereo float32, the engine's own listening format.
@MainActor
public final class LiveListenPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var take = LiveTake()
    private var work: URL?
    private var recording: URL?
    private var polling: Task<Void, Never>?

    public private(set) var isListening = false
    /// Called once, when the first frames of the take reach the speakers.
    public var onFirstFrames: (() -> Void)?
    private var announced = false
    /// Seconds of the song handed to the player so far, for the header's readout.
    public private(set) var heard = 0.0

    public init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: AudioAssembly.format)
    }

    /// Starts following the run that writes under `work` (the song's `generation` folder).
    public func start(under work: URL) {
        stop()
        self.work = work
        take = LiveTake()
        heard = 0
        announced = false
        do {
            engine.prepare()
            try engine.start()
        } catch {
            return
        }
        player.play()
        isListening = true
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, self.isListening else { return }
                self.pump()
            }
        }
    }

    public func stop() {
        polling?.cancel()
        polling = nil
        isListening = false
        recording = nil
        work = nil
        player.stop()
        engine.stop()
    }

    /// Schedules the frames that appeared since the last look.
    private func pump() {
        if recording == nil, let work { recording = LiveTake.newestRecording(under: work) }
        guard let recording else { return }
        let data = take.next(in: recording)
        let frames = data.count / LiveTake.bytesPerFrame
        guard frames > 0,
            let buffer = AVAudioPCMBuffer(
                pcmFormat: AudioAssembly.format, frameCapacity: AVAudioFrameCount(frames)),
            let channels = buffer.floatChannelData
        else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Float.self)
            for frame in 0..<frames {
                channels[0][frame] = samples[frame * 2]
                channels[1][frame] = samples[frame * 2 + 1]
            }
        }
        player.scheduleBuffer(buffer)
        heard += Double(frames) / AudioAssembly.format.sampleRate
        if !announced {
            announced = true
            onFirstFrames?()
        }
    }
}
