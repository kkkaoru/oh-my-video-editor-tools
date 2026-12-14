import AVFoundation
import Foundation
import MusicGenerateCore
import Observation

/// Plays the rendered arrangement: the mix the export writes, so the DAW is heard as it will
/// sound. Scrubbing restarts the mix from the new playhead.
@MainActor
@Observable
public final class TimelinePlayer {
    public var arrangement = Arrangement()
    public var isPlaying = false
    public var position: Double = 0
    public var loop = false
    /// Peak of the mix under the playhead, 0…1, for the master meter.
    public var level: Double = 0
    /// The span looping repeats; set from the arrangement's loop region.
    public var loopRange: ClosedRange<Double> = 0...0.01
    /// Turns a clip's stored file name into a URL.
    public var resolve: (String) -> URL = { URL(fileURLWithPath: $0) }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var timer: Timer?
    private var startedAt: Double = 0

    public init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: AudioAssembly.format)
        try? engine.start()
    }

    public var duration: Double { buffer.map(AudioAssembly.seconds) ?? arrangement.duration }

    public var timeText: String {
        let total = Int(position.rounded(.down))
        return String(
            format: "%d:%02d.%d", total / 60, total % 60, Int((position - Double(total)) * 10))
    }

    /// Re-renders the mix, so an edit is heard the next time playback starts.
    public func invalidate() {
        buffer = nil
        if isPlaying { pause() }
    }

    public func toggle() {
        isPlaying ? pause() : play()
    }

    public func play() {
        guard arrangement.duration > 0 else { return }
        // The mix is short enough to render inline; a detached render would have to send an
        // AVAudioPCMBuffer across actors, which the compiler rightly refuses.
        guard let mix = try? Mixdown.render(arrangement, resolve: resolve) else {
            isPlaying = false
            return
        }
        buffer = mix
        start(from: position)
    }

    public func pause() {
        player.pause()
        isPlaying = false
        level = 0
        timer?.invalidate()
        timer = nil
    }

    public func stop() {
        pause()
        position = 0
    }

    /// Moves the playhead; playing restarts the mix from there.
    public func seek(to seconds: Double) {
        position = min(max(0, seconds), max(0.01, duration))
        guard isPlaying else { return }
        start(from: position)
    }

    public func rewind() { seek(to: 0) }

    /// Renders the mix so a long arrangement does not stall the UI between edits.
    private func prepareMix() {
        guard arrangement.duration > 0 else { return }
        buffer = try? Mixdown.render(arrangement, resolve: resolve)
    }

    /// The loudest sample in the next 50 ms of the rendered mix.
    private func peak(at seconds: Double) -> Double {
        guard let buffer, let data = buffer.floatChannelData else { return 0 }
        let sampleRate = AudioAssembly.format.sampleRate
        let start = max(0, Int(seconds * sampleRate))
        let end = min(Int(buffer.frameLength), start + Int(0.05 * sampleRate))
        guard start < end else { return 0 }
        var loudest: Float = 0
        for index in start..<end {
            loudest = max(loudest, abs(data[0][index]), abs(data[1][index]))
        }
        return Double(min(1, loudest))
    }

    private func start(from seconds: Double) {
        guard let buffer else { return }
        player.stop()
        let sampleRate = AudioAssembly.format.sampleRate
        let frame = AVAudioFramePosition(min(Double(buffer.frameLength), seconds * sampleRate))
        let remaining = buffer.frameLength - AVAudioFrameCount(frame)
        guard remaining > 0 else {
            isPlaying = false
            return
        }
        if let slice = AVAudioPCMBuffer(
            pcmFormat: AudioAssembly.format, frameCapacity: remaining)
        {
            for channel in 0..<2 {
                guard let source = buffer.floatChannelData, let target = slice.floatChannelData
                else { continue }
                target[channel].update(from: source[channel] + Int(frame), count: Int(remaining))
            }
            slice.frameLength = remaining
            player.scheduleBuffer(slice, at: nil, options: [], completionHandler: nil)
        }
        startedAt = seconds
        player.play()
        isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying else { return }
                self.position =
                    self.startedAt
                    + (self.player.lastRenderTime.flatMap {
                        self.player.playerTime(forNodeTime: $0)
                    }.map { Double($0.sampleTime) / AudioAssembly.format.sampleRate } ?? 0)
                self.level = self.peak(at: self.position)
                if self.loop, self.position >= self.loopRange.upperBound {
                    self.start(from: self.loopRange.lowerBound)
                    return
                }
                if self.position >= self.duration {
                    if self.loop {
                        self.start(from: self.loopRange.lowerBound)
                    } else {
                        self.pause()
                        self.position = self.duration
                    }
                }
            }
        }
    }
}
