import AVFoundation
import Foundation
import Observation

/// Plays several takes of one song on the same clock with only one of them audible.
///
/// Starting them together and muting the rest, rather than swapping a single player's file, keeps
/// the place when the choice changes: the new take is already at the same second.
@MainActor
@Observable
public final class TakeComparePlayer {
    public private(set) var isPlaying = false
    public private(set) var position: Double = 0
    public private(set) var duration: Double = 0

    private var players: [UUID: AVAudioPlayer] = [:]
    private var chosen: UUID?
    private var timer: Timer?

    public init() {}

    public var timeText: String {
        let whole = Int(max(0, position).rounded())
        let total = Int(max(0, duration).rounded())
        return String(format: "%d:%02d / %d:%02d", whole / 60, whole % 60, total / 60, total % 60)
    }

    public func load(_ files: [UUID: URL], chosen: UUID?) {
        stop()
        players = files.reduce(into: [:]) { result, pair in
            guard let opened = try? AVAudioPlayer(contentsOf: pair.value) else { return }
            opened.prepareToPlay()
            opened.volume = pair.key == chosen ? 1 : 0
            result[pair.key] = opened
        }
        self.chosen = chosen
        duration = players.values.map(\.duration).max() ?? 0
        position = 0
    }

    /// Makes one take the audible one, without losing the place or the play state.
    public func choose(_ id: UUID) {
        chosen = id
        for (key, player) in players {
            player.volume = key == id ? 1 : 0
        }
    }

    public func toggle() {
        isPlaying ? pause() : play()
    }

    public func play() {
        guard !players.isEmpty else { return }
        let start = min(position, max(0, duration - 0.05))
        let at = Date(timeIntervalSinceNow: 0.08)
        for player in players.values {
            player.currentTime = start
            player.play(atTime: at.timeIntervalSinceNow + player.deviceCurrentTime)
        }
        isPlaying = true
        startTimer()
    }

    public func pause() {
        position = players[chosen ?? players.keys.first ?? UUID()]?.currentTime ?? position
        for player in players.values { player.pause() }
        isPlaying = false
        stopTimer()
    }

    public func seek(toFraction fraction: Double) {
        let target = max(0, min(1, fraction)) * duration
        for player in players.values { player.currentTime = min(target, player.duration) }
        position = target
    }

    public func stop() {
        for player in players.values { player.stop() }
        players = [:]
        chosen = nil
        isPlaying = false
        position = 0
        duration = 0
        stopTimer()
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let playing = self.players.values.first(where: \.isPlaying) {
                    self.position = playing.currentTime
                } else {
                    self.isPlaying = false
                    self.stopTimer()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
