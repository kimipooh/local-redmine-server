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

合成データで予定・履歴・ダッシュボード・整合性確認・模擬試行・操作中の画面とヘルプを描画します。英日ともヘルプのライト・ダーク外観と図 5 点を確認し、800 × 520 で操作ボタンとスクロールできる詳細を確認します。ガイド用 PNG だけを `docs/screenshots/` にコピーします。初回起動とサイト追加は、設定を分けた試験用の Redmine 専用アプリと架空のフォルダ名で撮影します。個人のパス、文字切れ、重なりがないことを各画像で確認します。

```sh
export LOCALREDMINE_SCREENSHOTS_DIR="$(mktemp -d /tmp/lrs-shots.XXXXXXXX)"
scripts/swiftpm.sh test --no-parallel --filter DashboardScreenshotsTests.testRenderBackupScreenshots
scripts/swiftpm.sh test --no-parallel --filter DashboardScreenshotsTests.testRenderOperationScreenshots
scripts/swiftpm.sh test --no-parallel --filter DashboardScreenshotsTests.testRenderHelpScreenshots
```

ガイド用の撮影では、ダッシュボードを 1040 × 755、Hyper-V の進捗部分を単独で 660 × 575 にすると全 10 工程を表示できます。実際の画面では工程一覧をスクロールして続きを確認します。

復旧試験で中断させるのは使い捨ての環境の処理に限ります。`redmine recover` の前後で `temporaryData` を比較し、所有記録のないフォルダと復旧用データが保たれることを確認します。シグナル送信直前に PID・開始時刻・実行ファイルを照合しますが、照合から送信までに macOS が PID を再利用する可能性は残ります。

GUI の統合試験では、試験用アプリ、空のデータ保存フォルダ、パスの短いローカル環境フォルダを用意します。`open -n --env LOCALREDMINE_HOME=<環境> --env LOCALREDMINE_PREFERENCES_FILE=<設定> <アプリ>` で起動し、空いているポートを使います。Redmine の統合試験は [CLI とフォルダ](setup.md#cli) と `scripts/verify-redmine.sh` を参照してください。公式の Redmine アーカイブと gem を使い、対応する操作では `--archive` と `--gem-cache` で互換性のある手元の入力も指定できます。

### Redmine の更新試行を検証する

新しい SwiftPM デバッグビルドと隔離環境用の検証スクリプトを使います。実行データ用に本人だけがアクセスできる一時ディレクトリ（権限 `0700`）を作るため、`/Users/Shared` への書き込み権限が必要です。これにより、バックアップ時の添付ファイルのパス照合で `/tmp` の別名による不一致を避けます。サービス停止後に試験データを削除し、指定したディレクトリにコマンドのログを残します。

公式 Redmine 7.0.4 の配布物に試験用の DB 移行を加えて模擬版 7.0.999 を作ります。更新候補の自動検出、試行先の DB だけに移行が記録されること、SHA-256 が一致しない配布物の拒否を確認します。試験用リリース情報のファイル指定はデバッグビルドに限り、配布物の SHA-256 照合も実行します。

```sh
export LOCALREDMINE_BUILD_ROOT="$(mktemp -d /tmp/lrs-trial-build.XXXXXXXX)"
scripts/swiftpm.sh build -j 4
bin="$(scripts/swiftpm.sh build --show-bin-path)"
PYTHONDONTWRITEBYTECODE=1 python3 scripts/verify-redmine-trial.py "$bin/localredmine" "$LOCALREDMINE_BUILD_ROOT/trial-logs"
```

手元の配布物と gem を使う場合は `--archive <ファイル>` と `--gem-cache <ディレクトリ>` を指定します。

撮影時は、模擬リリース一覧と SHA-256 ファイルを置いたフォルダを `LOCALREDMINE_SCREENSHOT_RELEASES` に指定し、使い捨てのデバッグ版アプリを起動します。この指定は「更新を確認」にだけ作用し、バックアップ選択画面まで確認できます。完了画面を撮るには、同じ隔離環境でデバッグ版 CLI から模擬版の試行を実行し、アプリでそのテストサイトを選びます。実際の更新状況はリリース版と公式一覧で確認します。模擬版の画像には、説明文と代替テキストの両方にその旨を明記します。

## 梱包と検証

```sh
scripts/package-app.sh --channel stable
scripts/verify-app-zip.sh "$LOCALREDMINE_BUILD_ROOT/dist/LocalRedmineServer-1.2.0-macos-arm64.zip"
```

stable の成果物には ad-hoc 署名を付けます。検証スクリプトは ZIP を展開し、アプリ識別子、版、arm64 実行ファイル、アイコン、LICENSE、署名の整合性、英日リソースを確認します。検証済み ZIP はビルドルートの `dist/` に残ります。`--output-dir` で変更できるのはビルド側の保存先だけで、指定できる範囲は `dist/` 配下です。

梱包スクリプトはリリース情報に従って、ZIP と `<zip>.sha256` をリポジトリにも配置します。配置先で `<zip>` を ZIP のファイル名に置き換え、`shasum -a 256 -c <zip>.sha256` で照合します。

- **正式版（stable）** は `releases/` 直下に置きます。版と ZIP 名を維持してビルド番号を変更する場合は `--build-revision N` を指定し、別途検証する際は `LOCALREDMINE_BUILD_REVISION=N` を設定します。
- **試験版（verify）** は `--channel verify --verify-number N` で作成し、`releases/tests/` に置きます。正式版と試験版を混在させず、試験版の成果物は GitHub Release に添付しません。

同名の ZIP やチェックサムがあると梱包は止まります。両ファイルを保管し、正式版の差し替えは管理者の指示に従ってください。

配置に失敗するとリリースは未完了で、検証済み ZIP は `dist/` に残ります。未検証の ZIP に対して手動で `place` を実行せず、過去の成果物を削除しないで配置先の競合を解消してから、`--output-dir` に `dist/` 配下の新しいディレクトリを指定して再梱包してください。

梱包試験では `LOCALREDMINE_RELEASE_ROOT` にソースツリー外の一時ディレクトリを絶対パスで指定します。その実行ではここが `releases/` に相当し、試験版はその下の `tests/` に入ります。

## 公開候補の書き出し

ソースのルートで実行します。未作成のパスを、同期ストレージやデータ保存フォルダの外に指定します。任意のデータ保存フォルダや同期ルートを除外するには `LOCALREDMINE_SHARED_ROOT` または `LOCALREDMINE_SYNC_ROOT` を設定します。

```sh
scripts/export-public.sh /path/to/new-public-candidate
```

ファイル一覧の JSON と内容検査の結果を確認します。書き出し先に移動し、別のビルドルートでビルド、試験、梱包、ZIP の検証を行います。

## 開発支援

開発は Anthropic の Claude Code が統括し、OpenAI の Codex とともに実装・検証および README などの文書作成を行いました。OpenAI の ChatGPT は仕様の整理に使用しました。
