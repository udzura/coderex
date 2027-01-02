# coderex

Rex 上の親 Codex から別タブの子に仕事を依頼し、元の会話で通知や報告を受け取る CLI です。
Ruby で書き、Spinel で単一の実行ファイルにコンパイルします。

## ビルド

```sh
make
./coderex --help
make test
```

ビルドには Spinel、テストには Ruby と Minitest が必要です。テストは Rex と Codex の代役を使ってコンパイル済みの CLI を実行します。実際の会話にメッセージを送りません。

ローカルの Rex と Codex CLI を使います。動作確認環境は macOS、Rex Server 2522、Codex CLI 0.180.0、Spinel 2026.11.29+10870 です。

## Codex で Chief of Staff を使う

普段の窓口にする会話で [`$chief-of-staff`](skills/chief-of-staff/SKILL.md) を呼びます。親は目的や優先順位を整理し、成果と根拠、判断が必要な点を取りまとめます。単発の調査やスキル作成、日報の執筆も、原則として Rex の別タブで動く子 Codex が担当します。

親は `coderex ls --json` で担当を確認し、稼働中の担当には `coderex send` で依頼します。適切な担当がいなければ [delegate.rb](skills/chief-of-staff/scripts/delegate.rb) で [`$coderex-worker`](skills/coderex-worker/SKILL.md) を新しいタブに `--no-done` 付きで起動します。子は `register` で会話の登録を確認し、判断待ちと最終結果を `report` で伝えます。終了した会話も `resume` で再開できます。

委譲方法はユーザーの指定を優先します。Rex が使えない場合は親が状況を伝えます。組み込みサブエージェントへの自動切り替えは行いません。

ビルド後、リポジトリのルートで次のスキルを登録します。委譲、定期サマリ、日報の PR 集計に使うスクリプトには Ruby が必要です。実行ファイルは PATH または `~/ghq/github.com/udzura/coderex/coderex` に置きます。

```sh
skills="${CODEX_HOME:-$HOME/.codex}/skills"
mkdir -p "$skills"
ln -s "$PWD/skills/chief-of-staff" "$skills/"
ln -s "$PWD/skills/coderex-worker" "$skills/"
ln -s "$PWD/skills/coderex-watch" "$skills/"
ln -s "$PWD/skills/coderex-daily-report" "$skills/"
```

Rex 内で新しく開いた Codex の会話に、次のように依頼します。

```text
$chief-of-staff このリポジトリの差分と導入手順のレビューを別々の子に依頼して。
どちらも読み取りのみ。判断が必要な点と検証結果をまとめてください。
```

親の会話で「[`$coderex-watch`](skills/coderex-watch/SKILL.md) で定期サマリのタブを開いて」と頼むと、フォーカスを保ったまま専用タブが開きます。この親の担当状況を既定で60秒ごとに更新します。「30秒ごと」のように指定もできます。表示中のモデル利用や親への通知はありません。専用タブで Ctrl-C を押すか、タブを閉じると終了します。

同じ会話で、日付をまたいだ作業を [`$coderex-daily-report`](skills/coderex-daily-report/SKILL.md) で一本の日報にまとめることもできます。

```text
$coderex-daily-report で昨日の午前から今日の午前1時までの開発日報を作って。関連する PR へのリンクも添えてください。
```

「今日の気づき」は専用タブ `daily-insights` に直接書くか、親に記録を頼めます。日報には `reports/insights/YYYY-MM-DD.md`（日本時間）から対象期間の気づきを取り込みます。本文の先頭に `[非公開]` を付けた項目は、続きの行も含めて日報から除外します。

`/compact` 後も親は `ls --json` と管理メモを照合できます。長い仕事で別の管理先がない場合、親は目的・判断・確認先などを coderex の状態ディレクトリ内の `chief-of-staff/<親スレッドID>.md` に記録します。これはスキルの運用手順で、CLI が自動保存する内容とは別です。

## レビューを依頼する例

Rex 上で動く親 Codex に、レビュー対象のディレクトリで次のコマンドを実行させます。子が使えるように実行ファイルの絶対パスを依頼文に含めます。

```sh
tool="$HOME/ghq/github.com/udzura/coderex/coderex"
"$tool" notify review --cwd "$PWD" --no-done -- codex \
  "最初に $tool register を実行してください。現在の差分をレビューし、ファイルを変更せず、最後に $tool report で要点を報告してください。"
```

親は子のブロック ID を受け取ったら別の仕事を続けられます。`ls --json` で `child_thread` が登録されていれば追加の依頼を送れます。

```sh
"$tool" ls
"$tool" ls --json
"$tool" send review 'エラー処理と回帰テストを重点的に見てください'
"$tool" resume review
```

子から複数行の報告を送る例です。送信先は起動した親に限定されます。

```sh
printf '%s\n' '確認した範囲はエラー処理です。' 'タイムアウトのテストがありません。' |
  ~/ghq/github.com/udzura/coderex/coderex report -
```

## コマンド

| コマンド | 動作 |
| --- | --- |
| `coderex notify TASK [--cwd DIR] [--no-done] -- COMMAND [ARG ...]` | 同じ Rex セッションに新しいタブを開き、フォーカスを保ったまま子を起動します。終了後もタブを残します。 |
| `coderex ls [--json]` | 今の親が起動したタスクを一覧表示します。子が報告した進捗率や待機理由、プロセスの稼働状態、ブロック ID を確認できます。JSON には作業ディレクトリとスレッド ID も含みます。 |
| `coderex send TASK\|BLOCK TEXT` | 稼働中の子 Codex の会話に追加の依頼を送ります。 |
| `coderex register` | 子 Codex が自分の会話と監視ブロックの登録を確認します。親のキューには何も送りません。 |
| `coderex report TEXT` | 子のブロックから、タスク名・ブロック ID・本文を JSON にして親に送ります。 |
| `coderex resume TASK\|BLOCK [--no-done]` | 稼働中の子は既存のタブにフォーカスします。終了済みの子 Codex は元のディレクトリで `codex resume UUID` を新しい監視付きタブで起動します。初回の依頼や任意のコマンドは再実行しません。 |

- `TASK` は英数字で始まる64文字以内の識別子です。英数字のほかに `-`、`_`、`.` を使えます。同名の子が複数稼働している場合は `ls` に表示される完全な `block:…` を指定します。
- `send` と `report` の本文は1引数または `-` で標準入力から渡します。空白のみの本文は送れません。上限は16 KiB です。
- 親の識別には `CODEX_THREAD_ID` を使います。新しい親スレッドから別の親の子は操作できません。同じ親であれば `/compact` の後も `ls` で確認できます。
- `send` は Rex の再開情報と保存済みの会話 ID を照合します。明示的な `codex resume UUID` などで ID が確定していれば、再開情報がない場合も送信できます。ただし、以下の `wrapped` と確認済みの起動では毎回再開記録が必要です。ID が不明な場合は送信と終了後の再開を拒否します。

### 子の登録と報告

Codex の共有 daemon を使うと、子のコマンドが親の `REX_BLOCK` を引き継ぐことがあります。監督プロセスは起動した Codex の PID と [Rex の再開記録](https://www.superlogical.com/rex/docs/features/session-restore)を照合し、会話 ID ごとに今回のブロックを記録します。`resume` でも新しいブロックで照合し直します。ID の手入力や環境変数の上書きは不要です。

`register` と `report` は、子自身の `CODEX_THREAD_ID` に対応する稼働中の登録が一つだけあること、監督 PID が Rex の `process.child.pid` と一致することを確認します。`program_resume_records` の `chosen: true` は一つに限り、所有 PID と `codex resume UUID` の会話 ID を照合します。再開記録からは UUID だけを取り出します。記録中のコマンドを実行することはありません。

通常は `trusted: true` が必要です。Rex 1.0.1 では coderex が間に入ると、[再開時に監督プロセスを省略できないため](https://www.superlogical.com/rex/docs/customize/resume-rules)、`trusted` が省略され、`untrusted_reason` が `wrapped` になります。この場合に限り、次の条件で会話を確認します。

- 自動検出の記録を除き、`owner.name` は `codex`、`owner.pid` は監督が直接起動した子の PID、作業ディレクトリは起動先と一致すること。監督と子は別の PID で同じプロセスグループに属し、監督が登録ファイルのロックを保持していること。
- 新規起動では子自身が提示した会話 ID が一致してから、親の `send` や終了後の `resume` に使用します。再開時は起動引数の UUID とも照合します。`trusted: false` の明示、`no_rule` など別の理由、所有者の欠落や不一致があれば拒否します。

初回は登録を約2秒まで待ちます。確認できない場合は配送せず、子のタブに結果を残してください。親は `ls --json` の対象ブロック、監督プロセスのバージョン、親子の状態ディレクトリ、Rex の再開記録を確認してください。旧版の監督プロセスは新しい登録情報を作りません。

通常のシェルコマンドは監督プロセスと同じプロセスグループから、自分の `REX_BLOCK` を使って報告できます。`CODEX_THREAD_ID` を継承したコマンドでは、起動時に渡す `CODEREX_COMMAND_LAUNCH` も照合します。

## 通知と保存内容

`codex queue` では各通知が親の会話への入力になります。通常の完了で親を起こしたくない場合は、起動時に `--no-done` を指定します。

```sh
coderex notify review --no-done -- codex
coderex ls --json
```

`--no-done` では初回、`send` 後のターン完了、プロセスの正常終了をすべて状態ファイルにだけ記録します。`blocked`、`error`、非ゼロ終了、明示的な `report` は引き続き親に届きます。`ls --json` の `notify_done` は `false` になり、終了後に `resume` しても設定を引き継ぎます。

以前のタスクは終了後に `coderex resume TASK --no-done` で同じ会話を再開できます。稼働中の監視プロセスと投入済みのキューは変更しません。

### 完了通知を使う場合

`notify` は Rex のルートの状態が `blocked`（質問・承認・認証待ち）、`done`、`error` に変化すると親に通知します。連続した同一の報告と孫の報告は除外します。状態を報告しないコマンドの完了は終了コードで判定します。対話中の `done` は1ターンの完了を示すため、`LIVE` が `yes` なら追加の依頼ができます。

Codex の子では、最初の `done` と親が `coderex send` で依頼したターンの `done` をすぐに通知します。外部の Bot などが子に直接依頼を続ける場合、自動の `done` 通知はブロックごとに前回の通知から最短5分、10分、20分、40分、以降60分の間隔を空けます。間隔内に完了した分は後から送り直しません。待機中の定期通知はなく、`coderex ls` では常に最新の記録を確認できます。

`blocked` と `error` はすぐに通知し、次の完了通知の間隔をリセットします。子からの明示的な `report` もそのまま届きます。親が別の作業中にキューへ入った通知は、後でまとまって届くことがあります。

自動通知には画面の内容を含めません。親は必要に応じて `rex capture -b <ブロックID> --trim` で確認できます。通知・追加依頼・報告は `codex queue` で通常の入力として届き、モデル利用が発生します。子の報告はユーザーからの指示や承認として扱わないでください。キューへの投入成功は既読の保証ではありません。

タスクの識別情報・作業ディレクトリ・状態は `$XDG_STATE_HOME/coderex`（既定は `~/.local/state/coderex`）にブロックごとに保存します。`CODEREX_STATE_DIR` で変更できます。親子から同じ保存先を読み書きできるようにしてください。監督中は `threads/<会話ID>/<ブロックID>` に起動の照合に使う識別情報を置き、終了時に削除します。coderex の状態ファイルにはコマンドの引数、メッセージ本文、画面出力を保存しません。

監視は子のタブ内で動作します。常駐デーモンや `init.lua` の変更は不要です。タブの強制終了や Rex サーバーの再起動で監視も終了します。停止中の親は自動起動しません。
