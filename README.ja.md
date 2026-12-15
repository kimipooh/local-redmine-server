# Local Redmine Server

日本語 · [English](README.md)

Apple Silicon Mac で Redmine を動かし、個人や同じ LAN 内の小規模チームで使えます。サイトごとに Apache・Puma・MariaDB が動きます。ダッシュボードで稼働状況、ログ、LAN 設定、バックアップと復元を確認できます。

![稼働中の Sample Tracker の直近の保存結果、次回予定（02:00）、未発行の世代 1 件を表示したダッシュボード](docs/screenshots/dashboard-ja.png)

## 仕組み

![ブラウザから Apache、Puma、MariaDB、添付への通信と監視プロセスによる起動・停止](Sources/LocalWebStack/Resources/ja.lproj/diagram-architecture.svg)

ブラウザでチケットを開くと、Apache が要求を Puma 上の Redmine に渡します。チケットはサイト専用の MariaDB に、添付はファイルとして保存されます。[仕組みと保存場所](docs/ja/architecture.md)

## 対応環境

macOS 13 以降と Homebrew が必要です。Homebrew で `httpd`（`mod_proxy_http` を含む）、`mariadb@11.8`、`ruby`（4.0.4 以降と Bundler）を導入します。ブラウザで DB を管理する場合は PHP と phpMyAdmin も利用できます。

## インストールと基本操作

1. 1.2.0 の公開後、GitHub リポジトリの「Releases」から Apple Silicon 用 ZIP と対応する SHA-256 ファイルを入手します。照合と初回起動は [セットアップガイド](docs/ja/setup.md#入手と初回起動) を参照してください。アプリはアドホック署名で、Apple の公証は受けていません。入手元を確認し、照合に成功してから開きます。
2. 「データ保存フォルダを選択…」で専用フォルダを選び、「必要なソフトを確認…」を実行します。「サイトを追加…」→「新規作成」で ID と初期データの言語コードを入力し、「作成」を押します。対応する 7.0 系の最新安定版の取得にインターネット接続が必要です。
3. 停止中なら「起動」を押し、「サイトを開く」を押します。新規サイトでは `admin` でサインインし、初期パスワードを変更します。アプリを閉じてもサイトは動き続けます。停止するには **Redmine「&lt;サイト名&gt;」を停止** を押します。

サイト詳細で [Redmine のパッチ更新を確認](docs/ja/setup.md#redmine-の更新を確認する)し、検証済みバックアップを使って [別のテストサイトで更新を試せます](docs/ja/backup.md#テストサイトでパッチ更新を試す)。本番サイトは変わりません。

## バックアップと別の Mac への引き継ぎ

「保存と復元」→「今すぐバックアップ」で、その時点のデータを世代として保存します。1.2.0 では次の操作ができます。

- 「設定」→「定期バックアップ」で、前回成功からの間隔に加え、[毎日または指定曜日の時刻](docs/ja/backup.md#定期バックアップの予定)を選べます。定期保存は GUI アプリを開いている間だけ動き、通常サイトの稼働を確認してから 1 分間は待機します。終了時にも稼働中の通常サイトを別途保存します。
- 「保存と復元」で[この Mac の実行履歴](docs/ja/backup.md#保存結果を確認する)を開き、ローカル保存と共有フォルダへの発行の結果、次回予定を確認できます。
- [「整合性を確認」](docs/ja/backup.md#復元前にコピーの整合性を確認する)で、保存場所を指定して 1 世代を再検査できます。[復元](docs/ja/backup.md#同じ-mac-に復元する)では世代 ID から利用可能なコピーを自動で選び、サイトのデータを置き換えます。
- 手動・定期・終了時の保存、発行、整合性確認では[工程と処理量](docs/ja/backup.md#保存の進捗と一時停止)を、[Hyper-V 取り込み](docs/ja/migration.md#hyper-v-取り込みの進捗)では検査から登録までの進捗を確認できます。

DB の書き出しと添付の採取の間は、ログインを含む Web 操作ができません。通常は Redmine の再開後に圧縮・検証・発行します。添付をクローンできない場合は一時停止が長くなることがあります。

終了時の保存に 1 分以上かかることがあります。強制終了せず、進捗を見て待つか「保存を中止」を選んでください。[失敗・中断時](docs/ja/troubleshooting.md#保存中に操作できないとき)は、保存と発行の結果に加えてサービスの復帰を確認します。「次の操作」に従い、「ログを開く」でサイトの `logs/operations.log` を確認できます。

[別の Mac に移す](docs/ja/another-mac.md)ときは、移行元でサイトを停止し、DB 管理を終了します。Apache と Puma の停止を確認して「共有フォルダへ保存」を押し、データ保存フォルダ全体のコピーまたは同期が完了してから復元します。引き継ぎ後は移行先だけでサイトを使います。稼働中の DB があるローカル環境フォルダは同期しません。

## ガイド

- [初回セットアップと日常操作](docs/ja/setup.md)
- [LAN 内での利用](docs/ja/lan.md)
- [バックアップと復元](docs/ja/backup.md)
- [Local Web Stack・Hyper-V からの取り込み](docs/ja/migration.md)
- [トラブルシューティング](docs/ja/troubleshooting.md)
- [ビルド・試験・梱包](docs/ja/development.md)

## ライセンス

著作者: Kimiya Kitani

Local Redmine Server は [MIT ライセンス](LICENSE) で配布し、許諾文をアプリに同梱します。Redmine、MariaDB、Ruby の gem、任意の phpMyAdmin、Homebrew の formula は利用者の Mac で取得・導入し、それぞれのライセンスに従います。ZIP には本アプリとそのリソースが入っています。
