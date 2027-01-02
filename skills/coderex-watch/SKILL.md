---
name: coderex-watch
description: Rex 上の親 Codex から、この親の担当状況を定期更新する専用タブを開く。定期サマリの表示を頼まれたときに使う。単発の状況照会や日報の作成には使わない。
---

# Coderex Watch

ユーザーが定期表示を求めたら、親の会話で直接 [watch.rb](scripts/watch.rb) を実行する。子には委譲しない。`watch` は読み込んだスキルのディレクトリに合わせる。

```sh
watch="${CODEX_HOME:-$HOME/.codex}/skills/coderex-watch"
tool="$(command -v coderex || true)"
[ -x "$tool" ] || tool="$HOME/ghq/github.com/udzura/coderex/coderex"
"$watch/scripts/watch.rb" "$tool"
```

既定は60秒ごと。間隔の指定があれば末尾に秒数を付ける（例 `"$watch/scripts/watch.rb" "$tool" 30`）。親の会話に一致する Rex の再開記録からセッションを特定する。ID は指定・変更しない。起動済みや結果不明の場合は重ねて開かない。

起動できたらタブ名と更新間隔を伝える。タブ内では `coderex ls --json` を繰り返すだけで、親への通知やモデルの呼び出しはない。終了はそのタブで Ctrl-C を押すか、タブを閉じる。間隔を変えるときは終了後に開き直す。
