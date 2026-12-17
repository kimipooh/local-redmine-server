# 初回セットアップと日常操作

[English](../en/setup.md) · [README](../../README.ja.md)

## 入手と初回起動

1.2.0 の公開後、GitHub リポジトリの「Releases」から `LocalRedmineServer-1.2.0-macos-arm64.zip` と `LocalRedmineServer-1.2.0-macos-arm64.zip.sha256` を入手します。ターミナルでダウンロード先に移動し、次を実行します。

```sh
shasum -a 256 -c LocalRedmineServer-1.2.0-macos-arm64.zip.sha256
```

`OK` を確認して ZIP を展開し、**Local Redmine Server.app** を「アプリケーション」に移します。アプリは ad-hoc 署名で、Apple の公証を受けていません。macOS が起動を止めた場合は、入手元とチェックサムを確認します。一度アプリを開こうとしたあと、「システム設定」→「プライバシーとセキュリティ」で「このまま開く」が表示されていれば選びます。[Apple の手順](https://support.apple.com/ja-jp/102445)

## 必要なソフトを導入する

[Homebrew](https://brew.sh/ja/) を導入した Mac で次を実行します。

```sh
brew install httpd mariadb@11.8 ruby
```

ダッシュボードの「必要なソフトを確認…」で、Apache の `mod_proxy_http`、MariaDB 11.8 系、Ruby 4.0.4 以降と Bundler を確認します。任意のブラウザ用 DB 管理パネルを使う場合は PHP と phpMyAdmin を別途導入します。

サイトの新規作成ごとに、[公式リリース一覧](https://www.redmine.org/releases/released.txt)から対応系列（現在は 7.0）の最新安定版を選びます。安定版は数字 3 要素（X.Y.Z）の版で、各要素を数値として比較し、プレリリースと開発版は除外します。一覧と版ごとの SHA-256 ファイルが一致し、配布物もその SHA-256 と一致した場合に導入します。`--archive` でローカルの配布物を指定した場合も公式情報との照合が必要で、通信なしでは新規作成できません。公式情報と配布物は HTTPS の `www.redmine.org` から取得し、gem は既存の Bundler の取得先（標準の Gemfile では `rubygems.org`）を使います。

進行表示と CLI には、選んだ版と、このアプリでは導入できない未検証の新しい系列を表示します。対応系列の安定版が一覧にない場合は作成を中止します。導入済みの版はサイト詳細に表示します。通信失敗、公式情報の形式不正、SHA-256 不一致、配布物の Gemfile の Ruby 条件不一致、必要なソフトや Bundler の失敗では、理由を表示して作成を中止し、作りかけのサイトを残しません。版と SHA-256 の記録前に中断した場合、再開時にその時点の対応系列の最新安定版を選び直して表示します。記録後は記録した版を使います。既存サイトは自動更新されず、起動・停止で版は変わりません。

### Ruby と MariaDB を更新する

更新前にサイトを停止し、各サイトのバックアップを取ります。Homebrew での導入や更新は利用者がターミナルで実行します。アプリは導入や更新を実行しません。アプリの「必要なソフトを確認…」では、バージョンや formula の情報を Homebrew に問い合わせることがあります。

- MariaDB は `mariadb@11.8` のまま `brew upgrade mariadb@11.8` で更新します。
- Ruby を更新する前に、Homebrew が導入する予定のバージョンを確認し、導入済みのすべての Redmine 系列がその Ruby に対応しているかを [Redmine 公式のインストールガイド](https://www.redmine.org/projects/redmine/wiki/RedmineInstall#Ruby-interpreter-and-supported-databases)で確認します。アプリが使う formula は `ruby` です。対応している場合は `brew upgrade ruby` を実行し、対応していない場合は更新を見送ります。

サイトの起動時には Ruby と Bundler を検査し、既存のサイトの gem を使って Puma を起動します。Ruby が変わっても起動時に gem を再インストールする処理はありません。Redmine の配布物を展開する新規導入や復元では、Gemfile に記載された Ruby の要件も確認します。更新後にサイトを起動できない場合は「サービスログ」で起動エラーを確認します。

## フォルダを選ぶ

![初回起動時の「この Mac だけで使う」と「データ保存フォルダを選択…」](../screenshots/first-launch-ja.png)

1 台で新しく使い始めるなら「この Mac だけで使う」を選びます。ローカル環境フォルダの隣に、名前の末尾に `-Data` を付けた専用のデータ保存フォルダを作ります。設定が中断したら、同じ操作を再試行します。アプリが作った直後の状態を確認できた場合だけ再開します。既存のデータ保存フォルダを使う場合は「データ保存フォルダを選択…」でそのフォルダを選びます。

[別の Mac から移す](another-mac.md)ときは「データ保存フォルダを選択…」で転送した `sites.json` があるフォルダを指定します。[仕組みと保存場所](architecture.md)も参照してください。

「ローカル環境フォルダ」には、この Mac の稼働 DB、ログ、ソケット、実行時の設定が入ります。初期値は `~/Documents/LocalRedmine` です。同期ストレージの外で、データ保存フォルダと別の場所に置きます。変更するには「設定」の「ローカル環境フォルダを選択…」を使い、サービスを停止してからアプリを開き直します。

## サイトを作成して起動する

![「Redmine サイトを追加」で新規作成を選んだときのサイト ID と表示名の入力欄](../screenshots/add-site-ja.png)

1. 「サイトを追加…」→「新規作成」を押し、サイト ID と初期データの言語コードを入力します。表示名は省略できます。
2. 「作成」を押します。取得・検証・導入・HTTP 確認の進み具合がサイト詳細に表示されます。失敗した場合は理由を確認し、「再試行」を選びます。
3. 停止中なら対象サイトの「起動」を選び、「サイトを開く」を押します。新規作成したサイトでは、初期管理者 `admin` でサインインし、初期パスワードを変更します。復元・取り込み後は保存元のアカウントを使います。
4. サービスを止めるには対象サイトの **Redmine「&lt;サイト名&gt;」を停止** ボタンを使います。最新の変更を保存するには先にバックアップします。[バックアップと復元](backup.md)・[LAN 内での利用](lan.md)

**すぐに保存するには、完了画面か「バックアップと復元」で「今すぐバックアップ」を選びます。** 初回の定期バックアップまで、最大で設定間隔分（既定 24 時間）はバックアップがない場合があります。 次回予定は[サイト詳細](backup.md#定期バックアップの予定)で確認できます。

### Redmine の更新を確認する

導入済みのサイトを選び、詳細の「更新を確認」をクリックするか、サイト ID を指定して `localredmine redmine check-updates --site tracker` を実行します。導入済みの版と、同じ系列（メジャー・マイナー番号が同じ）で利用できる最新パッチ版を表示します。候補がなければ、その系列に更新がないことを表示します。候補の SHA-256 は公式一覧と版ごとの SHA-256 ファイルで照合します。確認時に取得するのは公式のリリース情報だけで、サイトは変更しません。プレリリースは対象外です。1.2.0 の対応系列は 7.0 です。未検証の新しい系列は別に表示し、このアプリからは導入できません。

![Sample Tracker のサイト詳細にある「更新を確認」と Redmine 7.0 系列に更新がないことを示す結果](../screenshots/update-check-ja.png)

更新の確認はサイトごとに行います。候補があれば、本番サイトを変更せずに[テストサイトで更新を試せます](backup.md#テストサイトでパッチ更新を試す)。

7.0 から 7.1 や 8.0 など、系列をまたぐアップグレードを試す場合は、サイトデータのコピーを用意し、別環境で [Redmine 公式のアップグレード手順](https://www.redmine.org/projects/redmine/wiki/RedmineUpgrade)に従います。

### 常時運転する

ウィンドウを閉じるか GUI アプリを終了すると、稼働中の通常サイトを別途保存し、定期バックアップは止まります。サイトは監視プロセス（supervisor）の下で動き続けることがあります。[定期バックアップ](backup.md#定期バックアップの予定)には、GUI アプリと通常サイトの両方を稼働させてください。

終了時の保存には 1 分以上かかることがあります。[サイトごとの進捗](backup.md#終了を待つ間にできること)を見て待つか、「バックアップを中止」を選びます。保存中に強制終了しないでください。

停止中のサイトで LaunchAgent を登録すると、ログインセッションで運転できます。GUI を終了しても稼働し、ログアウトすると停止します。ログアウト後も運転するには LaunchDaemon の plist を書き出し、アプリが案内する管理者用コマンドに従います。

### ログとトラブルシューティング

[トラブルシューティング](troubleshooting.md) でログの場所と症状別の対処法を確認できます。「ヘルプ」でサイズを変更できる独立したウィンドウを開けます。英語と日本語は macOS の「言語と地域」でアプリごとに選べます。

### この Mac で登録を解除する

サイト詳細で「この Mac で登録を解除」を選ぶと、サービスを停止し、この Mac の自動起動を解除します。LaunchDaemon の解除に管理者操作が必要な場合は、表示されたコマンドを実行して再試行します。データ保存フォルダ内の登録情報、ローカルデータ、保存世代は残ります。再び使うには、保持されたデータを再接続するか [世代を復元](backup.md#同じ-mac-に復元する) します。

### アプリを入れ替える

バックアップを作成し、対象サイトを停止してから「アプリケーション」のアプリを入れ替えます。データ保存フォルダとローカル環境フォルダを保持します。新しいアプリを開き、版と選択中のフォルダを確認してからサイトを起動します。

## CLI

実行ファイルは `Local Redmine Server.app/Contents/MacOS/localredmine` にあります。フルパスを指定するか、そのディレクトリを `PATH` に追加します。

```sh
localredmine --help
localredmine redmine status --site tracker --json
localredmine redmine check-updates --site tracker
localredmine redmine logs --site tracker
```

すぐにバックアップするには `localredmine redmine save --site tracker` を実行します。状態表示の `localVerifiedGenerations` と、あれば `temporaryData` を確認します。[ローカル復元](backup.md#データ保存フォルダが見つからないとき)と[一時データの片付け](troubleshooting.md#中断後の一時データ)も参照してください。

[定期バックアップの例](backup.md#定期バックアップの予定)と同じ設定を CLI から変更できます。時刻指定と間隔はどちらか一方を指定します。`--site` は保持世代数の確認・変更専用です。

```text
localredmine backup schedule show [--site <id>]
localredmine backup schedule set [--enabled true|false] [--interval-seconds <seconds> | --at HH:mm [--days daily|mon,tue,...]] [--keep <count>]
localredmine backup schedule set --site <id> --keep <count>
localredmine redmine publish --site <id> [--generation <uuid>]
```

[保存世代の整合性検査](backup.md)には `localredmine redmine verify-generation --site <id> --generation <uuid> --source pending|retained|shared|legacy [--json]` を使います。場所は 1 つ選びます。JSON には `code`、`stage`、`site`、`generation`、`source`、`checked`、`unchecked`、`warnings` が入ります。

コマンドの前の `--home <フォルダ>` または `LOCALREDMINE_HOME` で別のローカル環境フォルダを選べます。その環境のデータ保存フォルダは `init --shared-root <フォルダ>` で指定します。GUI を隔離して開く場合は `open -n --env LOCALREDMINE_HOME=/path/to/local-runtime "/path/to/Local Redmine Server.app"` を使います。
