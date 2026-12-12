# Local Redmine Server

日本語 · [English](README.md)

Apple Silicon Mac で Redmine を動かし、個人や同じ LAN 内の小規模チームで使えます。サイトごとに Apache・Puma・MariaDB が動きます。ダッシュボードで稼働状況、ログ、LAN 設定、バックアップと復元を確認できます。

新規サイトには、対応系列（現在は 7.0）の最新安定版 Redmine を SHA-256 で照合して導入します。サイト詳細の「更新を確認」で、導入済みの系列に新しいパッチ版があるか確認できます。候補があれば「テストサイトで更新を試す」で、検証済みバックアップから作った隔離サイトで試せます。

![サイト Sample と稼働中のサービスを表示したダッシュボード](docs/screenshots/dashboard-ja.png)

## 対応環境

macOS 13 以降と Homebrew が必要です。Homebrew で `httpd`（`mod_proxy_http` を含む）、`mariadb@11.8`、`ruby`（4.0.4 以降と Bundler）を導入します。ブラウザで DB を管理する場合は PHP と phpMyAdmin も利用できます。

## はじめる

GitHub リポジトリの「Releases」から 1.0.0 の Apple Silicon 用 ZIP と対応する SHA-256 ファイルを入手します。照合と初回起動は [セットアップガイド](docs/ja/setup.md#入手と初回起動) を参照してください。

GUI を閉じても、稼働中の Redmine は動き続けます。サービスを止めるには対象サイトの **Redmine「&lt;サイト名&gt;」を停止** ボタンを使います。定期バックアップは GUI の起動中に実行されます。終了時には稼働中のサイトを別途バックアップします。[バックアップガイド](docs/ja/backup.md)

## ガイド

- [初回セットアップと日常操作](docs/ja/setup.md)
- [LAN 内での利用](docs/ja/lan.md)
- [バックアップと復元](docs/ja/backup.md)
- [移行](docs/ja/migration.md)
- [ビルド・試験・梱包](docs/ja/development.md)

## ライセンス

著作者: Kimiya Kitani

Local Redmine Server は [MIT ライセンス](LICENSE) で配布し、許諾文をアプリに同梱します。Redmine、MariaDB、Ruby の gem、任意の phpMyAdmin、Homebrew の formula は利用者の Mac で取得・導入し、それぞれのライセンスに従います。ZIP には本アプリとそのリソースが入っています。
