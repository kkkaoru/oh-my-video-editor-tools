import Foundation

/// Writes a full caption from a short phrase, using a small local instruct model.
///
/// The ACE language model writes music tokens rather than prose, so the assistant uses its own
/// model under `models/prompt-lm`. When that model is absent the assistant says so and the user
/// keeps writing the caption by hand.
public actor PromptAssistant {
    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    private let paths: RuntimePaths
    private var running: Process?

    public init(paths: RuntimePaths) {
        self.paths = paths
    }

    public var model: URL { paths.models.appending(path: "prompt-lm", directoryHint: .isDirectory) }

    public var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: paths.python.path)
            && FileManager.default.fileExists(
                atPath: model.appending(path: "config.json").path)
    }

    public func cancel() {
        running?.terminate()
        running = nil
    }

    /// Expands `idea` into a caption the generator understands, and suggests a title.
    public func expand(idea: String, lyrics: Bool) async throws -> (caption: String, title: String)
    {
        guard isAvailable else {
            throw Failure(message: "prompt model not installed at \(model.path)")
        }
        let script = Self.script
        let process = Process()
        process.executableURL = paths.python
        process.arguments = ["-c", script, model.path, idea, lyrics ? "1" : "0"]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HOME"] = paths.runtimeRoot.appending(path: "hf").path
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        running = process
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        running = nil
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errors.suffix(400), as: UTF8.self)
            throw Failure(message: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let parsed = Self.parse(text) else {
            throw Failure(message: "the model wrote no caption")
        }
        return parsed
    }

    /// Writes the words for the song: one `[Section]` block per section name, so the lyrics land
    /// on the notes the piano roll already draws. Blank when the model writes nothing usable.
    public func writeLyrics(idea: String, sections: [String]) async throws -> String {
        guard isAvailable else {
            throw Failure(message: "prompt model not installed at \(model.path)")
        }
        let process = Process()
        process.executableURL = paths.python
        process.arguments = [
            "-c", Self.lyricsScript, model.path, idea,
            sections.isEmpty ? "Verse, Chorus" : sections.joined(separator: ", "),
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HOME"] = paths.runtimeRoot.appending(path: "hf").path
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        running = process
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        running = nil
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errors.suffix(400), as: UTF8.self)
            throw Failure(message: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let lyrics = Self.parseLyrics(String(decoding: data, as: UTF8.self))
        guard !lyrics.isEmpty else { throw Failure(message: "the model wrote no lyrics") }
        return lyrics
    }

    /// Writes the whole song from one phrase: its name, its caption, its form and its words, so
    /// a song is set up in one pass instead of three.
    public func compose(idea: String) async throws -> IdeaComposition {
        guard isAvailable else {
            throw Failure(message: "prompt model not installed at \(model.path)")
        }
        let process = Process()
        process.executableURL = paths.python
        process.arguments = ["-c", Self.composeScript, model.path, idea]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HOME"] = paths.runtimeRoot.appending(path: "hf").path
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        running = process
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        running = nil
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errors.suffix(400), as: UTF8.self)
            throw Failure(message: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let composed = IdeaComposition.parse(String(decoding: data, as: UTF8.self))
        guard !composed.isEmpty else { throw Failure(message: "the model wrote nothing usable") }
        return composed
    }

    /// Reads a lyric sheet: every `[Section]` header and its lines, with any chatter before the
    /// first header dropped.
    static func parseLyrics(_ text: String) -> String {
        var lines: [String] = []
        var started = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { started = true }
            guard started else { continue }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// Reads the model's reply. A small model often ignores the labels and writes the
    /// description as prose; that prose is still a usable caption, so it is taken.
    static func parse(_ text: String) -> (caption: String, title: String)? {
        let lines = text.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let labelled = lines.first { $0.hasPrefix("CAPTION:") }?
            .replacingOccurrences(of: "CAPTION:", with: "").trimmingCharacters(in: .whitespaces)
        let title = lines.first { $0.hasPrefix("TITLE:") }?
            .replacingOccurrences(of: "TITLE:", with: "").trimmingCharacters(in: .whitespaces)
        let prose = lines.filter { !$0.isEmpty && !$0.hasPrefix("TITLE:") }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard let caption = [labelled, prose].compactMap({ $0 }).first(where: { !$0.isEmpty })
        else { return nil }
        return (caption, title ?? "")
    }

    /// The whole song in one reply: three labelled lines, then the lyric sheet. The example is a
    /// different kind of song from most ideas, and the instruction says not to reuse it: a small
    /// model copies whatever example it is shown.
    private static let composeScript = """
        import sys
        from mlx_lm import load, generate

        model_path, idea = sys.argv[1], sys.argv[2]
        model, tokenizer = load(model_path)
        system = (
            "You name and write a song from the user's idea. Answer in this shape only, no commentary:\\n"
            "TITLE: Paper Boats\\n"
            "CAPTION: bright indie pop, ukulele, hand claps, 118 BPM\\n"
            "SECTIONS: Intro, Verse, Chorus, Verse, Chorus, Outro\\n"
            "[Intro]\\n"
            "two to four short lines\\n"
            "[Verse]\\n"
            "two to four short lines, and so on for every section you named\\n"
            "Write new words about the user's idea; never reuse the example's title, caption or words."
        )
        user = f"Set up this song: {idea}."
        prompt = tokenizer.apply_chat_template(
            [{"role": "system", "content": system}, {"role": "user", "content": user}],
            add_generation_prompt=True,
            tokenize=False,
        )
        print(generate(model, tokenizer, prompt=prompt, max_tokens=900, verbose=False))
        """

    /// A lyric sheet in the shape the editor reads: a `[Section]` header, then that section's lines.
    private static let lyricsScript = """
        import sys
        from mlx_lm import load, generate

        model_path, idea, sections = sys.argv[1], sys.argv[2], sys.argv[3]
        model, tokenizer = load(model_path)
        system = (
            "You write song lyrics. Answer with the lyric sheet only, no commentary. "
            "Start each section with its name in square brackets, then one line of words per line."
        )
        user = (
            f"Write the lyrics for: {idea}. Use exactly these sections, in this order: {sections}. "
            "Two to four short lines each."
        )
        prompt = tokenizer.apply_chat_template(
            [{"role": "system", "content": system}, {"role": "user", "content": user}],
            add_generation_prompt=True,
            tokenize=False,
        )
        print(generate(model, tokenizer, prompt=prompt, max_tokens=400, verbose=False))
        """

    /// Runs under the runtime's own interpreter so the model and its package stay in one place.
    private static let script = """
        import sys
        from mlx_lm import load, generate

        model_path, idea, with_vocals = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
        model, tokenizer = load(model_path)
        system = (
            "You write prompts for a music generation model. "
            "Answer with two lines only, exactly in this shape:\n"
            "CAPTION: warm lo-fi hip hop, dusty piano, soft brushes, 82 BPM\n"
            "TITLE: Rainy Window"
        )
        user = f"Describe this song: {idea}." + (
            " It has vocals." if with_vocals else " It is instrumental."
        )
        prompt = tokenizer.apply_chat_template(
            [{"role": "system", "content": system}, {"role": "user", "content": user}],
            add_generation_prompt=True,
            tokenize=False,
        )
        print(generate(model, tokenizer, prompt=prompt, max_tokens=120, verbose=False))
        """
}
