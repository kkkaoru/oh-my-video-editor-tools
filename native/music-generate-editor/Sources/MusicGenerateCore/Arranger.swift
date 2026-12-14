import Foundation

/// The AI arranger: it adds parts to the arrangement, extends a take, and covers the song from
/// its notes. Each result lands on its own lane, so a variant can be auditioned or dropped.
public actor Arranger {
    /// What the arranger is asked to do.
    public enum Task: String, CaseIterable, Identifiable, Sendable {
        case addPart
        case extend
        case repaint
        case cover

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .addPart: "Add a part"
            case .extend: "Continue the take"
            case .repaint: "Repaint a section"
            case .cover: "Cover from the notes"
            }
        }

        public var detail: String {
            switch self {
            case .addPart: "A new lane generated from your description, on top of the track"
            case .extend: "Keeps writing from where the song stops"
            case .repaint: "Writes the section again, and the new take lands beside the old one"
            case .cover: "Sings the score you have edited, in the style you describe"
            }
        }
    }

    /// Parts the arranger offers as ready-made descriptions.
    public enum Part: String, CaseIterable, Identifiable, Sendable {
        case drums, bass, strings, keys, vocals, pads, guitar, percussion

        public var id: String { rawValue }

        public var label: String { rawValue.capitalized }

        /// The caption fragment a part contributes.
        public var caption: String {
            switch self {
            case .drums: "tight live drums"
            case .bass: "warm sub bass line"
            case .strings: "layered string section"
            case .keys: "electric piano chords"
            case .vocals: "lead vocal"
            case .pads: "wide ambient pads"
            case .guitar: "clean electric guitar"
            case .percussion: "hand percussion"
            }
        }

        /// Drums and percussion go to lane colour and mute patterns differently.
        public var isRhythmic: Bool { self == .drums || self == .percussion }
    }

    /// One arranger request.
    public struct Request: Sendable {
        public var task: Task
        public var part: Part?
        public var prompt: String
        public var seconds: Double
        public var start: Double
        public var seed: Int?
        /// The song's quality and engine dials, so a part is made with the same model as the song.
        public var bits: Int
        public var steps: Int?
        public var cfgScale: Double?

        public init(
            task: Task,
            part: Part? = nil,
            prompt: String,
            seconds: Double,
            start: Double = 0,
            seed: Int? = nil,
            bits: Int = 8,
            steps: Int? = nil,
            cfgScale: Double? = nil
        ) {
            self.task = task
            self.part = part
            self.prompt = prompt
            self.seconds = seconds
            self.start = start
            self.seed = seed
            self.bits = bits
            self.steps = steps
            self.cfgScale = cfgScale
        }

        /// The caption handed to the engine, with the part and the style together.
        public var caption: String {
            let base = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let part else { return base.isEmpty ? "Instrumental" : base }
            return base.isEmpty ? part.caption : "\(part.caption), \(base)"
        }
    }

    /// The lane name for one of several takes of the same request: "Drums A" … when more than one is
    /// made, so the best one can be kept; a single take keeps the plain name.
    public static func variantName(_ base: String, index: Int, of count: Int) -> String {
        guard count > 1 else { return base }
        let letter = String(UnicodeScalar(UInt8(65 + max(0, min(25, index)))))
        return "\(base) \(letter)"
    }

    /// A finished arranger result: the audio and the lane it belongs on.
    public struct Result: Sendable {
        public let audio: URL
        public let lane: Lane
        public let log: [String]
    }

    private let runner: EngineRunner
    private let paths: RuntimePaths

    public init(runner: EngineRunner, paths: RuntimePaths) {
        self.runner = runner
        self.paths = paths
    }

    public func cancel() async {
        await runner.cancel()
    }

    /// Runs one arranger task into `bundle`, returning the audio and a lane that plays it.
    public func run(
        _ request: Request,
        bundle: URL,
        score: Score?,
        backend: GenerationBackend,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> Result {
        var lines: [String] = []
        func note(_ line: String) {
            lines.append(line)
            log(line)
        }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        var cover: URL?
        if request.task == .cover, let score, !score.tracks.isEmpty {
            let url = bundle.appending(path: "arranger-cover.abc")
            try AbcWriter.encode(score, title: request.part?.label ?? "Cover")
                .write(to: url, atomically: true, encoding: .utf8)
            cover = url
            note("cover: \(score.noteCount) notes")
        }
        note("\(request.task.label): \(request.caption)")

        let produced = try await runner.generate(
            caption: request.caption,
            lyrics: "",
            duration: max(2, min(600, request.seconds)),
            seed: request.seed,
            destination: bundle,
            score: cover,
            wholeSong: true,
            bits: request.bits,
            steps: request.steps,
            cfgScale: request.cfgScale,
            backend: backend,
            log: log
        )
        // Each arranger take keeps its own file, so lanes never fight over one name.
        let name = "arranger-\(UUID().uuidString.prefix(8)).wav"
        let destination = bundle.appending(path: name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: produced, to: destination)
        let seconds =
            (try? AudioAssembly.seconds(AudioAssembly.read(destination))) ?? request.seconds

        let lane = Lane(
            name: request.part?.label ?? request.task.label,
            clips: [Clip(file: name, start: request.start, length: seconds)],
            hue: request.part?.isRhythmic == true ? 0.08 : 0.55
        )
        note(String(format: "lane: %.1f s", seconds))
        return Result(audio: destination, lane: lane, log: lines)
    }
}
