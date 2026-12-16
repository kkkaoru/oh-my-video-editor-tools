# remiqora parity

Every file under `/Users/kkk4oru/ghq/github.com/inikolax/remiqora/frontend/src` and what this app
does in its place. "Task" is the entry in the build log (`edits/work/mge/t<N>`) that landed it.

Read it as an audit, not a promise: a row marked **not applicable** says why the thing cannot exist
here (a different engine, a browser-only concern), and a row marked **open** is work still to do.

## Composables

| remiqora | What it does | Here |
| --- | --- | --- |
| `audioPlayback.ts` | one player per song | `LibraryPlayer`, `TimelinePlayer`, `ScorePlayer`, `TakeComparePlayer` (t23, t24, t27) |
| `formatCreated.ts` | "3 days ago" on a card | relative date on the card/row |
| `formatDuration.ts` | m:ss | shared duration text |
| `styleTags.ts` | prompt → tag pills | `StyleTags` (t26) |
| `useAceMusicLive.ts` | hear the take while it is written | `LiveTake` + `LiveListenPlayer` (t64) |
| `useAutoTitle.ts` | name a song from its words | `TitleSuggester` (t56) |
| `useCoverDescribe.ts` | a model describes the cover picture | **not applicable**: covers are drawn procedurally (`CoverStudio`, t10, t61), there is no image model |
| `useDateFilterSort.ts` | date presets, "N of M" | `LibraryDatePreset` + `LibraryQuery` (t67) |
| `useDialogA11y.ts` | focus in, Tab trapped, Escape closes | SwiftUI sheets: focus and Escape are the framework's; each sheet has a 閉じる button |
| `useDismiss.ts` | popup closes on a press outside or Escape | SwiftUI menus and popovers |
| `useEngineStart.ts` | start the engine, show progress | `GenerationBackend` probe + `ModelsView` 再確認 (t2, t20) |
| `useFormDraft.ts` | the form survives a reload | the song **is** the draft: every edit is written to `project.json` |
| `useFormMode.ts` | simple / detailed | かんたん / 詳細 (t17) |
| `useLoraRegistry.ts` | LoRA sets | `LoraDataset`/`LoraStore` (t16) |
| `useLyricsUnfold.ts` | lyrics take the whole form | 歌詞を広げる sheet on the editor (t69): a full-window field with a [Section] button per section |
| `useModelSwitch.ts` | pick the engine | `GenerationBackend` registry (t2) |
| `useNotesAutoAside.ts` | drift, then set the score aside | `NotesDrift` (t60) |
| `useNotesView.ts` | four ways to read the notes | piano roll / 譜面 / 歌詞で見る / ABC (t32) |
| `usePagination.ts` | page through the library | `LibraryQuery.page` (t15) |
| `useResizablePane.ts` | drag the track column | `editorTrackListWidth` (t63) |
| `useSingFromNotes.ts` | the next take sings these notes | `singNotes` (t62) |
| `useTakeCompare.ts` | A/B the takes at one position | `TakeCompareView` (t24) |
| `useTakes.ts` | the take list | takes section + `TakeCompare` |
| `useTimelineEngine.ts` | render the timeline | `Mixdown` (t65 crossfade) |
| `useTrackDownload.ts` | download in a format | `ExportFormat` + `download(_:as:)` (t43) |
| `useTrackUsage.ts` | warn when another project plays a track | **not applicable**: a library song is copied into the song that uses it (t44), so no song depends on another's file |

## Stores

| remiqora | Here |
| --- | --- |
| `aceMusic.ts`, `aceStep.ts`, `yue2.ts`, `stableAudio.ts` | one registry, four engines (t2); only ACE Music V1 Flash is installed here |
| `aiParts.ts` | arranger with variants (t52) |
| `covers.ts` | `CoverStudio` (t10, t61), bulk covers (t57) |
| `editor.ts` | `Arrangement` + `AppModel` (t3) |
| `engines.ts` | `GenerationBackend`, `RuntimePaths` (t2, t7) |
| `features.ts` | per-engine availability from the probe |
| `genQueue.ts` | `GenerationQueue` (one job at a time, survives a relaunch) |
| `idea.ts` | `IdeaComposition` + `PromptAssistant.compose` + `composeFromIdea` (t68) |
| `loraTraining.ts` | `LoraStore` (t16) |
| `marks.ts` | favourites, collections, tags, trash (`LibraryMetadata`) |
| `orchestrator.ts` | **not applicable**: one engine holds the GPU and is started per run |
| `player.ts` | transport in `AppModel` |
| `sa3Weights.ts` | **not applicable**: Stable Audio 3 is not installed |
| `scoreWorkspace.ts` | `Score` + `NotesDrift` (t31, t32, t60) |
| `settings.ts` | `ModelsView` (t20) |
| `sfx.ts` | `SampleMaker` + samples panel (t13) |
| `system.ts` | `SystemMeters` (t49) |

## Utils

| remiqora | Here |
| --- | --- |
| `abcChords.ts` | `Score.chords` + ABC writer (t11) |
| `abcInstrumental.ts` | the vocal part left out of a wordless score (t62) |
| `abcRetakeCut.ts` | `AbcRetake.cutBefore` (t59) |
| `aceHints.ts` | `HelpView` |
| `aiParts.ts` | `Arranger` (t52) |
| `bpmFromText.ts` | `TempoText.bpm` (t48) |
| `bytes.ts` | byte/duration text in `A11y` helpers |
| `dawExport.ts` | `ReaperProject` stems zip (t66) + `DawProject` (Bitwig/Studio One/Cubase) |
| `dock.ts` | **not applicable**: SwiftUI splits the window; the inspector and the timeline are native panes |
| `keyScale.ts` | `KeyScale` (t19) |
| `laneNames.ts` | lane renaming (t53) |
| `notesDrift.ts` | `NotesDrift` (t60) |
| `notesFrame.ts` | `Score` extent / bar maths |
| `notesFromText.ts` | `NotesFrom` (`own`/`yue`/`ace`/`take(n:title:)`/`track(title:)`) with `cardTitle`/`whereText`; `Project.notesFrom` records it on every path — transcribe and per-lane transcription set the take, adopting another song's notes sets that title, MIDI/ABC import and paste are the user's own — and the Notes card shows the line |
| `sa3Length.ts` | **not applicable** (Stable Audio 3 absent) |
| `scoreExport.ts` | MIDI, MusicXML, ABC (`MidiFile`, `ScoreExport`, `AbcWriter`) |
| `songTitle.ts` | `TitleSuggester` |
| `takeError.ts` | `TakeError` (t58) |
| `trackColors.ts` | lane hue (t42) |
| `trackTitle.ts` | track names in `Score` |
| `vocalLanguages.ts` | **not applicable**: ACE Music V1 Flash takes no vocal-language flag; the words are sung as written |
| `zip.ts` | `ditto -c -k` in the stems hand-off (t66) |

## Views

| remiqora | Here |
| --- | --- |
| `home/IdeaComposer`, `home/IdeaPrompt`, `create/IdeaLine` | one phrase → name, caption, form and words in one pass, from the inspector's idea field (t68) |
| `create/CreatePage`, `SongBlock`, `TakeRow`, `TakeMenu`, `SessionPanel`, `StylePeek` | the editor + inspector |
| `create/NotesWorkspace` | piano roll, 譜面, 歌詞で見る, ABC |
| `ace-music/*`, `ace-step/*`, `yue2/*`, `stable-audio/*` forms | one song form, one engine picker (t2) |
| `yue2/MelodyCheck` | YuE2 backend with score-plan choice (`yueCot`: full, melody, off) in the inspector (t80) |
| `editor/EditorPage`, `ProjectsListPage` | `EditorView`, `ProjectListView` |
| `library/*` | search, favourites, collections, tags, trash, cards, paging, preview, take compare, download formats, reuse, bulk title/cover (t3, t15, t23, t43, t46, t56, t57, t61, t67) |
| `models/ModelsPage`, `AssistantSection`, `GeneralSection` | `ModelsView` (t20, t21, t39) |
| `shared/ArtistDialog` | the artist field in the cover studio (t10) |
| `shared/BatchABPlayer` | `TakeCompareView` (t24) |
| `shared/ChannelStrip` | `MixerView` (t27) |
| `shared/CoverStudio` | `CoverStudioView` (t61) |
| `shared/MakeCoverOption` | 「曲ができたらカバーも描く」 in the Cover section: one preference, drawn right after the engine finishes (t72) |
| `shared/StyleScriptNote` | the quiet line under the prompt when a tag list is written in another script (t73) |
| `shared/FilterSortBar` | the library filter/sort row + 日付 (t67) |
| `shared/FormModeToggle` | かんたん / 詳細 |
| `shared/HeaderLanguage` | 言語 (t17) |
| `shared/HfTokenField` | Hugging Face トークン (t21) |
| `shared/KeyScalePicker` | キー pickers (t19) |
| `shared/LyricsUnfoldButton` | 歌詞を広げる, beside the lyrics field (t69) |
| `shared/EditableTitle` | the song's title field |
| `shared/CollapsibleDetails` | 詳細 mode |
| `shared/ChipGroup`, `LengthRow`, `ProgressLine`, `SelectBox`, `CoverThumb` | the inspector's own rows |
| `shared/help/*`, `score/help/*` | `HelpView` for the whole app; `NotesHelpView` (t70) is the notes sheet — what a note is, reading the roll, drawing a melody, the words under the notes, chords and key, parts, a quick start, the checks and three questions — opened by the ? beside the piano-roll tools. Its key table is `EditorCommand` itself, so it cannot document a key the editor does not run |
| `score/*` | `PianoRollView`, `SheetView`, `WordsView`, `AbcPane`, `SongOverviewStrip`, `MidiPanelView`, `PianoRollFollow`, `EditorKeys` |

## Open work

Nothing outstanding: every remiqora surface this table lists now has a counterpart here.
