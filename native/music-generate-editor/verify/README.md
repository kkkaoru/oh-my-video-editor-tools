# Machine-checked invariants

`lake build` here proves, in Lean 4, the arithmetic the Swift core relies on: MIDI tick
conversion stays monotone, an ABC pitch survives the writer/reader round trip, a loop fold keeps
its length once the crossfade is added back, a repeat covers what it was asked for, and flipping
a placement does not change the joined length.

Each definition mirrors the matching function in `Sources/MusicGenerateCore`; when one of those
functions changes, change its model here in the same commit or the proof no longer describes the
shipping code.

```sh
cd native/music-generate-editor/verify
~/.elan/bin/lake build
```

A green build prints nothing and exits 0. `sorry` anywhere in the tree fails the build because
`lakefile.toml` has no `sorry` allowance and Lean reports it as a warning-as-error under
`set_option autoImplicit false`.
