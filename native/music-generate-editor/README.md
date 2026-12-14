# Music Generate Editor

A macOS app that writes a song locally with [ACE Music V1 Flash][ace] and turns it into
editable MIDI with [MuScriptor][mus]. Everything the app itself does is Swift; the two
reference models run in one Python environment the app starts as a subprocess.

[ace]: https://github.com/ACE-Music/ACE-Music-V1-Flash
[mus]: https://github.com/muscriptor/muscriptor

## What it does

2. **Score** — ACE plans the song as an ABC score before it sings, and the app turns that
   score into editable MIDI (`Sources/MusicGenerateCore/AbcScore.swift`): tempo, key
   signature, accidentals, ties, one track per voice. This runs the moment a generation
   finishes, so a new song is editable without a second model.
3. **Transcribe** — MuScriptor's medium model reads the finished audio and writes MIDI:
   tempo, bars, one track per instrument. It needs its own gated weights, so the button is
   disabled until they are present.
4. **Edit** — a piano roll per track: drag to move, drag the right edge to change length,
   double-click to add, delete to remove. Tempo, seed and prompt stay editable too.
5. **Persist** — each song is a bundle in `~/Music/MusicGenerateEditor/<id>/` holding
   `project.json` (the edit state), `audio.wav` and `score.mid`. The library lists every
   bundle, newest first; every edit writes the JSON atomically.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/MusicGenerateCore` | project/score model, Standard MIDI File reader+writer, project store, runtime paths, the subprocess runner |
| `Sources/MusicGenerateEditor` | SwiftUI app: library, editor, piano roll |
| `App/` | `Info.plist`, the icon generator (`GenerateIcon.swift`) |
| `backend/setup.sh` | builds the uv environment and downloads the weights |
| `backend/vendor/acemusic` | ACE Music V1 Flash's own `acemusic` package (Apache-2.0), unmodified |
| `Tests/MusicGenerateCoreTests` | MIDI round trip and project store tests |

## Setup

The weights are ~10 GB, so the runtime lives outside the boot volume
(`/Volumes/m.2-ssd/movie/replay-work/music-generate-editor` by default, override with
`MGE_RUNTIME`). It refuses to start below 30 GB free.

```sh
hf auth login                  # needed only for MuScriptor's gated weights
bash native/music-generate-editor/backend/setup.sh
bash native/music-generate-editor/build-app.sh    # installs ~/Applications/MusicGenerateEditor.app
open ~/Applications/MusicGenerateEditor.app
```

`build-app.sh` builds with `-warnings-as-errors`, generates the icon with
`App/GenerateIcon.swift` when it is missing or stale, and signs the bundle ad hoc.

## Notes and limits

- ACE Music V1 Flash weights are under its own Community License; MuScriptor weights are
  CC BY-NC 4.0 (non-commercial). The vendored `acemusic` code is Apache-2.0, MuScriptor's
  code MIT.
- The app drives `python -m acemusic.generate` and `python -m muscriptor transcribe`; the
  ACE Music Rust service, its web page and its desktop client are not used.
- **MuScriptor's weights are gated** (`MuScriptor/muscriptor-medium`, 403 until the license
  is accepted at <https://huggingface.co/MuScriptor/muscriptor-medium>). Until then
  `--model medium` cannot download and the Transcribe button stays disabled; generation and
  the ABC-score path above are unaffected. Once the weights are in
  `models/muscriptor/model.safetensors`, re-run `backend/setup.sh` and the app picks them up
  by path.
- `hf download --include` on the hub CLI ignores patterns when filenames are also given, so
  `setup.sh` fetches the weights through `snapshot_download(allow_patterns=...)`.
- Generation is not streamed into the editor: the app waits for `music.wav`, then adopts the
  planned score.
- `--whole-song` / streaming windows and the DSpark drafter are left at the model defaults;
  the drafter is downloaded but not passed, since MLX picks its own drafting table.
- Piano roll editing is note move/resize/add/delete plus tempo. No undo yet.
