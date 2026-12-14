import AVFoundation
import Foundation
import MusicGenerateCore
import Observation

/// Plays one saved song from the library, so a list can be listened through without opening each
/// song's editor. It reads the song's own `audio.wav` and remembers nothing but the current one.
@MainActor
@Observable
public final class LibraryPlayer {
    public private(set) var playingID: UUID?
    public private(set) var position: Double = 0
    public private(set) var duration: Double = 0
    /// The playing song's shape, read once per file.
    public private(set) var peaks: [Double] = []

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var cache: [String: [Double]] = [:]

    public init() {}

    public var isPlaying: Bool { player?.isPlaying ?? false }

    public var timeText: String {
        "\(clock(position)) / \(clock(duration))"
    }

    /// Plays `url`, or stops it when it is the one already playing.
    public func toggle(_ id: UUID, url: URL) {
        if playingID == id, isPlaying {
            pause()
            return
        }
        if playingID == id, player != nil {
            resume()
            return
        }
        start(id, url: url)
    }

    public func start(_ id: UUID, url: URL) {
        stop()
        guard let opened = try? AVAudioPlayer(contentsOf: url) else { return }
        opened.prepareToPlay()
        opened.play()
        player = opened
        playingID = id
        duration = opened.duration
        position = 0
        peaks = cache[url.path] ?? Waveform.peaks(of: url, count: 220)
        cache[url.path] = peaks
        startTimer()
    }

    public func pause() {
        player?.pause()
        stopTimer()
    }

    public func resume() {
        player?.play()
        startTimer()
    }

    /// Jumps to a fraction of the song, the way a click on the waveform does.
    public func seek(toFraction fraction: Double) {
        guard let player else { return }
        player.currentTime = max(0, min(1, fraction)) * player.duration
        position = player.currentTime
    }

    public func stop() {
        player?.stop()
        player = nil
        playingID = nil
        position = 0
        duration = 0
        peaks = []
        stopTimer()
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                self.position = player.currentTime
                if !player.isPlaying { self.stop() }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}
