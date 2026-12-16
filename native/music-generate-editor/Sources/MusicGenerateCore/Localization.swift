import Foundation

/// The language the screen is written in.
///
/// The words are keyed by their English form, so a label that has no translation yet still reads
/// as English instead of showing a key. That keeps a partly translated screen usable.
public enum Language: String, CaseIterable, Identifiable, Sendable {
    case english
    case japanese

    public var id: String { rawValue }
    public var label: String { self == .english ? "English" : "日本語" }
}

public enum Loc {
    /// Set once at launch from the saved preference, and whenever the picker changes.
    public nonisolated(unsafe) static var language: Language = .english

    public static func t(_ english: String) -> String {
        guard language == .japanese else { return english }
        return japanese[english] ?? english
    }

    /// The screen's words, in Japanese.
    static let japanese: [String: String] = [
        // The library
        "All songs": "すべての曲",
        "Favourites": "お気に入り",
        "Today": "今日",
        "Generated": "生成済み",
        "With stems": "ステムあり",
        "With notes": "ノートあり",
        "Trash": "ゴミ箱",
        "Newest first": "新しい順",
        "Oldest first": "古い順",
        "Most played": "再生回数順",
        "Title, prompt, tag": "曲名・プロンプト・タグ",
        "Cards": "カード",
        "Select": "選択",
        "New song": "新しい曲",
        "Order": "並び順",
        "Dates": "日付",
        "Last 7 days": "7日間",
        "Last 30 days": "30日間",
        "Any date": "すべての日付",
        "Pick the dates…": "期間を選ぶ…",
        "Clear the dates": "日付の絞り込みを解除",
        "From": "開始",
        "To": "終了",

        // The editor
        "Notes": "ノート",
        "Mix": "ミックス",
        "Arrangement": "アレンジ",
        "Mixer": "ミキサー",
        "Add a section": "セクションを追加",
        "Quantize": "クオンタイズ",
        "Velocity": "ベロシティ",
        "Copy": "コピー",
        "Paste": "貼り付け",
        "Copy the chosen notes": "選んだ音符をコピー",
        "Paste at the playhead": "再生位置に貼り付け",
        "New song with these settings": "この設定で新しい曲",
        "How hard the chosen notes are played": "選んだ音符を鳴らす強さ",
        "Select all": "すべて選択",
        "Choose every note in this lane, then move or quantize them together":
            "このレーンのノートを全部選び、まとめて動かす・揃える",
        "Line the starts up on the beat grid": "開始位置を拍のグリッドに揃える",
        "Work on this section": "この区間で作業する",
        "Remove this section": "このセクションを削除",
        "Piano roll": "ピアノロール",
        "Sheet": "譜面",
        "By words": "歌詞で見る",
        "Whole song": "曲全体",
        "No words yet": "歌詞がまだありません",
        "Write the lyrics and each line appears over the notes it is sung on.":
            "歌詞を書くと、各行が歌う音符の上に並びます。",
        "The syllables under the dots are the editor's guess: one per note, in order.":
            "点の下の音節は編集側の推定です（音符ごとに1つ、順番どおり）。",
        "This line has more syllables than notes, so some will be dropped.":
            "この行は音符より音節が多いので、歌えない音節が出ます。",
        "Click to play from this line": "クリックするとこの行から再生します",
        "Add lyrics and the words appear under the notes": "歌詞を書くと音符の下に言葉が出ます",
        "Which notes each line of the words is sung on": "歌詞の各行がどの音符で歌われるか",
        "Generate song": "曲を生成",
        "Generating…": "生成中…",
        "Cancel": "中止",
        "Queue": "キュー",
        "Listen while it is made": "生成しながら聴く",
        "Play the take as the engine writes it": "エンジンが書き足すたびに、できた部分から再生します。",
        "Listening as it is made": "できた部分を再生中",
        "Open audio": "音声を開く",
        "Tracks": "トラック",
        "Track column width": "トラック列の幅",
        "Follow": "追従",
        "Save": "保存",
        "Undo": "取り消す",
        "Put back": "元に戻す",
        "Name them from their words": "歌詞から名前を付ける",
        "Draw a cover for each": "カバーをまとめて描く",
        "Put the old names back": "前の名前へ戻す",
        "Delete clip": "クリップを削除",
        "Height": "高さ",
        "Red": "赤",
        "Orange": "オレンジ",
        "Yellow": "黄",
        "Green": "緑",
        "Blue": "青",
        "Purple": "紫",
        "Pick this lane's colour": "このレーンの色を選ぶ",
        "Lane name": "レーン名",
        "Redo": "やり直す",
        "Help": "ヘルプ",
        "Settings": "設定",
        "Tempo": "テンポ",
        "Seed": "シード",

        // The inspector
        "What shall we make?": "何を作りますか？",
        "Describe the song": "曲の説明",
        "Engine": "エンジン",
        "Model": "モデル",
        "Check the memory": "メモリを確認",
        "Unload the engine": "エンジンを解放",
        "Engine folder": "エンジンのフォルダ",
        "Check": "確認",
        "Choose…": "選択…",
        "Source": "素材",
        "Make it from": "何から作るか",
        "Text": "テキスト",
        "Image": "画像",
        "Audio": "音声",
        "MIDI score": "MIDI スコア",
        "Sing these notes": "この譜面で歌わせる",
        "ACE sings the score's notes instead of writing its own melody. Without words the vocal part is left out and the score is played.":
            "ACE が独自の旋律を書く代わりに、譜面の音符を歌います。歌詞が空のときはボーカル声部を外し、譜面をそのまま演奏します。",
        "A prompt describes the song": "プロンプトが曲を説明します",
        "The picture's colour and texture choose the mood": "画像の色と質感から雰囲気を決めます",
        "The recording's level, brightness and tempo choose the mood": "録音の音量・明るさ・テンポから雰囲気を決めます",
        "ACE sings this score instead of writing one": "ACE はこの譜面を歌います（作曲はしません）",
        "Compare takes": "テイクを聴き比べる",
        "They play together from the same second; only the chosen one is heard.":
            "同じ秒から一緒に再生され、選んだテイクだけが聞こえます。",
        "Keep the starred take": "星のテイクだけ残す",
        "Compare takes…": "テイクを聴き比べる…",
        "Quality": "品質",
        "Draft": "下書き",
        "Normal": "標準",
        "Final": "仕上げ",
        "4 bits: quickest, for trying ideas": "4 ビット: いちばん速い。試すとき用",
        "8 bits: the usual balance": "8 ビット: ふだんのバランス",
        "16 bits: slowest, the cleanest result": "16 ビット: いちばん遅いが、いちばんきれい",
        "Takes to make": "テイク数",
        "Point at the grid to read the bar, beat and note": "グリッドにカーソルを合わせると小節・拍・音名が出ます",
        "notes chosen": "個の音符を選択中",
        "following": "追従中",
        "still": "固定",
        "Engine steps": "エンジンのステップ数",
        "Guidance": "プロンプト追従",
        "Back to the engine's own values": "エンジン既定に戻す",
        "Both are the engine's own dials: more steps is slower and more detailed, guidance above 1 follows the prompt harder.":
            "どちらもエンジン自身のつまみです。ステップ数が多いほど遅く精細になり、追従を 1 より上げるとプロンプトに強く従います。",
        "Takes": "テイク",
        "Chords": "コード",
        "Key": "キー",
        "Meter": "拍子",
        "Prompt helper": "プロンプトの補助",
        "Try it": "試す",
        "Ready to write": "書けます",
        "Not installed yet": "まだ入っていません",
        "Writing…": "書いています…",
        "Write the lyrics": "歌詞を書く",
        "Notes from a song": "他の曲のノート",
        "One block per section, written by the prompt model":
            "セクションごとに1ブロック、プロンプト用モデルが書きます",
        "Which key does what": "キーの割り当て",
        "← → move the playhead, ⌫ deletes the chosen notes":
            "← → で再生位置を移動、⌫ で選択した音符を削除",
        "Draw": "描画", "Erase": "消去",
        "Play / pause": "再生 / 停止", "Go to the start": "先頭へ",
        "A W S E D F T G Y H U J K type notes at the playhead":
            "A W S E D F T G Y H U J K で再生位置に音符を入力",
        // The notes help sheet
        "Notes help": "ノートの書き方",
        "How to draw a melody, in plain words": "旋律の描き方をやさしい言葉で",
        "What a note is": "音符とは",
        "Reading the roll": "ピアノロールの読み方",
        "Drawing a melody": "旋律を描く",
        "Words under the notes": "音符の下の歌詞",
        "Chords and key": "コードとキー",
        "Parts": "パート",
        "A quick start": "手早く始める",
        "Checks": "検査",
        "Questions": "よくある質問",
        "A note has a pitch — how high it sounds — and a length, which is how long it rings.":
            "音符には音の高さと、鳴り続ける長さがあります。",
        "Pitch is written the way Logic Pro writes it, so middle C is C4 (MIDI 60).":
            "音名は Logic Pro と同じ書き方で、中央のドは C4（MIDI 60）です。",
        "The engine takes the notes as they are and arranges everything else around them.":
            "エンジンは音符をそのまま使い、まわりは自分で編曲します。",
        "Time runs left to right; one column of keys on the left is the pitch.":
            "時間は左から右へ流れ、左端の鍵盤の並びが音の高さです。",
        "A block's left edge is when the note starts, its width is how long it lasts.":
            "四角の左端が鳴り始め、幅が長さです。",
        "The ruler shows the bars and the chords; the bright line is where the music is.":
            "上の目盛りに小節とコードが出て、明るい線が再生位置です。",
        "Drag anywhere on the ruler to seek — playing or stopped, the grid follows.":
            "目盛りをドラッグすればどこへでも移動できます。再生中でも停止中でも譜面が追いかけます。",
        "Draw (B) writes a note at the grid; select (V) picks and moves them; erase (E) removes.":
            "描画（B）で音符を置き、選択（V）で選んで動かし、消去（E）で消します。",
        "Click the piano keys under the grid, then type A W S E D F T G Y H U J K to play notes in.":
            "譜面の下の鍵盤を開くと、A W S E D F T G Y H U J K で音符を入力できます。",
        "Shift-click adds to the selection; with several notes the bar under the grid moves them all.":
            "Shift を押しながらクリックすると選択に足せます。2音以上選ぶと、譜面下の帯でまとめて動かせます。",
        "Snap keeps drawn notes on the beat; turn it off to write between beats.":
            "スナップを入れると描いた音符が拍に乗ります。拍の間へ書くときは切ります。",
        "With lyrics in the song, each line is drawn under the notes that sing it, split into syllables.":
            "歌詞があると、各行がそれを歌う音符の下に、音節に分かれて描かれます。",
        "≈ marks the editor's guess at the split — it is not what the engine will sing.":
            "≈ は編集画面が推定した区切りです。エンジンが実際に歌う分け方とは違います。",
        "A line with more syllables than notes is tinted; add notes or shorten the line.":
            "音節が音符より多い行は色が変わります。音符を足すか、歌詞を短くします。",
        "A chord written on a bar carries on until the next one.":
            "小節に書いたコードは、次のコードまで続きます。",
        "The key and scale are handed to the engine as the nearest major or minor key.":
            "キーとスケールは、同じ音になる長調か短調としてエンジンに渡します。",
        "One part is one instrument or one voice; each is a track of the score.":
            "1パートが1つの楽器か声で、それぞれが譜面のトラックです。",
        "Part by part MIDI in the inspector plays, writes or deletes a single part.":
            "インスペクタの「パートごとの MIDI」で、1パートだけ試聴・書き出し・削除ができます。",
        "Draw a few notes, or take notes from another song, a MIDI file or ABC.":
            "音符を数個描くか、他の曲・MIDI ファイル・ABC からノートを取り込みます。",
        "Sing these notes hands the score to ACE Music; with no words the vocal part is left out.":
            "「この譜面で歌わせる」で譜面を ACE Music に渡します。歌詞が無いときはボーカル声部を外します。",
        "Few notes is fine: a sparse line leaves the engine room to arrange.":
            "音数が少なくても大丈夫です。余白があるほうがエンジンは編曲しやすくなります。",
        "The checks list says what would spoil the take — a pitch out of range, two notes on one beat.":
            "検査の一覧は、音域から外れた音や同じ拍に重なった音など、歌わせる前に直す点を出します。",
        "Click a row to jump to the bar it is about.":
            "行をクリックすると、その小節へ移ります。",
        "Why does it not sound like my notes?": "譜面どおりに歌わないのはなぜ？",
        "The engine sings the score it is given and arranges the rest, so a take is a new performance.":
            "エンジンは渡した譜面を歌い、残りは編曲します。テイクは複製ではなく新しい演奏です。",
        "Can I keep the take's notes?": "テイクの音符は残せますか？",
        "Yes: Transcribe to MIDI writes the take back as notes you can edit.":
            "残せます。「MIDI に起こす」でテイクを編集できる譜面に戻せます。",
        "Do I have to read music?": "譜面は読めないとだめですか？",
        "No. The words view draws each line's melody as dots, and this sheet explains the rest.":
            "だめではありません。「歌詞で見る」で各行の旋律を点で見られます。残りはこの説明のとおりです。",
        // Where the notes came from
        "Your notes": "あなたのノート",
        "YuE2's notes": "YuE2 のノート",
        "ACE Music's notes": "ACE Music のノート",
        "Notes from a take": "テイクのノート",
        "Notes from take %d": "テイク%dのノート",
        "Notes from take %d “%@”": "テイク%d「%@」のノート",
        "Notes from “%@”": "「%@」のノート",
        "yours": "あなたが作ったもの",
        "written by YuE2": "YuE2 が書いたもの",
        "written by ACE Music": "ACE Music が書いたもの",
        "from a take": "テイクから",
        "from take %d": "テイク%dから",
        "from “%@”": "「%@」から",
        "Prompt": "プロンプト",
        "Cover": "カバー",
        "Design": "デザイン",
        "Type": "書体",
        "Who it is by": "アーティスト",
        "Draw the cover": "カバーを描く",
        "Stems": "ステム",
        "Split into 4 stems": "4つのステムに分ける",
        "Samples": "サンプル",
        "Kind": "種類",
        "One-shot": "ワンショット",
        "Loop": "ループ",
        "Texture": "テクスチャ",
        "Form": "構成",
        "After the song": "曲のあと",
        "Shape": "形",
        "Bars": "小節",
        "Fix length": "長さを固定",
        "Every take is cut to this length. A loop fills it by repeating, anything else is padded with silence.":
            "どのテイクもこの長さに切りそろえます。ループなら、この長さぶんループします。",
        "Seamless loop": "継ぎ目のないループ",
        "Segments": "分割数",
        "Crossfade": "クロスフェード",
        "Clear this bar": "この小節を消す",
        "How this works": "この画面の使い方",
        "Done": "閉じる",
        "Keys": "キー",
        "Quick start": "まずはこれ",
        "The screen": "画面の構成",
        "Timeline": "タイムライン",
        "Describe the song on the left, or import a picture, a recording or a MIDI file.":
            "左で曲を説明するか、画像・録音・MIDI を取り込みます。",
        "Press Generate song: ACE Music V1 Flash runs locally and writes the audio.":
            "「曲を生成」を押すと、ACE Music V1 Flash がローカルで音声を書きます。",
        "Transcribe turns that audio into notes you can edit in the piano roll.":
            "「採譜」でその音声がノートになり、ピアノロールで編集できます。",
        "Switch to Mix and drag the song, its stems or a file onto a lane.":
            "ミックスに切り替え、曲・ステム・ファイルをレーンへドラッグします。",
        "Export writes the mix, the stems, a REAPER project or a DAWproject.":
            "書き出しはミックス・ステム・REAPER プロジェクト・DAWproject を作ります。",
        "Left: the library, with search, favourites, collections, tags and a 30-day trash.":
            "左：ライブラリ。検索・お気に入り・コレクション・タグ・30日ゴミ箱。",
        "Middle: Notes (piano roll or sheet) and Mix (the timeline).":
            "中央：ノート（ピアノロール／譜面）とミックス（タイムライン）。",
        "Right: the inspector — engine, source, length, shape and the score.":
            "右：インスペクタ。エンジン・素材・長さ・形・スコア。",
        "Bottom: the log, which shows every command the engine runs.": "下：ログ。エンジンが実行したコマンドが並びます。",
        "Drag a clip to move it; drag its right edge in the clip editor to trim it.":
            "クリップをドラッグで移動、右端をドラッグでトリムします。",
        "Magnet snaps edits to the beat grid, derived from the project tempo.":
            "マグネットでテンポから作った拍グリッドに吸着します。",
        "Split, Duplicate, Mute and Warp live on the clip's menu and its buttons.":
            "分割・複製・ミュート・ワープはクリップのメニューとボタンにあります。",
        "M/S on a lane mute or solo it; the fader sets its level.": "レーンの M/S でミュート・ソロ、フェーダーで音量。",
        "The eight effects run per lane and are applied by the export too.":
            "8つのエフェクトはレーンごとに動き、書き出しにもかかります。",
        "Notes are named as Logic Pro names them, so MIDI 60 reads C4.":
            "音名は Logic Pro と同じで、MIDI 60 は C4 です。",
        "The playhead follows the music while it plays; click to seek anywhere.":
            "再生中は再生位置が追従し、クリックでどこへでも移動できます。",
        "Play it in from a MIDI keyboard with the keyboard button.":
            "キーボードボタンで MIDI キーボードから弾き込めます。",
        "Fix length snaps the score to a whole number of bars.": "「長さを固定」でスコアを小節単位にそろえます。",
        "Generate the song": "曲を生成",
        "Transcribe the audio to MIDI": "音声を MIDI に採譜",
        "Split the clip at the playhead": "再生位置でクリップを分割",
        "Duplicate the clip": "クリップを複製",
        "Delete the clip": "クリップを削除",
        "Mute or unmute the lane": "レーンをミュート／解除",
        "Undo / redo": "取り消す／やり直す",
        "Play the score": "スコアを再生",
        "Play the mix": "ミックスを再生",
        "Back or forward one beat": "1拍戻る／進む",
        "Back or forward one bar": "1小節戻る／進む",
        "Save the project": "プロジェクトを保存",
        "This guide": "このガイド",
        "Any key": "自動",
        "Engines and settings": "エンジンと設定",
        "Ask the interpreter which engines it can run": "どのエンジンを実行できるか解釈系に問い合わせる",
        "Ready to generate": "生成できます",
        "Hugging Face token": "Hugging Face トークン",
        "The token is saved for downloads": "トークンを保存しました（次回の取得から使います）",
        "The token is forgotten": "トークンを削除しました",
        "Forget": "削除",
        "Write it from the notes": "音符から書き出す",
        "Put the score back as text, dropping hand edits": "手を入れた文面を捨てて譜面から書き直す",
        "Read it into the notes": "音符に読み込む",
        "Replace the notes with this text": "この文面で音符を置き換える",
        "Read": "読み込みました",
        "notes": "音符",
        "Not checked yet": "まだ確認していません",
        "An engine that is not installed is shown here instead of being offered for a run.":
            "未インストールのエンジンはここに表示し、実行候補には出しません。",
        "Its weights live under": "重みの場所:",
        "Language": "言語",
        "Export as": "書き出し形式",
        "Download": "ダウンロード",
        "The untouched mix, for an editor": "無加工のミックス。編集ソフト向け",
        "Small, and plays anywhere": "小さくて、どこでも鳴らせる",
        "Lossless, and smaller than WAV": "可逆圧縮で、WAV より小さい",
        "Which engines can run here, and where their weights live": "実行できるエンジンと重みの場所",
        "Hide the keys": "鍵盤を隠す",
        "Type notes in from the keys": "鍵盤から音符を入力",
        "One semitone down": "半音下げる",
        "One semitone up": "半音上げる",
        "An octave down": "オクターブ下げる",
        "An octave up": "オクターブ上げる",
        "Duplicate": "複製",
        "Put a copy right after it": "直後に複製を置く",
        "Remove the note": "音符を削除",
        "Click to jump to that bar": "クリックでその小節へ移動",
        "Drag notes to move them, double-click to add one": "音符をドラッグで移動、ダブルクリックで追加",
        "Click to write a note": "クリックで音符を書く",
        "Click a note to remove it": "音符をクリックで削除",
        "Which parts of this file?": "このファイルのどのパートを使いますか？",
        "Octave": "オクターブ",
        "semitones": "半音",
        "All of them": "すべて",
        "Import the chosen": "選んだパートを取り込む",
        "LoRA training data": "LoRA 学習データ",
        "Set name": "セット名",
        "Trigger word": "トリガーワード",
        "Add recordings…": "録音を追加…",
        "Save the set": "セットを保存",
        "Train the set": "セットを学習",
        "ACE-Step will train on this set.": "ACE-Step がこのセットで学習します。",
        "Recordings to learn this sound from": "この音を学ぶための録音",
        "Variants:": "バリエーション:",
        "Bars:": "小節:",
        "Length:": "長さ:",
        "Describe the sound": "音を説明する",
        "Make a sound onto a new lane": "新しいレーンに音を作る",
        "The mix is what export writes": "ミックスが書き出しの中身になります",
        "Master": "マスター",
        "Limiter": "リミッター",
        "Limiter on": "リミッターあり",
        "Limiter off": "リミッターなし",
        "Master level": "マスター音量",
        "Level": "音量",
        "Erase %@ s": "区間 %@ 秒を消す",
        "Delete the range across every lane and close the gap": "選んだ区間を全レーンから消し、詰めます",
        "←/→ a beat · shift a bar · click the ruler to seek": "←/→ で1拍・shift で1小節・ルーラーをクリックでシーク",
        "Clear": "消去",
        "Generate": "生成",
        "Transcribe": "採譜",
        "Add input": "素材を追加",
        "Export MIDI": "MIDI を書き出す",
        "Write the prompt": "プロンプトを書く",
        "Compose the whole song": "アイデアから曲を作る",
        "One phrase, and the model writes the name, the caption, the form and the words in one go.":
            "ひとこと書けば、名前・キャプション・構成・歌詞をまとめて書きます。",
        "Simple": "かんたん",
        "Detailed": "詳細",
        "Presets": "プリセット",
        "Length": "長さ",
        "Seconds": "秒",
        "Apply": "適用",
        "Write the notes (MIDI) when the audio is done": "音声ができたらノート（MIDI）も書く",
        "The finished audio goes to muscriptor, and the notes open in the piano roll.":
            "できた音声を muscriptor に渡し、ノートをピアノロールで開きます。",
        "Against the recording": "録音との関係",
        "Place": "置き方",
        "Repeat to cover it": "繰り返して覆う",
        "Import MIDI…": "MIDI を取り込む…",
        "Import ABC…": "ABC を取り込む…",
        "Describe the song in a sentence or two": "曲を1〜2文で説明",
        "Only what a song needs; nothing typed is lost when you switch.":
            "曲に必要なものだけ。切り替えても入力は失われません。",
        "Each take is kept, so the best one can be starred and the rest dropped.":
            "テイクはすべて残り、いちばん良いものに星を付け、残りは捨てられます。",
        "Ready": "準備完了",
        "Needs the missing pieces listed below": "下に挙がっている不足分が必要です",
        "Check again": "再確認",
        "This Mac": "この Mac",
        "Paste ABC": "ABC を貼り付け",
        "An ABC tune on the clipboard becomes this song's notes": "クリップボードの ABC をこの曲の譜面にします",
        "Memory": "メモリ",
        "free for models": "モデル用の空き",
        "Little room left — a long render may fail": "残りが少ないので、長い生成は失敗するかもしれません",
        "Not checked yet — press Check when the volume is mounted":
            "まだ確認していません。ボリュームを接続して「確認」を押してください",
        "The screen's language. The song keeps the language it is written in.":
            "画面の言語です。曲は書かれた言語のまま残ります。",

        // Engines and formats
        "ACE Music V1 Flash": "ACE Music V1 Flash",
        "ACE-Step 1.5": "ACE-Step 1.5",
        "YuE2-3B": "YuE2-3B",
        "Stable Audio 3": "Stable Audio 3",
        "WAV (lossless)": "WAV（可逆）",
        "MP3 320 kbps": "MP3 320 kbps",
        "FLAC (lossless)": "FLAC（可逆）",
        "MIDI per part": "パートごとの MIDI",
        "Each part of the score can be heard and written on its own.": "譜面のパートを1つずつ試聴し、書き出せます。",
        "Play this part": "このパートを再生",
        "Write this part as MIDI": "このパートを MIDI で書き出す",
        "Delete this part": "このパートを削除",
        "This song has no notes yet.": "この曲にはまだノートがありません。",
        "Stop": "停止",
        "Stop the score and go back to the start": "譜面の再生を止めて先頭へ戻る",
        "Stop the mix and go back to the start": "ミックスの再生を止めて先頭へ戻る",
        "Play or pause the score": "譜面を再生／一時停止",
        "Back to the start": "先頭へ戻る",
        "Back to the start of the mix": "ミックスの先頭へ戻る",
        "Stop the library playback and go back to the start": "一覧の再生を止めて先頭へ戻る",
        "Play this song": "この曲を再生",

        // What a failed generation says
        "The engine is not installed": "エンジンが入っていません",
        "Install it in the runtime folder, then press Check.": "ランタイムフォルダに入れてから「確認」を押してください。",
        "There is no room left to write the song": "書き込む空きがありません",
        "Free space on the models volume, then generate again.":
            "モデル用のボリュームの空きを増やしてから、もう一度生成してください。",
        "The Mac ran out of memory": "このMacのメモリが足りません",
        "Close what you are not using, or choose a smaller model.":
            "使っていないアプリを閉じるか、小さいモデルを選んでください。",
        "The generation was stopped": "生成を中止しました",
        "Press Generate song to start it again.": "「曲を生成」を押すと、もう一度始まります。",
        "The engine finished without writing any sound": "エンジンは音を書かずに終わりました",
        "Try again with another seed, or a shorter song.": "別のシードか、短い曲でもう一度試してください。",
        "The generation did not finish": "生成が完了しませんでした",
        "Try again, and read what the engine said below if it happens twice.":
            "もう一度試して、2回続くようなら下のエンジンの言葉を見てください。",
        "What the engine said": "エンジンが言ったこと",
        "Forget this error": "この失敗を消す",
        "Hide this line until the next failure": "次に失敗するまで、この行を隠します",
        "Redo from bar %d": "小節 %d から作り直す",
        "Keeps the take's opening and writes the rest again": "テイクの出だしを残して、続きを書き直します。",
        "Keep these notes": "この譜面のまま",
        "Says the notes fit the words as they are now": "今の歌詞に譜面が合っていると伝えます",
        "The words changed a lot since these notes were made.": "この譜面を作ったときから歌詞が大きく変わっています。",
        "The words and the style both changed, so the notes were set aside.":
            "歌詞とスタイルが両方変わったので、譜面を脇にどけました。",
        "Bring the notes back": "譜面を戻す",
        "Puts the notes back where they were": "脇にどけた譜面を元の位置へ戻します",
        // The cover studio
        "Cover studio": "カバースタジオ",
        "Every design in one window, with the cover shown before it is saved":
            "全デザインを1画面で見比べ、保存前に仕上がりを確かめられます",
        "What is shown here is the file that is saved.": "ここに出ているものが、そのまま保存されます。",
        "The cover as it will be saved": "保存されるカバー",
        "Open a song to draw its cover.": "曲を開くとカバーを描けます。",
        "Caption": "キャプション",
        "Off shows the design without its words": "切ると文字なしのデザインだけを見られます",
        "Save the cover": "カバーを保存",
        "Close": "閉じる",
        "Expand the lyrics": "歌詞を広げる",
        "The words take the whole window, so a whole song fits": "歌詞をウィンドウいっぱいに広げます。長い歌詞も書きやすい。",
        "Insert a section": "セクションを差し込む",
        "Lyrics": "歌詞",
        "The title, the year and the style line come from the song itself.":
            "曲名・年・スタイルの行は曲のものを使います。",
        "The cover is drawn from the title, so a song keeps the same one.":
            "カバーは曲名から描くので、同じ曲はいつも同じ絵になります。",
        "Draw the cover when a song is generated": "曲ができたらカバーも描く",
        "Do not draw a cover when a song is generated": "曲ができたらカバーは描かない",
        "One choice for every song, drawn right after the engine finishes":
            "どの曲にも効く設定で、エンジンが終わった直後に描きます。",
        "Style tags are read in English: a tag in another script may not reach the engine as meant.":
            "スタイルのタグは英語で読みます。別の文字で書いたタグは、意図どおりに伝わらないことがあります。",
        // YuE2 and Magenta RealTime
        "Magenta RealTime 2": "Magenta RealTime 2",
        "Magenta RealTime 3": "Magenta RealTime 3",
        "Score plan": "譜面の計画",
        "Full score": "譜面全体",
        "Melody only": "メロディのみ",
        "No score": "譜面なし",
        "Writes chords and melody first, then sings it": "先にコードとメロディを書き、そのあと歌います",
        "Writes the melody first, without chord symbols": "コード記号なしで先にメロディを書きます",
        "Skips the score and writes the audio straight away": "譜面を書かず、すぐに音を書きます",
        "Part to add": "加えるパート",
        "Follow the recording": "録音に合わせる",
        "Bass": "ベース",
        "Drums": "ドラム",
        "Other": "その他",
        "Audio to audio: keeps the recording's timing and adds the chosen part, or follows it when no part is chosen.":
            "音声から音声へ：録音のタイミングを保って選んだパートを加えます。パートを選ばなければ録音に合わせます。",
    ]
}
