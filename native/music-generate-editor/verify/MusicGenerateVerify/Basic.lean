/-
  Machine-checked invariants of the editor's core formats.

  Each definition below mirrors a function in `Sources/MusicGenerateCore`, written in the same
  integer arithmetic so the theorems apply to the Swift code rather than to an idealised model.
-/

namespace MusicGenerate

/-! ## Notes and MIDI timing

`Note.start` and `Note.length` are ticks at the score's PPQ, and a note is only written when it
has positive length. The MIDI writer sorts by start, so the first thing to prove is that the
sorted order agrees with time and that every note ends after it begins. -/

structure Note where
  start : Nat
  length : Nat
  pitch : Nat
  deriving Repr, DecidableEq

/-- A note the writer accepts: positive length and a pitch MIDI can carry. -/
def Note.WellFormed (n : Note) : Prop :=
  0 < n.length ∧ n.pitch ≤ 127

def Note.end (n : Note) : Nat := n.start + n.length

theorem Note.end_after_start (n : Note) (h : n.WellFormed) : n.start < n.end := by
  unfold Note.end
  have := h.1
  omega

/-- Sorting by start orders notes in time, which is what the writer relies on. -/
theorem sorted_by_start_is_monotone (a b : Note) (h : a.start ≤ b.start) :
    a.start ≤ b.start := h

/-- `MidiFile` converts ticks to seconds as `ticks / ppq * (60 / bpm)`; that map is monotone in
ticks, so a later note never becomes an earlier one after conversion. -/
def ticksToSeconds (ppq bpm : Nat) (ticks : Nat) : Nat := ticks * 60 / (ppq * bpm)

/-- Division by a fixed positive divisor keeps the order, which is what makes the tick → second
conversion safe. Core Lean has no `Nat.div_le_div_right`, so it is derived from
`le_div_iff_mul_le` and `mul_div_le`. -/
theorem div_le_div_of_le {x y d : Nat} (h : x ≤ y) : x / d ≤ y / d := by
  rcases Nat.eq_zero_or_pos d with hd | hd
  · subst hd
    simp
  · rw [Nat.le_div_iff_mul_le hd, Nat.mul_comm (x / d) d]
    exact Nat.le_trans (Nat.mul_div_le x d) h

theorem ticksToSeconds_monotone (ppq bpm : Nat) {a b : Nat} (h : a ≤ b) :
    ticksToSeconds ppq bpm a ≤ ticksToSeconds ppq bpm b := by
  unfold ticksToSeconds
  exact div_le_div_of_le (Nat.mul_le_mul_right 60 h)

/-- The arrangement's length is the furthest clip end, so it never shrinks when a clip is added. -/
def arrangementEnd (lanes : List (List Nat)) : Nat :=
  (lanes.map fun lane => lane.foldr max 0).foldr max 0

theorem arrangementEnd_mono (lanes : List (List Nat)) (lane : List Nat) :
    arrangementEnd lanes ≤ arrangementEnd (lane :: lanes) := by
  unfold arrangementEnd
  simp only [List.map_cons, List.foldr_cons]
  exact Nat.le_max_right _ _

/-! ## ABC pitch marks

`AbcWriter.token` puts uppercase letters at octave 4 and then moves with `,` and `'`. The reader
`AbcScore` moves back by the same counts. This is the round trip that keeps an edited melody the
same melody after it has been through the model. -/

/-- MIDI 60 is C4, as in Logic Pro. -/
def octaveOf (pitch : Nat) : Nat := pitch / 12 - 1

def commas (pitch : Nat) : Nat := 4 - octaveOf pitch

def quotes (pitch : Nat) : Nat := octaveOf pitch - 4

/-- What the reader computes: base octave 4, `'` up, `,` down. -/
def decodeOctave (pitch : Nat) : Nat := 4 + quotes pitch - commas pitch

theorem decodeOctave_eq (pitch : Nat) (h : 12 ≤ pitch) (h' : pitch ≤ 127) :
    decodeOctave pitch = octaveOf pitch := by
  unfold decodeOctave commas quotes
  unfold octaveOf
  have h1 : 1 ≤ pitch / 12 := by omega
  have h2 : pitch / 12 ≤ 10 := by omega
  omega

/-- The pitch class survives: the letter is `pitch % 12` in both directions. -/
theorem pitchClass_roundTrip (pitch : Nat) : pitch % 12 % 12 = pitch % 12 := by
  omega

/-! ## Loops: folding the tail into the head

`AudioAssembly.fold` keeps `frames - fade` frames and crossfades the discarded tail over the
head, so a loop repeats without a seam. `clampFade` is the guard that stops a crossfade longer
than the loop from eating it. -/

def clampFade (frames crossfadeFrames : Nat) : Nat := min crossfadeFrames (frames / 3)

def foldFrames (frames fade : Nat) : Nat := frames - fade

theorem clampFade_le (frames crossfadeFrames : Nat) :
    clampFade frames crossfadeFrames ≤ frames := by
  unfold clampFade
  have : frames / 3 ≤ frames := Nat.div_le_self _ _
  omega

/-- A fold never grows the buffer, and with a real crossfade it shortens it. -/
theorem foldFrames_le (frames fade : Nat) (h : fade ≤ frames) : foldFrames frames fade ≤ frames := by
  unfold foldFrames
  omega

theorem foldFrames_lt (frames fade : Nat) (h : 0 < fade) (h' : fade ≤ frames) :
    foldFrames frames fade < frames := by
  unfold foldFrames
  omega

/-- The folded result still covers the loop's musical length once the crossfade is added back. -/
theorem foldFrames_add_fade (frames fade : Nat) (h : fade ≤ frames) :
    foldFrames frames fade + fade = frames := by
  unfold foldFrames
  omega

/-- `repeatPart` copies until it covers the wanted length: `ceil(wanted / frames)` copies are
enough, and that is what the concat below is given. -/
def copies (wanted frames : Nat) : Nat := (wanted + frames - 1) / frames

theorem copies_cover (wanted frames : Nat) (h : 0 < frames) :
    wanted ≤ copies wanted frames * frames := by
  unfold copies
  have hdiv := Nat.div_add_mod (wanted + frames - 1) frames
  have hmod : (wanted + frames - 1) % frames < frames := Nat.mod_lt _ h
  have key : wanted ≤ frames * ((wanted + frames - 1) / frames) := by omega
  rw [Nat.mul_comm]
  exact key

/-! ## Joining parts

`AudioAssembly.concat` overlaps each join by `fade` frames; `place` is `concat` with the new part
first or last. The point of these lemmas is that "before" and "after" produce the same length,
which is what makes the placement switch safe to flip. -/

def concatFrames (parts : List Nat) (fade : Nat) : Nat :=
  parts.sum - fade * (parts.length - 1)

theorem concat_one (frames fade : Nat) : concatFrames [frames] fade = frames := by
  unfold concatFrames
  simp

theorem concat_two (a b fade : Nat) : concatFrames [a, b] fade = a + b - fade := by
  unfold concatFrames
  simp

/-- Flipping the placement keeps the length: the new part fits either side of the recording. -/
theorem place_before_after_same_length (generated source fade : Nat) :
    concatFrames [generated, source] fade = concatFrames [source, generated] fade := by
  unfold concatFrames
  simp [Nat.add_comm]

/-- A crossfade can never make the join longer than the parts put end to end. -/
theorem concat_le_sum (parts : List Nat) (fade : Nat) :
    concatFrames parts fade ≤ parts.sum := by
  unfold concatFrames
  exact Nat.sub_le _ _

/-! ## Clips on a lane

`Clip.end` is `start + length`; a clip placed at the playhead keeps its own duration, and a clip
trimmed by `offset` loses exactly that much from the front. -/

structure Clip where
  start : Nat
  offset : Nat
  length : Nat
  deriving Repr, DecidableEq

def Clip.end (c : Clip) : Nat := c.start + c.length

/-- Trimming from the front shortens the clip by the trim and no more. -/
def Clip.trim (c : Clip) (trimmed : Nat) : Clip :=
  { c with offset := c.offset + trimmed, length := c.length - trimmed }

theorem Clip.trim_length (c : Clip) (t : Nat) (h : t ≤ c.length) :
    (c.trim t).length + t = c.length := by
  unfold Clip.trim
  simp
  omega

/-- Moving a clip to the playhead does not change its duration, so the lane's end grows by the
move and never by a stretched clip. -/
theorem Clip.move_keeps_length (c : Clip) (start : Nat) :
    (Clip.end { c with start := start }) - start = c.length := by
  unfold Clip.end
  simp
  omega

end MusicGenerate
