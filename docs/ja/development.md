# ビルド・試験・梱包

[English](../en/development.md) · [README](../../README.ja.md)

## ビルドと試験

Apple Silicon Mac、Swift 6 が使える Xcode または Command Line Tools、Python 3.9 以降を使います。コマンドはソースのルートで実行します。ビルド先は同期ストレージの外に置きます。ラッパーの既定値は `~/Library/Caches/LocalRedmineServer/build/` です。

```sh
export LOCALREDMINE_BUILD_ROOT="$(mktemp -d /tmp/lrs-build.XXXXXXXX)"
export LOCALREDMINE_PREFERENCES_FILE="$LOCALREDMINE_BUILD_ROOT/test-preferences.json"
export LOCALREDMINE_SERVICE_TEST_DIR="$(mktemp -d /tmp/lrs.XXXXXX)"
export TMPDIR="$LOCALREDMINE_SERVICE_TEST_DIR"
umask 077
scripts/swiftpm.sh build
scripts/swiftpm.sh test --no-parallel
scripts/swiftpm.sh build -c release -debug-info-format none
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/ReleaseScriptsTests
```

Swift のサービス試験はローカルソケットを使うため、短い一時パスを選びます。Python 試験は Release 実行ファイルを検査するため、Release ビルドと同じルートで実行します。`LOCALREDMINE_SCREENSHOTS_DIR` に書き込み可能な出力先を指定すると、Swift の描画試験で英日 GUI とヘルプを描画し、ヘルプはダーク外観も確認します。

GUI の統合試験では、試験用アプリ、空のデータ保存フォルダ、短いローカル環境パスを用意します。`open -n --env LOCALREDMINE_HOME=<環境> --env LOCALREDMINE_PREFERENCES_FILE=<設定> <アプリ>` で起動し、空いているポートを使います。Redmine の統合試験は [CLI とフォルダ](setup.md#cli) と `scripts/verify-redmine.sh` を参照してください。公式の Redmine アーカイブと gem を使い、対応する操作では `--archive` と `--gem-cache` で互換性のある手元の入力も指定できます。

## 梱包と検証

```sh
scripts/package-app.sh --channel stable
scripts/verify-app-zip.sh "$LOCALREDMINE_BUILD_ROOT/dist/LocalRedmineServer-1.0.0-macos-arm64.zip"
```

stable の成果物には ad-hoc 署名を付けます。検証スクリプトは ZIP を展開し、アプリ識別子、版、arm64 実行ファイル、アイコン、LICENSE、署名の整合性、英日リソースを確認します。別の候補は `dist/` 配下を `--output-dir` に指定します。試験版は `--channel verify --verify-number N` を使います。版と ZIP 名を維持して stable のビルド番号を変更する場合は `--build-revision N` を指定し、別途検証する際は `LOCALREDMINE_BUILD_REVISION=N` を設定します。

## 公開候補の書き出し

ソースのルートで実行します。未作成のパスを、同期ストレージやデータ保存フォルダの外に指定します。任意のデータ保存・同期ルートを除外するには `LOCALREDMINE_SHARED_ROOT` または `LOCALREDMINE_SYNC_ROOT` を設定します。

```sh
scripts/export-public.sh /path/to/new-public-candidate
```

ファイル一覧の JSON と内容検査の結果を確認します。書き出し先に移動し、別のビルドルートでビルド、試験、梱包、ZIP の検証を行います。

## 開発支援

開発は Anthropic の Claude Code が統括し、OpenAI の Codex とともに実装・検証および README などの文書作成を行いました。OpenAI の ChatGPT は仕様の整理に使用しました。
