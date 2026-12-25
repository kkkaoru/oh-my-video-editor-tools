# Caption timing evidence and logic review

This note records the literature and standards behind the caption start/end timing and page
boundary logic in `replay.caption_display_hold`, `replay.caption_revision`,
`replay.caption_linguistics` and the native captions in
`native/transcribe-multiplatform-app/src-tauri/src/captions.rs`. Each constant in the code names
the source below; when a constant changes, update this note with the evidence.

## Standards (professional practice)

| Source | Rule | Used by |
| --- | --- | --- |
| Netflix, *Timed Text Style Guide: Subtitle Timing Guidelines* | In-time on the first frame of audio (within 1-2 frames). Out-time at least half a second (12 frames at 24 fps, 15 at 30 fps) past the end of the audio when no subtitle follows. Minimum gap 2 frames. Gaps under half a second are chained ("closed") to 2 frames. Minimum duration 20 frames (5/6 s at 24 fps); maximum 7 s per event. | `LINGER`, `MIN_GAP_FRAMES`, `CHAIN_GAP`, `MIN_DISPLAY`, `MAX_DISPLAY`, `MAX_LINGER` |
| Netflix, *Timed Text Style Guide: General Requirements* and Japanese guide | Up to 4 characters per second for slow reading, up to 12 cps for CJK adult content; a page is one sentence where possible. | `READING_CPS`, `FAST_READING_CPS`, `MORA_PER_CHARACTER` |
| BBC, *Subtitle Guidelines* | Recommended 160-180 wpm for pre-recorded speech; aim for at least 0.3 s per word on screen; well-edited text and timing outweigh line breaks when they conflict. | Cross-check of `READING_CPS`/`FAST_READING_CPS` |
| EBU QC item 1052F | Machine-checkable minimum/maximum subtitle duration, matching the Netflix bounds above. | `MIN_DISPLAY`, `MAX_DISPLAY` |

## Research (meta-analysis of the empirical results)

1. **Reading speed.** Szarkowska & Gerber-Moron (2018, *PLoS ONE* 13(6), "Viewers can keep up
   with fast subtitles: Evidence from eye movements", 74 viewers, 12/16/20 cps) found viewers
   read subtitles as well as follow the image even at 20 cps, and that fast subtitles did not
   reduce comprehension or enjoyment. The classic "six-second rule" is about 12 cps. Combined
   with the Netflix CJK ceiling this gives the window `[4, 12] cps` used by `required()`: the
   reading time follows the speech rate between those bounds instead of a fixed duration.
2. **Segmentation at syntactic/morphological boundaries.** Perego et al. (2010, *Media
   Psychology*) and the 2021 *Journal of Eye Movement Research* 11(4) study (hearing, deaf and
   hard-of-hearing viewers, English/Polish/Spanish) found non-syntactic segmentation increased
   self-reported cognitive load (difficulty, effort, frustration) and changed eye-movement
   patterns, though comprehension scores did not drop. The practical conclusion is to prefer
   morphological phrase boundaries even where comprehension is unchanged: `boundaries()` and
   `semantic_break()` (interjection opening, closing particle `終助詞` incl. IPADIC's compound
   `副助詞／並立助詞／終助詞`, `サ変接続` argument leaning) drive page and line breaks, and the
   native `Segmenter` mirrors the same rules.
3. **Line breaks.** Gerber-Moron et al. (2018, *Journal of Eye Movement Research* 11(3)) found
   viewers prefer line breaks at syntactic units and read them faster. The layout keeps phrase
   breaks ahead of width balance where they conflict.
4. **Synchronisation.** Studies of caption lag (e.g. Eurospeech 1999; ACM 2019 QoE study) place
   the perceptible tolerance for caption/audio offset at roughly ±0.1-0.2 s for in-sync speech
   and report quality degradation grows with persistent lag. This is why start times snap to the
   measured onset (CTC/voice) rather than the recognizer token start, and why a page is opened at
   its first grapheme's onset.
5. **Speech end and energy.** Energy/VAD-based endpointing (e.g. ICASSP 2023 end-of-speech
   estimation; Silero VAD used in `caption_voice_onset` and native `engines::voice_spans`)
   detects the real end of voiced speech more tightly than ASR token boundaries, which overshoot
   into pauses. `voiced_stop()` in Python and `end_with_the_voice()` in native move a page's
   speech end to the measured pause/voice-span end within `VOICE_ONSET_REACH_SECONDS` (0.6 s),
  using the page's last grapheme onset as the reference so a page whose last onset sits inside
  a pause keeps its recognized end. Native paging also breaks a page at a measured pause between
  Silero voice spans even when the recognized token times stretch across it.
   The 0.5 s `LINGER` past the measured speech end is the Netflix out-time rule; it is capped by
   `MAX_LINGER = MIN_DISPLAY` so nothing stays stale over a silence.

### Quantitative synthesis (comprehension effects)

The comprehension outcomes of the two primary studies above are directly comparable on
partial eta-squared (ηp²) from their reported ANOVAs. Converting ηp² to r = √ηp² and pooling
Fisher z = atanh(r) weighted by N−3 (fixed effects):

| Study / outcome | ηp² | N | r | d |
| --- | --- | --- | --- | --- |
| Szarkowska & Gerber-Morón 2018 Exp. 1, speed (12/16/20 cps) × comprehension | .002 | 74 | .045 | 0.090 |
| Szarkowska & Gerber-Morón 2018 Exp. 2, speed (12/20 cps) × comprehension | .000 | 69 | .000 | 0.000 |
| JEMR 11(4):27 Exp. 1, segmentation (SS/NSS) × comprehension | .006 | 74 | .077 | 0.155 |
| JEMR 11(4):27 Exp. 2, segmentation × comprehension (deaf/HoH/hearing) | .016 | 46 | .126 | 0.255 |

Pooled: r = 0.056 (d = 0.113, 95% window across studies 0.00–0.26), Q(3) = 0.47, I² = 0 %.
Neither faster presentation (up to 20 cps) nor non-syntactic segmentation measurably changes
comprehension; the pooled effect is below the 0.2 "small" threshold. The measurable costs are
on the *process* measures instead: NSS raises difficulty/effort/frustration (main effect on all
three; Spanish simple effect on difficulty ηp² = .434, d = 1.75), and in English clips *slow*
subtitles raise frustration (ηp² = .395, d = 1.62) while Polish viewers expend more effort at
20 cps (ηp² = .414, d = 1.68). Design consequence: keep the reading-rate window at
[4, 12] cps (do not slow pages further; slower pages cost re-reading and enjoyment), and spend
the effort on morphological page/line boundaries rather than on lengthening display time.

## Logic review (how the constants compose)

- **Start:** grapheme onsets come from forced alignment (`speech_onsets`, CTC) or the
  recognizer's split; pages open at the first drawn grapheme; `voice_aligned` / native
  `start_with_the_voice` wait for the voice when a page starts inside a measured pause and move
  a page to an unclaimed voice start just before its onset (matching `unclaimed_voice`).
- **End:** the page's speech end is the measured voice end after its last onset (audio volume,
  see above), then `held_end` applies `max(MIN_DISPLAY, morae / clamp(speech rate, 4, 12) cps)`
  plus `LINGER`, bounded by `MAX_LINGER`, `MAX_DISPLAY`, and `MIN_GAP_FRAMES` before the next
  page; a remaining gap under `CHAIN_GAP` is closed to the minimum gap.
- **Boundaries:** morphological `boundaries()` decide phrase/word ends for silence splits and
  page costs; `semantic_break()` forces a page before an interjection and after a closing
  particle. Both Python and native use the same rules; the native port added
  `Segmenter::semantic_break` so grouping matches `caption_timing._reset_context`.
- **Not claimed:** no study supports exact frame values for Japanese live streams; the constants
  are standards-derived bounds, validated against this repository's synthetic fixtures and
  deliveries, not a new perceptual experiment.

## Additional research and meta-analysis (2026-12-22)

Added studies (checked against the published sources on 2026-12-22):

| Study | Design | Result relevant to timing/animation |
| --- | --- | --- |
| Szarkowska & Gerber-Morón (2018), *PLoS ONE* 13(6): e0199331 | Exp. 1: 74 English/Polish/Spanish viewers, 12/16/20 cps, Hungarian audio; Exp. 2: 69 viewers, 12/20 cps, English audio | Comprehension unaffected by speed: Exp. 1 F(2,140)=0.114, p=.892, ηp²=.002; Exp. 2 F(1,66)=.012, p=.913, ηp²=.000. Slow subtitles caused more re-reading, frustration and less enjoyment. |
| Kruger, Wisniewska & Liao (2021), *Applied Psycholinguistics*, DOI 10.1017/S0142716421000503 (data from Liao, Yu et al. 2020) | 31 native English speakers, 12/20/28 cps, eye-tracking, comprehension questions after each clip | Comprehension accuracy M=0.74 (SD=0.44) and declined significantly from 20 to 28 cps: b=-0.49, SE=0.21, z=-2.31, p=.02. Faster subtitles also produced more incomplete reading (words skipped after the right-most fixation) and fewer rereadings. |
| Perego et al. (2010), *Media Psychology*; JEMR 11(4):27 (2021) | Hearing, deaf and hard-of-hearing viewers; syntactic vs non-syntactic segmentation (English/Polish/Spanish) | Non-syntactic segmentation raised self-reported difficulty/effort/frustration and changed eye movements without lowering comprehension scores. |
| Gerber-Morón et al. (2018), *JEMR* 11(3) | Line-break placement at syntactic units | Viewers preferred syntactic line breaks and read them faster. |

**Synthesis (speed × comprehension).** Pooling the speed–comprehension effects of Szarkowska &
Gerber-Morón (2018) Exp. 1 and Exp. 2 gives a negligible effect (ηp² .002 and .000; pooled
ηp² < .001). Kruger et al. (2021) locate the break point between 20 and 28 cps (b=-0.49,
p=.02): up to 20 cps comprehension held, at 28 cps it declined and reading became incomplete.
The reading-time window [4, 12] cps used by `required()` (12 cps ceiling, 4 cps floor) sits
below that break point: it keeps the fast ceiling conservative for Japanese live captions and
avoids the slow-subtitle penalty (re-reading, frustration) found at the 4 cps floor. The
segmentation evidence (Perego 2010; JEMR 11(4):27) supports spending the remaining effort on
morphological boundaries rather than lengthening display time.

**Synthesis (display duration / out-time).** No added study contradicts the Netflix/EBU bounds
already used: out-time at least 0.5 s past the speech end (`LINGER`), capped at `MAX_LINGER =
MIN_DISPLAY`, and minimum gap 2 frames (`MIN_GAP_FRAMES`). The added speed evidence argues
against raising the fast reading ceiling beyond 12 cps for a hold decision; the current
`held_end` uses `MORA_FAST_READING_CPS = 12 * 1.066` morae/s, matching that ceiling.

## Additional research (2026-12-24)

- **Punctuation and attention.** Multilingua (2023), *Attention-consuming or attention-saving: an
  eye tracking study on punctuation in Chinese subtitling of English trailers*, DOI
  `10.1515/multi-2022-0138`: 62 participants watched 10 English trailers with Chinese subtitles
  either with punctuation marks or with spaces. Punctuation did not significantly change
  attitudes toward the films, while the version without punctuation caused less fixation on the
  subtitles (more attention left for the visuals). Design consequence: keep terminal punctuation
  off displayed caption ends (`without_full_stops` / `strip_full_stops`); punctuation stays a
  boundary cue in `break_costs` rather than a displayed ornament. This is a single study without
  a comprehension effect size in the abstract, so it is not pooled with the earlier comprehension
  meta-analysis.
- **Chinese 5 vs 9 cps speed study (2026).** Jia, Szarkowska & Díaz-Cintas (2026), *The impact
  of subtitle speed on viewers: a mixed-methods eye-tracking study on Chinese interlingual
  subtitling*, *Perspectives*, DOI `10.1080/0907676X.2026.2686722`: 31 native Chinese speakers
  watched clips from *The Chair* with Chinese subtitles at 5 and 9 cps (minimum subtitle
  duration 1 s to avoid ghost titles). Comprehension was not significantly different (weak
  Cohen's d), but 9 cps significantly lowered recall (moderate effect), raised all three
  cognitive-load indicators (difficulty, effort, frustration; moderate effects) and shortened
  dwell time / reduced revisits (p < .001). Design consequence: the 12 cps ceiling protects
  comprehension but not necessarily processing depth or reported effort for CJK viewers; fast
  pages that remain below the 12 cps cap should stay visible as `fast` audit findings rather
  than being assumed free. This study is not pooled above because the abstract/report does not
  give ηp² or exact d values.
- **L1 vs L2 processing (2025).** Szarkowska, Ragni, Szkriba, Orrego-Carmona & Black (2025),
  *The effect of subtitle speed and individual differences on subtitle processing in L1 and L2:
  an eye-tracking study on intralingual English subtitles*, *The Journal of Specialised Translation*
  44, 105–125, DOI `10.26034/cm.jostrans.2025.8471`: 83 participants (33 L1, 50 L2 Polish
  speakers) watched English videos with intralingual subtitles. L2 viewers were more affected by
  faster subtitles — more time in the subtitle area, fewer skipped words and lower recall — and
  age, working memory, prior audiovisual exposure and subtitling familiarity also influenced
  processing. Design consequence: keep `fast` pages visible in the audit and treat 12 cps as a
  comprehension ceiling, not proof of equal processing for L2 viewers.
- **Ghost subtitles (2025).** Kruger & Liao (2025), *Busting “ghost subtitles” on streaming
  services*, *Translation & Interpreting* 17(2), 38–54, DOI `10.12807/ti.117202.2025.a03`: a
  major-streaming-platform subtitle corpus had almost 15% of subtitles faster than 20 cps and
  almost 8% shorter than 1 s; eye-movement data from 109 participants in two experiments found
  processing latencies around 400 ms for fast subtitles up to around 700 ms at 12 cps (580–760
  ms across audio conditions). Subtitles meeting minimum-duration / maximum-speed rules can still
  vanish before gaze shift and reading finish. Design consequence: the `fast` detector and its
  12 cps ceiling are minimum safety checks; a gaze-shift latency margin remains a hypothesis, not
  a constant change, until measured on live captions.
- **Replication study (2024).** Szarkowska, Ragni, Orrego-Carmona, Black, Szkriba, Kruger,
  Krejtz & Silva (2024), *The Impact of Video and Subtitle Speed on Subtitle Reading: An
  Eye-tracking Replication Study*, *Journal of Audiovisual Translation* 7(1), 1–23, DOI
  `10.47476/jat.v7i1.2024.283`: direct replication of Liao et al. (2021) at 12/20/28 cps with
  British, Polish and Australian English viewers; most original video/speed effects replicated,
  with native/non-native differences in wrap-up, word-frequency and word-length effects. Design
  consequence: supports the current speed window and fast-page detector; no new constants.
- **Captioned viewing and L2 vocabulary meta-analysis (2025).** Kurokawa, Hein & Uchihara
  (2025), *Incidental Vocabulary Acquisition Through Captioned Viewing: A Meta-Analysis*,
  *Language Learning* 75(4), 939–987 (first published 10 Dec 2024), DOI `10.1111/lang.12697`: 89
  effect sizes from 49 primary studies; captioned viewing improved
  incidental L2 vocabulary learning with a medium effect, g = 0.56, 95% CI [0.38, 0.73],
  p < .001 (moderators: instructional level, target audience, vocabulary pretest). Design
  consequence: keeping captions readable and timely matters beyond comprehension scores; fast
  pages can undermine learning benefits. It is an L2 vocabulary outcome, not a timing/reading-
  speed effect size, so it is not pooled with the comprehension meta-analysis above.
- **Reception research evidence map (2025).** Antonini & Bucaria (2025), *Beyond the Screen: A
  Systematic Review of Perception/Reception Studies in Interlingual Dubbing and Subtitling*,
  *Journal of Audiovisual Translation* 8(2), DOI `10.47476/jat.v8i2.2025.371`: 93 English-language
  publications (1990–2024) across Scopus, BITRA, TSB and Web of Science; reception/perception
  research grew especially since 2017–18 but remains a fraction of AVT research, and small case
  studies with non-randomized sampling remain prevalent. Design consequence: timing/segmentation
  constants stay standards-derived; single-study findings remain hypotheses until replicated or
  randomized.
- **Policy hypothesis test (2026-12-24, rev-42 delivery `replay-7720574118705597236`, 2,777
  titles):** `short` 143; pages above the 12 cps mora ceiling (`fast_12`) 138; above a 9 cps
  ceiling 696 (558 additional, ~25% of titles); above 6 cps 1,762. Lowering the hold ceiling to
  9 cps would flag hundreds of pages that cannot be held longer without delaying or overlapping
  the next caption. Decision for now: keep the 12 cps hold ceiling, keep `fast` as an audit
  finding (not a timing change), and revisit only with live-caption preference/recall evidence.
