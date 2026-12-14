import Foundation

/// One piece of audio placed on a lane: where it starts on the timeline, how much of the
/// source it uses, and how it is shaped.
public struct Clip: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// File name inside the project bundle, or an absolute path for an imported sample.
    public var file: String
    /// Where the clip starts on the timeline, in seconds.
    public var start: Double
    /// How much of the source is skipped, in seconds.
    public var offset: Double
    /// Clip length in seconds; nil plays the source to its end.
    public var length: Double?
    public var gain: Double
    /// -1 hard left, 0 centre, 1 hard right.
    public var pan: Double
    public var fadeIn: Double
    public var fadeOut: Double
    /// Play it reversed.
    public var reversed: Bool
    /// Playback rate: 1 keeps the source as recorded, 2 plays it twice as fast and an octave up.
    public var rate: Double
    /// Silenced without being removed, so the gap can be filled later.
    public var muted: Bool

    public init(
        id: UUID = UUID(),
        file: String,
        start: Double = 0,
        offset: Double = 0,
        length: Double? = nil,
        gain: Double = 1,
        pan: Double = 0,
        fadeIn: Double = 0,
        fadeOut: Double = 0,
        reversed: Bool = false,
        rate: Double = 1,
        muted: Bool = false
    ) {
        self.id = id
        self.file = file
        self.start = start
        self.offset = offset
        self.length = length
        self.gain = gain
        self.pan = pan
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.reversed = reversed
        self.rate = rate
        self.muted = muted
    }

    /// Seconds past the end of the clip on the timeline.
    public var end: Double { start + (length ?? 0) }

    private enum CodingKeys: String, CodingKey {
        case id, file, start, offset, length, gain, pan, fadeIn, fadeOut, reversed, rate, muted
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        file = try values.decode(String.self, forKey: .file)
        start = try values.decodeIfPresent(Double.self, forKey: .start) ?? 0
        offset = try values.decodeIfPresent(Double.self, forKey: .offset) ?? 0
        length = try values.decodeIfPresent(Double.self, forKey: .length)
        gain = try values.decodeIfPresent(Double.self, forKey: .gain) ?? 1
        pan = try values.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        fadeIn = try values.decodeIfPresent(Double.self, forKey: .fadeIn) ?? 0
        fadeOut = try values.decodeIfPresent(Double.self, forKey: .fadeOut) ?? 0
        reversed = try values.decodeIfPresent(Bool.self, forKey: .reversed) ?? false
        rate = try values.decodeIfPresent(Double.self, forKey: .rate) ?? 1
        muted = try values.decodeIfPresent(Bool.self, forKey: .muted) ?? false
    }
}

/// The channel strip every lane carries, applied when the mix is rendered.
public struct ChannelEffects: Codable, Hashable, Sendable {
    /// Below this frequency is rolled off; 0 leaves the low end alone.
    public var lowCutHz: Double
    /// Above this frequency is rolled off; 0 leaves the top alone.
    public var highCutHz: Double
    /// 0 dry, 1 fully wet.
    public var reverb: Double
    /// 0 off, otherwise the wet amount of a slap delay.
    public var delay: Double
    /// Delay time in seconds.
    public var delaySeconds: Double
    /// Gentle drive; 1 is clean.
    public var drive: Double
    /// Three-band shelf gains in dB, -12…12; 0 is flat.
    public var lowGain: Double
    public var midGain: Double
    public var highGain: Double
    /// Compressor threshold in dBFS and ratio; ratio 1 is off.
    public var threshold: Double
    public var ratio: Double
    /// Resonance of the cuts, 0…1: how much the corner is emphasised.
    public var resonance: Double
    /// 0 off, 1 fully wet.
    public var chorus: Double
    /// 0 off, otherwise the bit depth the signal is crushed to.
    public var bitcrush: Double

    public init(
        lowCutHz: Double = 0,
        highCutHz: Double = 0,
        reverb: Double = 0,
        delay: Double = 0,
        delaySeconds: Double = 0.25,
        drive: Double = 1,
        lowGain: Double = 0,
        midGain: Double = 0,
        highGain: Double = 0,
        threshold: Double = 0,
        ratio: Double = 1,
        resonance: Double = 0,
        chorus: Double = 0,
        bitcrush: Double = 0
    ) {
        self.lowCutHz = lowCutHz
        self.highCutHz = highCutHz
        self.reverb = reverb
        self.delay = delay
        self.delaySeconds = delaySeconds
        self.drive = drive
        self.lowGain = lowGain
        self.midGain = midGain
        self.highGain = highGain
        self.threshold = threshold
        self.ratio = ratio
        self.resonance = resonance
        self.chorus = chorus
        self.bitcrush = bitcrush
    }

    public var isBypassed: Bool {
        lowCutHz == 0 && highCutHz == 0 && reverb == 0 && delay == 0 && drive == 1
            && lowGain == 0 && midGain == 0 && highGain == 0 && ratio <= 1 && chorus == 0
            && bitcrush == 0
    }

    private enum CodingKeys: String, CodingKey {
        case lowCutHz, highCutHz, reverb, delay, delaySeconds, drive
        case lowGain, midGain, highGain, threshold, ratio, resonance, chorus, bitcrush
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lowCutHz = try values.decodeIfPresent(Double.self, forKey: .lowCutHz) ?? 0
        highCutHz = try values.decodeIfPresent(Double.self, forKey: .highCutHz) ?? 0
        reverb = try values.decodeIfPresent(Double.self, forKey: .reverb) ?? 0
        delay = try values.decodeIfPresent(Double.self, forKey: .delay) ?? 0
        delaySeconds = try values.decodeIfPresent(Double.self, forKey: .delaySeconds) ?? 0.25
        drive = try values.decodeIfPresent(Double.self, forKey: .drive) ?? 1
        lowGain = try values.decodeIfPresent(Double.self, forKey: .lowGain) ?? 0
        midGain = try values.decodeIfPresent(Double.self, forKey: .midGain) ?? 0
        highGain = try values.decodeIfPresent(Double.self, forKey: .highGain) ?? 0
        threshold = try values.decodeIfPresent(Double.self, forKey: .threshold) ?? 0
        ratio = try values.decodeIfPresent(Double.self, forKey: .ratio) ?? 1
        resonance = try values.decodeIfPresent(Double.self, forKey: .resonance) ?? 0
        chorus = try values.decodeIfPresent(Double.self, forKey: .chorus) ?? 0
        bitcrush = try values.decodeIfPresent(Double.self, forKey: .bitcrush) ?? 0
    }
}

/// One track of the arrangement: its clips, its level and its channel strip.
public struct Lane: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var clips: [Clip]
    public var muted: Bool
    public var solo: Bool
    public var volume: Double
    public var pan: Double
    public var effects: ChannelEffects
    /// Colour tag the timeline uses to tell lanes apart.
    public var hue: Double

    public init(
        id: UUID = UUID(),
        name: String,
        clips: [Clip] = [],
        muted: Bool = false,
        solo: Bool = false,
        volume: Double = 1,
        pan: Double = 0,
        effects: ChannelEffects = ChannelEffects(),
        hue: Double = 0.55
    ) {
        self.id = id
        self.name = name
        self.clips = clips
        self.muted = muted
        self.solo = solo
        self.volume = volume
        self.pan = pan
        self.effects = effects
        self.hue = hue
    }

    /// Seconds past the end of the last clip.
    public var end: Double { clips.map(\.end).max() ?? 0 }

    private enum CodingKeys: String, CodingKey {
        case id, name, clips, muted, solo, volume, pan, effects, hue
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        clips = try values.decodeIfPresent([Clip].self, forKey: .clips) ?? []
        muted = try values.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        solo = try values.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        volume = try values.decodeIfPresent(Double.self, forKey: .volume) ?? 1
        pan = try values.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        effects =
            try values.decodeIfPresent(ChannelEffects.self, forKey: .effects) ?? ChannelEffects()
        hue = try values.decodeIfPresent(Double.self, forKey: .hue) ?? 0.55
    }
}

/// The multitrack arrangement: lanes of clips the mix is rendered from.
public struct Arrangement: Codable, Hashable, Sendable {
    public var lanes: [Lane]
    /// Where the editing playhead sits, in seconds.
    public var playhead: Double
    /// Snap edits to this many seconds; 0 for free dragging.
    public var grid: Double
    /// Loop region in seconds; `loopEnd <= loopStart` means the whole song loops.
    public var loopStart: Double
    public var loopEnd: Double
    /// The whole mix's level, applied after the lanes are summed.
    public var masterGain: Double
    /// Whether the master limiter keeps the mix under full scale.
    public var limiter: Bool

    public init(
        lanes: [Lane] = [], playhead: Double = 0, grid: Double = 0, loopStart: Double = 0,
        loopEnd: Double = 0, masterGain: Double = 1, limiter: Bool = true
    ) {
        self.lanes = lanes
        self.playhead = playhead
        self.grid = grid
        self.loopStart = loopStart
        self.loopEnd = loopEnd
        self.masterGain = masterGain
        self.limiter = limiter
    }

    /// The span a looping player repeats.
    public var loopRange: ClosedRange<Double> {
        loopEnd > loopStart ? loopStart...loopEnd : 0...max(0.01, duration)
    }

    public var isEmpty: Bool { lanes.allSatisfy(\.clips.isEmpty) }
    public var duration: Double { lanes.map(\.end).max() ?? 0 }

    /// Removes a time range from every lane and closes the gap, so the song is shorter by the
    /// range's length. A clip crossing the range keeps its outer parts; everything after the
    /// range is pulled left by the same amount.
    /// shortcut: a clip with no length has no known end, so it is only moved, never cut.
    public mutating func erasing(_ range: ClosedRange<Double>) {
        let from = range.lowerBound
        let width = range.upperBound - from
        guard width > 0.001 else { return }
        for index in lanes.indices {
            var kept: [Clip] = []
            for var clip in lanes[index].clips {
                guard let length = clip.length else {
                    if clip.start >= range.upperBound { clip.start -= width }
                    kept.append(clip)
                    continue
                }
                let end = clip.start + length
                if end <= from {
                    kept.append(clip)
                    continue
                }
                if clip.start >= range.upperBound {
                    clip.start -= width
                    kept.append(clip)
                    continue
                }
                let keepsHead = clip.start < from - 0.001
                let keepsTail = end > range.upperBound + 0.001
                if keepsHead {
                    clip.length = from - clip.start
                    clip.fadeOut = min(clip.fadeOut, (clip.length ?? 0) / 2)
                    kept.append(clip)
                }
                if keepsTail {
                    var tail = clip
                    tail.id = UUID()
                    tail.offset = clip.offset + (range.upperBound - clip.start)
                    tail.start = from
                    tail.length = end - range.upperBound
                    tail.fadeIn = min(tail.fadeIn, (tail.length ?? 0) / 2)
                    kept.append(tail)
                }
            }
            lanes[index].clips = kept
        }
    }

    /// True when something is soloed, which mutes every lane that is not.
    public var hasSolo: Bool { lanes.contains(where: \.solo) }

    public func isAudible(_ lane: Lane) -> Bool {
        guard !lane.muted else { return false }
        return hasSolo ? lane.solo : true
    }

    private enum CodingKeys: String, CodingKey {
        case lanes, playhead, grid, loopStart, loopEnd, masterGain, limiter
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lanes = try values.decodeIfPresent([Lane].self, forKey: .lanes) ?? []
        playhead = try values.decodeIfPresent(Double.self, forKey: .playhead) ?? 0
        grid = try values.decodeIfPresent(Double.self, forKey: .grid) ?? 0
        loopStart = try values.decodeIfPresent(Double.self, forKey: .loopStart) ?? 0
        loopEnd = try values.decodeIfPresent(Double.self, forKey: .loopEnd) ?? 0
        masterGain = try values.decodeIfPresent(Double.self, forKey: .masterGain) ?? 1
        limiter = try values.decodeIfPresent(Bool.self, forKey: .limiter) ?? true
    }
}

/// Clips taken off the timeline, kept so they can be put back where they were.
public struct ClipTrash: Sendable {
    public struct Item: Identifiable, Sendable {
        public var id: UUID { clip.id }
        public var lane: UUID
        public var clip: Clip
    }

    public private(set) var items: [Item] = []

    public init() {}

    public var isEmpty: Bool { items.isEmpty }
    public var count: Int { items.count }

    /// Remembers a clip before the arrangement drops it.
    public mutating func take(_ clip: Clip, from lane: UUID) {
        items.append(Item(lane: lane, clip: clip))
    }

    /// Puts the remembered clips back on their own lanes; one whose lane is gone stays here
    /// rather than landing on another lane.
    public mutating func restore(into arrangement: inout Arrangement) {
        var kept: [Item] = []
        for item in items {
            guard let index = arrangement.lanes.firstIndex(where: { $0.id == item.lane })
            else {
                kept.append(item)
                continue
            }
            arrangement.lanes[index].clips.append(item.clip)
        }
        items = kept
    }
}
