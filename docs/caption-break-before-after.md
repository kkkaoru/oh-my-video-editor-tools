# Caption break naturalness: detection and before/after

Unnatural subtitle page and line breaks are detected by `caption_revision.break_findings` and
printed by `python -m replay.caption_revision audit PLAN` / `audit PLAN --voice`. Each finding
names its frame, kind (`page`, `line`, `inside word`, `stray line`, `sentence inside`,
`repeat`, and with `--voice` the voice findings) and the words around the break.

## What the detectors use

- **Morphological analysis** (`caption_linguistics.boundaries`, IPADIC features, mecari accent
  phrases, the glossary): `break_costs` prices every grapheme boundary — clause, closing particle,
  connective, particle, plain phrase, leaning word, word split, inside a morpheme.
- **Mora counts** (`caption_display_hold.beats` / `asr_dtw_timing.mora_beats` via mecari):
  a line of one or two morae is a stray line even when it is written in more graphemes
  (`きょう` = 3 graphemes, 2 morae), and a page of one or two morae is a stray page in paging
  (`STRAY_MORAE = 2`).
- **Speech volume** (`caption_revision.voice_map` / `silent_spans`): a measured drop in the voice
  for `BREATH_PAUSE_SECONDS` (0.25 s) between two grapheme onsets is a breath. A break at a
  measured breath is a clause break in paging (`break_cost` → `CLAUSE_COST`) and is not
  reported as an unnatural break in `break_findings(plan, voice=...)` (only inside-word splits
  stay findings). The same pause rule is in native `captions.rs` (`phrase_cost` with
  `voice_pauses` and `BREATH_PAUSE_SECONDS`, `Run::segmenter.mora_beats` for stray pages).

## Before / after

`python -m replay.caption_revision compare BEFORE.captions.json AFTER.captions.json [--voice]`
prints per-kind counts and the reduction. On `replay-7722058303111826177` (1,638 pages, 30 fps),
re-paging the delivered titles with `natural_breaks` using the same audio voice map:

| kind | before | after |
| --- | --- | --- |
| page | 30 | 19 |
| line | 14 | 13 |
| inside word | 8 | 5 |
| stray line | 14 | 5 |
| repeat | 5 | 5 |
| **total** | **71** | **47** |

`reduced: 24 (33.8%)` (measured with `--voice`; without the voice map the delivered plan has
64 findings and the new paging 47). The voice map was measured from the delivery movie
(6,728 word gaps, 462 silences).

Artifacts: `edits/work/break-before-after.json`, `edits/work/break-before-after.py`.

## Verification run

- `pytest tests/test_caption_revision.py -q`: 142 passed (includes
  `test_a_line_of_one_or_two_morae_is_a_stray_line`,
  `test_a_measured_breath_makes_a_leaning_page_break_natural`,
  `test_a_measured_breath_makes_a_leaning_break_cheap_to_page_at`,
  `test_compare_reports_the_reduced_unnatural_breaks`).
- Native `cargo test --lib captions::tests::a_measured_breath_makes_a_phrase_break_natural`
  and `captions::tests::a_page_of_one_or_two_morae_is_a_stray_page`: passed.
- `pytest tests/test_caption_defects.py tests/test_caption_revision.py tests/test_caption_plan.py -q --no-cov`: 278 passed (includes `test_reveal_names_a_stalled_and_a_flash_page` and `test_upgrading_spreads_a_stalled_reveal`).

## Animation / reveal naturalness (2026-12-22)

- **Stalled reveal fix:** `caption_plan.respace_stalled` is now applied in
  `caption_revision.upgraded` and `recording_caption_steps.caption_plan_step` (after
  `respace_crammed`, with a final `respace_crammed` so the respaced words keep their own
  frames). On the delivered plan of `replay-7722058303111826177` (1,638 titles):
  stalled pages **288 → 0**, crammed pages **0 → 0**, leading/ending marks 0, unnatural breaks
  unchanged at 71 (47 with the voice map after re-paging). A page that held one grapheme while
  the rest of its words waited now spreads its words between the measured first and last
  onsets.
- **Reveal defect detection:** `caption_defects.reveal(plan)` reports `flash-reveal`
  (graphemes landing in one burst / on one frame), `stalled-reveal` (one grapheme held while
  the rest wait), `leading-mark` and `ending-mark`. It is part of
  `caption_defects.audited` / `python -m replay.caption_defects MOVIE`, so animation
  defects are detectable together with the layout/SRT defects. `python -m replay.caption_plan
  audit PLAN` additionally reports crammed/stalled/held/leading/ending marks.
- **Display timing / end timing:** `voiced_stop` (measured voice pauses) + `held_end`
  (mora reading rate, `LINGER`, `MAX_LINGER`, `MIN_GAP_FRAMES`, `CHAIN_GAP`) and
  `lingering_findings` (audit --voice `after speech`) remain as the timing gate; see
  `docs/caption-timing-before-after.md`.
- **Additional literature/meta-analysis:** `docs/caption-timing-evidence.md` now adds
  Szarkowska & Gerber-Morón (2018) Exp. 2, Kruger, Wisniewska & Liao (2021) (12/20/28 cps;
  comprehension decline 20→28 cps, b=-0.49, p=.02) and a synthesis supporting the [4, 12] cps
  reading window.

## Silent-section page breaks and issue counts (2026-12-25)

- `caption_revision._silence_parts` no longer clamps a page across a silence when no phrase end
exists: it cuts at the silence boundary (`point = first`) so words after the pause open a new
page instead of appearing on the same page before the pause.
- Detection/evaluation: `silence_findings` reports pages reading across a measured silence;
`caption_plan audit` now includes `silence` (frame/seconds/detail) and `silenceCount` when the
movie is available, and exits non-zero while any remain; `caption_revision.compare_plans(...)`
accepts `silences` and includes `silence inside` in before/after totals and `reduced` counts.
- Native `captions.rs` `silence_breaks` now breaks at every silent section where `may_break_line`,
even without a phrase end; updated tests `a_silence_without_a_phrase_end_still_breaks_the_page`
and `a_silence_before_a_dependent_word_still_breaks_the_page`.
- Verification: `pytest tests/test_caption_silence_paging.py tests/test_caption_revision.py
tests/test_caption_plan.py -q --no-cov` 309 passed; `cargo test --lib captions::tests` 177
passed; `cargo fmt -- --check` clean.

## Open investigation (2026-12-24)

- Newest rev-42 delivery `replay-7720574118705597236` (2,777 titles) audit:
  `crammed` 0, `stalled` 0, `endingMarks` 0, `leadingMarks` 0, `short` 143, `fast` 138
  (`held` unchecked: movie absent locally); `caption_defects.audited` has 2 `overflow` + 25
  `repeat` findings.
- Overflow lines: `今日もいらっしゃいいらっしゃい` (14263-14342) and
  `メッセージカード付きブロマイド` (87257-87347), 1,244 px at the 82.96 pt face against the
  972 px safe zone. Native caption-part placements are growing carried titles
  (`ありがとう今日も\nいらっしゃい`, `いらっしゃい\nミラチさんリスナーが`,
  `台座っていうか\nメッセージカード付き`, `カード付き\nブロマイドか`).
- Hypothesis: joining carried/growing placements into the final title adds words to an existing
  line without re-wrapping; 25 graphemes exceed the ~22-grapheme capacity of two 972 px lines at
  82.96 pt, so the fallback keeps an over-width line.
- Verification (2026-12-24): running the current `natural_breaks` on the delivery titles and
  their full speech runs (350 and 175 titles) splits both over-width pages with no overflow; a
  revision-41 `upgraded` on the affected subsets also produces no overflow, so the pager itself
  is not the source. Found a real gap in `join_word_pages`: it merged pages when the first line
  was no longer than the plan's longest line in **graphemes**, without checking rendered width,
  so a plan containing a 15-grapheme line could merge another 15-grapheme line past the safe
  zone. Fixed by passing plan width/style and requiring `lines_fit` before merging; regression
  test `test_joining_a_word_split_never_creates_an_over_width_line`; `tests/test_caption_revision.py`
  144 passed. Guard reproduction (2026-12-24): calling `join_word_pages` on the two pages without
  `width/style` merges them into `今日もいらっしゃいいらっしゃい\nミラチさんリスナーが` (over-width);
  with `width=972, style={"fontSize": 82.96}` it refuses the merge (`pairs == []`).
- Full `natural_breaks` on all 2,777 delivery titles (2026-12-24) produced 9 apparent overflow
  lines of 995.5 px, but every one ends in `、` (e.g. `しましょうねこんばんは、`); `shown_edges`
  trims terminal marks from width because `upgraded` strips them with `without_full_stops`, so
  those 9 are a probe artifact of calling `natural_breaks` alone (width without the comma is
  912.5 px). The delivery's two real overflow lines are 15-grapheme 1,244 px lines with no
  trailing mark; the `join_word_pages` width guard prevents creating that shape in future
  merges.
- Full `upgraded` re-page probe (2026-12-24, `probe-full-upgraded.py`, revision-41 input on all
  2,777 titles): **overflow 2 → 0**, titles 2,777 → 2,744, short 143 → 116, fast 138 → 155,
  stalled 0, crammed 0, leading 0, ending 0. The two real 15-grapheme overflow pages are cleared
  by the latest logic; the remaining short/fast pages are dense fast speech kept visible by the
  audit detectors.
- Second recent rev-42 delivery `replay-7722429669710121734` (2,721 titles, movie absent locally):
  `crammed` 0, `stalled` 0, `leadingMarks` 0, `endingMarks` 0, **overflow 0**, `reveal` empty,
  `short` 175, `fast` 119; `caption_defects.audited` only `repeat` (37). No overflow/reveal issue
  here; remaining short/fast pages are dense speech.
- Short/fast gap analysis (2026-12-24, both rev-42 deliveries): on `replay-7720574118705597236`
  all 143 short pages have next-start gap ≤2 frames (0 with gap >2) and all 138 fast pages have
  gap ≤2; on `replay-7722429669710121734` 174 of 175 short pages have gap 0–2 (one `よいしょ`
  at 111922–111946 has a 31-frame gap; current `held_page_ends` gives 111947 = 25 frames /
  `MIN_DISPLAY`), and 116 of 119 fast pages have gap ≤2 (3 with gap >2, max 72). The remaining
  short/fast pages are adjacent to the next page or dense fast speech; no systemic room to hold
  them longer.
- The one short page with room (`よいしょ`, 111922–111946, 31-frame gap on
  `replay-7722429669710121734`) was a real hold gap: the final `split_at_silences` ended a part at
  the silence start (`quiet`) without `held_end`. Fixed `_silence_parts` with `held_at_silence` so
  a part before a silence is held into the gap up to `MIN_GAP_FRAMES` before the next voice;
  updated the no-phrase-end and trailing-mark tests to expect the held end; added
  `test_a_short_page_before_a_silence_is_held_into_it`;
  `tests/test_caption_silence_paging.py tests/test_caption_revision.py`: 182 passed (broader
  targeted suite 358 passed). Verification: on the delivered title the page already ended at
  `quiet` (111946), so direct `split_at_silences` leaves it; a spanning title gives
  `held_at_silence('よいしょ', 111922, 111946, 111977, 30) = 111961` and `split_at_silences`
  yields `(111922, 111961, 'よいしょ')`, while `held_page_ends` gives 111947. The delivered
  page's 24-frame end is therefore an old-plan/quiet-end artifact; the current split path holds
  it. Native `captions.rs` already reflects the same hold through `build_cues`/`held_end` with
  the next page start; targeted `cargo test --lib` checks
  `a_short_cue_keeps_the_minimum_gap_before_the_next_cue` and
  `silence_after_a_group_keeps_its_last_page_readable` passed (2026-12-24).
- Newly appeared rev-42 YouTube deliveries (2026-12-24): `youtube-p1sXPF4Uar0-c0000`
  (341 titles, pipeline-492258043a9a: 7 repeat, short 9, fast 9, overflow 0;
  youtube-5d1dce4cf83e: 7 repeat + 4 stale-srt, short 9, fast 9, overflow 0) and
  `youtube-p1sXPF4Uar0-c0002` (360 titles, pipeline-4fc72ffcef22: 10 repeat, short 29, fast 26,
  overflow 0; youtube-a0fbf22d1bab: same 10 repeat, short 29, fast 26, overflow 0). No overflow
  or reveal defects; repeats/stale-srt are the existing duplicate-text / sidecar findings.
  Additional rev-42 YouTube deliveries audited (2026-12-24 08:57): `youtube-p1sXPF4Uar0-c0001`
  (pipeline-5d94f98f72ff, 367 titles: 10 repeat, short 35, fast 27, overflow 0) and
  `youtube-p1sXPF4Uar0-c0003` (youtube-835f15af76d6, 311 titles: 9 repeat, short 10, fast 12,
  overflow 0; pipeline-213959b2522b: same 9 repeat, short 10, fast 12, overflow 0). All new
  YouTube rev-42 deliveries have overflow 0 and no reveal defects. More audited (2026-12-24
  09:28): `youtube-p1sXPF4Uar0-c0004`/pipeline-c7d8056df4c5 (333 titles: 0 defects, short 23, fast
  15, overflow 0); `youtube-p1sXPF4Uar0-c0001`/youtube-b804d3d9828f (367 titles: 10 repeat, short
  35, fast 27, overflow 0); `youtube-p1sXPF4Uar0-c0007`/pipeline-e061f3e3dea1 (263 titles: 2
  repeat, short 15, fast 7, overflow 0); `youtube-p1sXPF4Uar0-c0008`/youtube-27eafb7d082f (257
  titles: 1 repeat, short 17, fast 9, overflow 0). All overflow 0. Later deliveries
  (2026-12-24 09:58): `youtube-p1sXPF4Uar0-c0005` (pipeline-d60fb38e6c4f / youtube-619db2aa3e7b,
  326 titles: 3 repeat, short 24, fast 9, overflow 0) and `youtube-p1sXPF4Uar0-c0006`
  (pipeline-a2e4e0ff41b7 / youtube-be7074091c7e, 315 titles: 4 repeat, short 10, fast 13,
  overflow 0). All new YouTube rev-42 deliveries remain overflow 0 with no reveal defects.

## Short pages (minimum display time) and paging speed (2026-12-23)

- **New problem found:** on the delivered plan of `replay-7722058303111826177` (1,669 titles)
  90 pages are shown for less than the 5/6 s minimum display time (`caption_display_hold.
  MIN_DISPLAY`, EBU 1052F / Netflix), including one single-frame page (「えっ?」 at 0.03 s).
  `caption_plan.short_pages(plan)` now detects them and `python -m replay.caption_plan audit`
  reports `short` and exits non-zero; `caption_plan.REVISION` / `REPAGED_REVISION` moved to 42
  (from 41, which covered the earlier mora/voice paging) so existing revision-41 plans are
  re-paged and timed with the latest logic on upgrade.
- **Reduced by re-paging:** with the current pager (mora stray pages/lines, measured breath
  pauses, and `line_tier` now avoiding a one-or-two-mora line as well as a one-or-two-grapheme
  line) re-paging the newer 1,669-title plan without the voice map gives **short pages 90 → 52**
  and **unnatural breaks 62 → 53**. With the movie's voice map (1,638-title plan), re-paging
  gives **unnatural breaks 71 → 48** and **short pages 83 → 70** (pages 1,638 → 1,683). Short
  pages also fell further after two holding fixes: `pin_silences` / `natural_breaks` now hold a
  short page into the gap before the next voice with `caption_display_hold.held_end` (a
  '待って' page was 0.23 s before 0.63 s of silence, now 0.8 s), and `join_split_words` measures
  the speech gap rather than the held display gap so a pause never makes a split word look
  joined.
- **Speed (SIMD + caching):** `caption_revision.speech_run` builds a per-grapheme mora prefix
  with `numpy.cumsum` (SIMD) once per run, so `page_cost` / `stray_lines` / `line_tier` read a
  page's morae in O(1) instead of starting the mecari analyzer for every candidate page;
  `break_costs` is LRU-cached and `mecari.available()/_paths()` are cached. `natural_breaks` on
  60 titles fell **5.68 s → 1.89 s** (~3×) and 1,669 titles now take **5.51 s** (the earlier
  profile had 5.4 s of mecari `readline` for just 60 titles). Existing Metal/SIMD work (MPS
  batching in `source_vertical` / `source_matte_local`, numpy in `export_upscale`) is unchanged.
- **Second new detector (fast reading):** `caption_plan.fast_pages(plan)` finds pages that meet
  the minimum display but are still shorter than `caption_display_hold.required` at the 12 cps
  ceiling; `caption_plan audit` reports `fast` and exits non-zero (latest plan: `short` 90,
  `fast` 48). These are dense fast-speech pages whose required time exceeds the available speech
  window; the detector makes them visible without changing timing.
- **Tests:** `pytest tests/test_caption_revision.py tests/test_caption_silence_paging.py
  tests/test_caption_plan.py tests/test_caption_defects.py tests/test_pipeline_completion.py -q
  --no-cov` passed (354 passed; includes
  `test_a_page_shown_for_less_than_the_minimum_display_is_found`,
  `test_audit_reports_a_short_page_and_exits_nonzero` and
  `test_a_boundary_inside_a_silence_is_pinned_and_held_before_the_next_voice`).
