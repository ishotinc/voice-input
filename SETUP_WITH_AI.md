# AI に設置を任せるときの手順書

この文書は Claude Code などのコーディング AI にそのまま渡してお使いください。AI は上から順に実行し、各手順の「確かめ方」で結果を確認してから次へ進みます。

## 前提の確認

1. `sw_vers -productVersion` が 14 以上、`uname -m` が `arm64` であること。満たさなければ止めて利用者に伝える
2. `brew -v` が通ること。通らなければ https://brew.sh の手順で Homebrew を入れる（利用者の同意を得てから）

## 文字起こしの部品

```sh
brew install whisper-cpp
mkdir -p ~/.voice-input/models
curl -L -o ~/.voice-input/models/ggml-large-v3-q5_0.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-q5_0.bin
```

確かめ方: `which whisper-cli` がパスを返し、モデルのファイルが 約 1.1GB あること。

## アプリ

ソースからビルドする場合（このリポジトリを clone したフォルダで）:

```sh
./build.sh && ./install.sh
```

- `build.sh` は自己テストを回す。「全 N 件通過」でなければ止めて、失敗した項目を利用者に伝える
- 証明書が無い Mac ではアドホック署名になり、ビルドし直すたびにマイクとアクセシビリティの許可が外れる。そのことを利用者に伝える

## 権限（利用者の操作が要る）

AI はシステム設定を代わりに操作しない。利用者に次を頼む。

1. メニューバーの音声入力のアイコン →「設定…」→「一般」タブの「権限を確認…」
2. 「マイク」と「アクセシビリティ」で VoiceInput をオンにする

確かめ方: `./finish-setup.sh` を実行し、案内どおりに ⌥Space で話してもらう。

## 途中表示と高速化（任意）

途中表示にはmacOS 26以降とAppleの日本語音声データが必要。途中表示が使えなくても録音と貼り付けはできる。高速化を希望する場合だけ、追加ダウンロードの容量を伝え、[MLXの手順](README.md#mlx)を使う。既存の設定は他の項目を消さずに保存する。

## AI をつなぐ（任意）

音声入力の貼り付けに AI は使わない。自動の語（貼り付けた後に文章を AI へ1回送り、繰り返し直された語を辞書に足す）と、会議の議事録に使う。つなぐと文章が AI へ送られることを利用者に伝え、要らなければ飛ばす。

次のどれかを利用者に選んでもらい、「設定…」の「AI」タブの「接続先」で同じものを選んでもらう。AI は API キーを代わりに入力せず、ログインも代わりにしない。

- Claude（Anthropic の API キー、会議用）: 「設定…」の「AI」タブの「APIキー」から、利用者自身が貼り付ける
- Claude（Claude Code の Max プラン、語の確認はHaiku 5.5）: 利用者がターミナルで `claude` を開いてログインする
- OpenAI（API キー）: 「設定…」の「AI」タブの「APIキー」から、利用者自身が貼り付ける
- OpenAI（Codex・ChatGPT のプラン）: `npm i -g @openai/codex` で入れ、利用者が `codex login` で ChatGPT のアカウントにログインする

## 守ること

- 利用者の API キー・パスワード・Google の認証情報を、AI が読み上げたりファイルに書いたりしない
- システム設定・セキュリティ設定を AI が変更しない
- 問い合わせ先はありません。動かないときは `~/.voice-input/voice-input.log` を読んで原因を調べる
