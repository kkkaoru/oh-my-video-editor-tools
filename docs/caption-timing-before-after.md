# Caption timing: before/after measurements

Recording `replay-7722058303111826177` (rate 30 fps, 1,638 pages, 83,589 frames). Speech end is
the recognizer token end of the page's last matched token (`speech-onsets-voice-v1.json`).
"gap0" = pages whose `endFrame` equals the next page's `startFrame` (the caption stayed until
the next caption appeared). "overhang" = `endFrame - speech end` in frames.

| measure | before (end = next page start) | after (voiced_stop + held_end, token ends only) | rebuilt delivery plan (with audio voice map) |
| --- | --- | --- | --- |
| gap0 pages | 1637 / 1638 | 246 | 408 |
| overhang > 0.5 s (15 frames) | 383 | 226 | 251 |
| overhang > 0.83 s (MAX_LINGER, 25 frames) | 136 | 0 | 15 |
| mean overhang (frames, pages > 0) | 12.5 | 10.2 | 9.8 |

The 15 pages still above MAX_LINGER in the delivery plan are pages whose measured pause starts
later than the ASR token end (the voice map reaches up to `VOICE_ONSET_REACH_SECONDS` = 0.6 s
past the token end), so their hold is anchored to the later measured stop, not a stale token end.

## Detection

- `caption_revision.audit --voice` now also prints `after speech` findings from
  `lingering_findings(plan, voice)`: a page whose `endFrame` exceeds what `voiced_stop` +
  `held_end` allow (tolerance 1 frame). Test:
  `tests/test_caption_revision.py::test_audit_voice_names_a_page_held_after_its_speech`.
- Existing detectors still run together: `caption_defects.audited` (holes, overlaps, repeats,
  stale SRT, line breaks, flattened breaks, late onset) and `caption_revision.audit --voice`
  (crowded, sparse, voiceless, before/after voice, silence inside).

## Verification run

- `pytest tests/test_caption_revision.py -q -k 'lingering or audit_voice'`: 2 passed, 136
  deselected in 16.89 s.
- Earlier caption suite (revision/display_hold/linguistics/plan/fixed_y_job): 414 passed in
  16.76 s.
- Native `end_with_the_voice`/`held_end` mirrors `voiced_stop`/`held_end`; tests
  `a_page_ends_where_the_delivered_voice_stops`, `a_page_ends_at_the_first_pause_after_its_last_onset`,
  `a_hold_lingers_past_its_speech_and_stops_before_stale`, `a_kanji_dense_page_is_held_longer_than_the_same_kana`.

## Speech timing and reveal animation fixes (2026-12-23)

While re-paging and wrapping on word/POS boundaries (`natural_breaks` + `respace_stalled` /
`respace_crammed` / `voice_aligned`), the delivery's own voice map (recording
`replay-7722058303111826177`, pipeline-45e037d426c3 movie) showed:

| measure | before | after |
| --- | --- | --- |
| `caption_defects.reveal` (stalled/flash/leading/ending) | 288 (all stalled) | 0 (after `respace_stalled` + `without_full_stops` + `respace_crammed`) |
| `caption_plan.held_pages` (grapheme held across a silence) | 17 | 0 (after re-paging at `voice.quiet` + trailing-mark clamp) |
| `caption_revision.lingering_findings` (end past allowed speech hold) | 66 (0.07 s each) | 0 (after `held_page_ends` trims stale ends) |
| `voice_findings` (first grapheme off its voice) | 0 | 0 |

Fixes:
- `voice_aligned`: when a page is moved onto its voice and the previous page is trimmed, it now
  leaves `MIN_GAP_FRAMES` (2 frames) before the moved page instead of ending exactly on its start
  (the 0-gap pages were flagged 2 frames past `held_end`). Test:
  `test_moving_a_page_up_ends_the_last_page_with_the_minimum_gap`.
- `held_page_ends`: computes each page's hold from its last measured onset with
  `caption_display_hold.held_end` (bounded by the next page's start), so short pages are held into
  the gap ("待って" 0.23 s -> 0.8 s) and stale ends left by earlier onset fitting are trimmed
  (pages ending up to 1.9 s after speech became 0 lingering findings).
- `split_at_silences`: a trailing unspoken mark after a silence ("あははん?"'s "?" at 69735 after
  the 69714-69725 silence) is clamped before the pause instead of holding "ん" across the
  silence. Test: `test_a_trailing_unspoken_mark_is_shown_before_the_silence`.
- Re-paging the same plan with the current pager: held 17 -> 0, lingering 66 -> 0, reveal 288 ->
  0, short pages 83 -> 88 (dense fast speech, now detected by `caption_plan.short_pages`/`fast_pages`).
- `caption_plan.REVISION` / `caption_revision.REPAGED_REVISION` are now 42: new plans stamp 42,
  and old revision-41 plans are recognized as older and re-paged/re-timed with these fixes on
  `caption_revision upgrade` / `scan` and the pipeline's `caption-plan` step.
- `pytest tests/test_caption_revision.py tests/test_caption_silence_paging.py
  tests/test_caption_plan.py tests/test_caption_defects.py tests/test_pipeline_completion.py -q
  --no-cov`: 356 passed.

## Speed work (SIMD/Metal)

- YOLO detector batch 32 on MPS: 348 -> 380 fps (batch 64 no faster), measured in
  `edits/work/75Qi-speed`; `source_vertical` passes `--batch 32` and caps at 32 because a
  larger batch failed with "Invalid array size" (youtube-Yah7uwSSB8g-c0006).
- Caption export scaling already uses Accelerate vImage; music analysis uses vDSP FFT.
