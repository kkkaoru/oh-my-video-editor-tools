import Foundation
import MusicGenerateCore

/// Headless entry point for the same work the app does, so a generation, an ABC export or an
/// input analysis can be run and recorded without driving the UI.
///
///   MusicGenerateCLI build  <bundle-dir> [--backend NAME] [--cot MODE] [--role ROLE]
///   MusicGenerateCLI abc    <in.mid> <out.abc>
///   MusicGenerateCLI analyze <image-or-audio>
///   MusicGenerateCLI export  <in.json> <out.mid>
let arguments = Array(CommandLine.arguments.dropFirst())
let usage = """
    usage: MusicGenerateCLI <command>
      build   <bundle-dir> [--backend NAME] [--cot MODE] [--role ROLE]
                                      generate the song that bundle's project.json describes
      abc     <in.mid> <out.abc>      write an ABC score the engine can sing
      export  <project.json> <out.mid> write the project's score as a Standard MIDI File
      analyze <image-or-audio>        describe what the model will hear or see
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard let command = arguments.first else { fail(usage) }

switch command {
case "build":
    guard arguments.count >= 2 else { fail(usage) }
    let bundle = URL(filePath: arguments[1]).standardized
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let data = try? Data(contentsOf: bundle.appending(path: "project.json")),
        var project = try? decoder.decode(Project.self, from: data)
    else {
        fail("cannot read project.json in \(bundle.path)")
    }
    // A hand-written project.json can leave the score out; the bundle's score.mid is the score.
    if project.score.tracks.isEmpty,
        let score = try? ProjectStore().loadMIDI(bundle.appending(path: "score.mid"))
    {
        project.score = score
    }
    // Headless runs can pick the engine and its dials without rewriting project.json.
    var index = 2
    while index + 1 < arguments.count {
        let value = arguments[index + 1]
        switch arguments[index] {
        case "--backend":
            guard let backend = GenerationBackend(rawValue: value) else {
                fail("unknown backend: \(value)")
            }
            project.settings.backend = backend
        case "--cot":
            guard let cot = YueCotMode(rawValue: value) else { fail("unknown cot mode: \(value)") }
            project.settings.yueCot = cot
        case "--role":
            guard let role = MagentaRole(rawValue: value) else { fail("unknown role: \(value)") }
            project.settings.magentaRole = role
        default:
            fail(usage)
        }
        index += 2
    }
    let paths = RuntimePaths()
    let missing = paths.status(of: project.settings.backend).missing
    guard missing.isEmpty else {
        fail("runtime incomplete: \(missing.joined(separator: ", "))")
    }
    let builder = SongBuilder(runner: EngineRunner(paths: paths))
    let outcome: SongBuilder.Outcome
    do {
        outcome = try await builder.build(project: project, bundle: bundle) { line in
            print(line)
            fflush(stdout)
        }
    } catch {
        fail("build failed: \(error)")
    }
    print(outcome.audio.path)

case "abc":
    guard arguments.count >= 3 else { fail(usage) }
    let score = try ProjectStore().loadMIDI(URL(filePath: arguments[1]))
    let abc = AbcWriter.encode(score, title: "Score")
    try abc.write(to: URL(filePath: arguments[2]), atomically: true, encoding: .utf8)
    print("\(score.noteCount) notes, \(abc.count) characters")

case "export":
    guard arguments.count >= 3 else { fail(usage) }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let data = try Data(contentsOf: URL(filePath: arguments[1]))
    let project = try decoder.decode(Project.self, from: data)
    try MidiFile.encode(project.score).write(to: URL(filePath: arguments[2]), options: .atomic)
    print("\(project.score.noteCount) notes")

case "analyze":
    guard arguments.count >= 2 else { fail(usage) }
    let url = URL(filePath: arguments[1])
    let analysis =
        url.pathExtension.lowercased() == "wav"
        ? try InputAnalysis.describe(audio: url)
        : try InputAnalysis.describe(image: url)
    print(analysis.caption)
    print(analysis.summary)

default:
    fail(usage)
}
