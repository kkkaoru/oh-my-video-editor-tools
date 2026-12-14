import AVFoundation
import Foundation
import MusicGenerateCore
import Observation

/// Plays a `Score` through the system General MIDI instrument and reports where it is.
///
/// The score is flattened into note-on/note-off events once; a display timer walks the clock,
/// fires what fell due and publishes `position` in ticks, so the piano roll can draw a playhead
/// that matches what is heard. Seeking is free: any tick can be the new origin.
@MainActor
@Observable
public final class ScorePlayer {
    /// The note grid currently sounding; set it whenever the edited score changes.
    public var score: Score {
        didSet { rebuild() }
    }

    public private(set) var isPlaying = false
    /// Playhead in score ticks.
    public private(set) var position: Int = 0
    /// Restart at the top instead of stopping at the end.
    public var loop = false

    private let engine = AVAudioEngine()
    private let sampler = AVAudioUnitSampler()
    private var timer: Timer?
    private var startedAt: TimeInterval = 0
    private var startedTick = 0
    private var emitted = 0
    private var events: [Event] = []
    private var channels: [Int: UInt8] = [:]

    private struct Event {
        let tick: Int
        let pitch: Int
        let velocity: Int
        let channel: UInt8
        let on: Bool
    }

    public init(score: Score = Score()) {
        self.score = score
        engine.attach(sampler)
        engine.connect(sampler, to: engine.mainMixerNode, format: nil)
        loadInstrument()
        rebuild()
    }

    /// Seconds per tick at the score's tempo.
    private var secondsPerTick: Double {
        60.0 / max(1, score.tempoBPM) / Double(max(1, score.ppq))
    }

    public var duration: Double { Double(max(score.extent, 1)) * secondsPerTick }

    public var elapsed: Double { Double(position) * secondsPerTick }

    public var timeText: String {
        let total = elapsed
        return String(
            format: "%d:%04.1f", Int(total) / 60, total.truncatingRemainder(dividingBy: 60))
    }

    // MARK: Transport

    public func toggle() { isPlaying ? pause() : play() }

    public func play() {
        guard !events.isEmpty else { return }
        if position >= score.extent { position = 0 }
        start()
    }

    public func pause() {
        guard isPlaying else { return }
        stopTimer()
        silence()
        isPlaying = false
    }

    /// Moves the playhead, keeping playback running from the new place.
    public func seek(to tick: Int) {
        let target = min(max(0, tick), max(0, score.extent))
        let wasPlaying = isPlaying
        stopTimer()
        silence()
        position = target
        if wasPlaying { start() }
    }

    public func seek(toSeconds seconds: Double) {
        seek(to: Int((seconds / secondsPerTick).rounded()))
    }

    /// Rewind / fast-forward, as the arrow keys do.
    public func nudge(_ ticks: Int) { seek(to: position + ticks) }

    /// Sounds one note on its own, for a note played on a keyboard or clicked in the roll.
    public func audition(pitch: Int, velocity: Int = 96, channel: UInt8 = 0) {
        sampler.startNote(
            UInt8(min(127, max(0, pitch))), withVelocity: UInt8(min(127, max(1, velocity))),
            onChannel: channel)
    }

    public func release(pitch: Int, channel: UInt8 = 0) {
        sampler.stopNote(UInt8(min(127, max(0, pitch))), onChannel: channel)
    }

    public func rewind() { seek(to: 0) }

    public func stop() {
        pause()
        position = 0
    }

    // MARK: Clock

    private func start() {
        startedAt = CACurrentMediaTime()
        startedTick = position
        emitted = firstIndex(atOrAfter: position)
        isPlaying = true
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.advance() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func advance() {
        guard isPlaying else { return }
        let elapsedTicks = (CACurrentMediaTime() - startedAt) / secondsPerTick
        let tick = startedTick + Int(elapsedTicks)
        while emitted < events.count, events[emitted].tick <= tick {
            fire(events[emitted])
            emitted += 1
        }
        position = tick
        if tick >= score.extent {
            if loop {
                stopTimer()
                silence()
                position = 0
                start()
            } else {
                pause()
                position = score.extent
            }
        }
    }

    private func fire(_ event: Event) {
        if event.on {
            sampler.startNote(
                UInt8(event.pitch), withVelocity: UInt8(event.velocity), onChannel: event.channel)
        } else {
            sampler.stopNote(UInt8(event.pitch), onChannel: event.channel)
        }
    }

    private func silence() {
        for channel in Set(channels.values) {
            sampler.sendController(123, withValue: 0, onChannel: channel)
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func firstIndex(atOrAfter tick: Int) -> Int {
        var low = 0
        var high = events.count
        while low < high {
            let mid = (low + high) / 2
            if events[mid].tick < tick { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // MARK: Building

    private func rebuild() {
        var events: [Event] = []
        var channels: [Int: UInt8] = [:]
        var next: UInt8 = 0
        for track in score.tracks {
            let channel: UInt8
            if track.isDrum {
                channel = 9
            } else {
                channel = next == 9 ? 10 : next
                next = min(15, channel &+ 1)
            }
            channels[Int(channel)] = channel
            for note in track.notes {
                events.append(
                    Event(
                        tick: note.start, pitch: note.pitch, velocity: note.velocity,
                        channel: channel, on: true))
                events.append(
                    Event(
                        tick: max(note.start + 1, note.end), pitch: note.pitch, velocity: 0,
                        channel: channel, on: false))
            }
        }
        events.sort { lhs, rhs in
            lhs.tick == rhs.tick ? (lhs.on && !rhs.on) : lhs.tick < rhs.tick
        }
        self.events = events
        self.channels = channels
        position = min(position, max(0, score.extent))
        if isPlaying {
            stopTimer()
            silence()
            start()
        }
    }

    /// The macOS General MIDI instrument, then each track's program on its own channel.
    private func loadInstrument() {
        let dls = URL(
            fileURLWithPath:
                "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls"
        )
        do {
            try engine.start()
        } catch {
            return
        }
        guard FileManager.default.fileExists(atPath: dls.path) else { return }
        try? sampler.loadSoundBankInstrument(
            at: dls, program: 0,
            bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
            bankLSB: UInt8(kAUSampler_DefaultBankLSB)
        )
        for track in score.tracks {
            guard let channel = channels.first(where: { $0.value == channelFor(track) })?.value
            else { continue }
            sampler.sendProgramChange(UInt8(clamping: track.program), onChannel: channel)
        }
    }

    /// The channel `rebuild` gave a track: the drum channel, else the next free one.
    private func channelFor(_ track: Track) -> UInt8 {
        var index = 0
        var next: UInt8 = 0
        for candidate in score.tracks {
            let channel: UInt8
            if candidate.isDrum {
                channel = 9
            } else {
                channel = next == 9 ? 10 : next
                next = min(15, channel &+ 1)
            }
            if candidate.id == track.id { return channel }
            index += 1
        }
        _ = index
        return 0
    }
}
