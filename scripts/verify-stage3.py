from contextlib import closing
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile


PHP = """<?php
$config = require getenv('LOCALREDMINE_SITE_CONFIG');
$db = new PDO('mysql:unix_socket=' . $config['socket'] . ';dbname=' . $config['database'],
              $config['user'], $config['password']);
if ($_SERVER['REQUEST_METHOD'] === 'POST') {
    $db->exec('CREATE TABLE sample (id INT PRIMARY KEY, answer VARCHAR(40))');
    $db->exec("INSERT INTO sample VALUES (1, 'stage3-pdo-roundtrip')");
}
if ($_SERVER['REQUEST_METHOD'] !== 'HEAD') {
    echo $db->query('SELECT answer FROM sample WHERE id = 1')->fetchColumn();
}
"""


def require(condition, description):
    if not condition:
        raise RuntimeError(description)


class Verification:
    def __init__(self, cli):
        self.cli = cli.resolve(strict=True)
        base = Path.home() / "Documents/LocalRedmine-verify"
        base.mkdir(exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="s3-", dir=base))
        self.homes = [self.root / "a", self.root / "b"]
        self.shared = self.root / "shared"
        self.port = 18080
        self.health = 18079
        self.initialized = []
        self.report(f"検証記録 {self.root / 'result.txt'}")

    def report(self, message):
        print(message, flush=True)
        with (self.root / "result.txt").open("a") as file:
            file.write(message + "\n")

    def run(self, home, *args, success=True):
        environment = {"HOME": str(Path.home()), "PATH": "/usr/bin:/bin"}
        result = subprocess.run([self.cli, "--home", home, *args], env=environment,
                                capture_output=True, text=True, timeout=150)
        require((result.returncode == 0) == success,
                f"{args[0]} の終了コード {result.returncode} が期待と異なります: {result.stderr}")
        return result.stdout if success else result.stderr

    def request(self, path, *, method="GET", expected=200):
        with closing(HTTPConnection("127.0.0.1", self.port, timeout=5)) as connection:
            connection.request(method, path, headers={"Host": f"localhost:{self.port}"})
            response = connection.getresponse()
            require(response.status == expected, f"{method} {path} の HTTP 状態が {response.status}")
            return response.read()

    def status(self, home):
        value = json.loads(self.run(home, "status", "--json", "--check-pages"))
        return ({item["service"]: item for item in value["services"]},
                {item["id"]: item for item in value["sites"]})

    def fixture(self):
        for home in self.homes:
            self.run(home, "init", "--shared-root", self.shared)
            self.initialized.append(home)
        htdocs = self.shared / "htdocs"
        for folder, filename, data in (("pdo", "index.php", PHP), ("failpage", "index.php", "<?php http_response_code(500);"),
                                        ("plain", "index.html", "stage3-static"),
                                        ("unlisted", "single.php", "<?php echo 'not published';")):
            path = htdocs / folder
            path.mkdir()
            (path / filename).write_text(data)
        (htdocs / "single.php").write_text("<?php echo 'stage3-single';")
        (htdocs / "singleXphp").write_text("stage3-unregistered")
        (htdocs / "plain" / "index.html~").write_text("synthetic backup")
        for name, path, kind, extra in (("pdo", "pdo", "php", ["--db"]), ("failpage", "failpage", "php", []),
                                        ("plain", "plain", "static", []), ("single", "single.php", "php", [])):
            self.run(self.homes[0], "site", "add", "--id", name, "--path", path, "--kind", kind, *extra)

    def roundtrip(self):
        a, b = self.homes
        self.run(a, "start")
        require(self.request("/plain/") == b"stage3-static", "静的サイトの応答が不一致")
        self.request("/plain/index.html~", expected=403)
        require(self.request("/single.php") == b"stage3-single", "単独 PHP の応答が不一致")
        self.request("/singleXphp", expected=403)
        self.request("/unlisted/single.php", expected=403)
        self.request("/single.php/extra", expected=403)
        services, sites = self.status(a)
        require(services["apache"]["state"] == "稼働中" and
                sites["failpage"].get("error") == "サイトが HTTP 500 を返しました" and
                sites["failpage"].get("version"), "サイトの HTTP 500 とサービスの状態を区別できません")
        self.report("PASS 静的サイト、単独 PHP の公開範囲、Apache 経由の PHP 版とサイト HTTP 500 の個別表示")

        require(self.request("/pdo/", method="POST") == b"stage3-pdo-roundtrip", "PDO の書き込み失敗")
        self.run(a, "save", "pdo")
        state = json.loads((a / "state/pdo.json").read_text())
        require(not state["unsaved"] and state["generation"], "DB 世代が保存されていません")
        self.run(a, "stop")
        require(not list((b / "mariadb").iterdir()), "Mac B 相当の DB が既に存在します")
        self.run(b, "start", "pdo")
        require(self.request("/pdo/") == b"stage3-pdo-roundtrip", "Mac B 相当で値を復元できません")
        new_state = json.loads((b / "state/pdo.json").read_text())
        require(new_state["generation"] == state["generation"], "復元した世代 ID が不一致")
        self.run(b, "save", "pdo")
        self.run(b, "stop")
        self.report("PASS PDO の書き込み → 停止・保存 → 2 台目相当の別 DB 領域への復元 → 読み出し")

    def collisions(self):
        home = self.homes[0]
        for port in (8888, 8889, 8080, 3306, self.port, self.health):
            site_port = self.port if port == self.health else port
            self.run(home, "ports", "--site", str(site_port), "--health", str(self.health))
            if port in (8888, 8889):
                diagnosis = self.run(home, "doctor")
                configured_ports = re.findall(r"(?:Apache|Nginx|MySQL) ポート: (\d+)", diagnosis)
                if str(port) in configured_ports:
                    require(f"ポート {port} が重複" in diagnosis, "doctor の MAMP 重複警告がありません")
            with socket.socket() as listener:
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                listener.bind(("127.0.0.1", port))
                listener.listen()
                self.run(home, "start", "plain", success=False)
                services, _ = self.status(home)
                error = services["apache"].get("error", "")
                require(services["apache"]["state"] == "起動失敗" and f"ポート使用中: {port}" in error,
                        f"ポート {port} の競合が失敗として記録されません")
                require(str(os.getpid()) in error, f"ポート {port} の占有相手の PID がありません")
                require(listener.getsockname()[1] == port, "占有プロセスへの影響")
            self.report(f"PASS ポート {port} の競合と占有相手の PID")
        self.run(home, "ports", "--site", str(self.port), "--health", str(self.health))

    def cleanup(self):
        failures = []
        for home in reversed(self.initialized):
            try:
                self.run(home, "stop")
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
                failures.append(str(error))
        if failures:
            raise RuntimeError("終了処理: " + "／".join(failures))


def main():
    os.umask(0o077)
    run = Verification(Path(sys.argv[1]))
    try:
        try:
            run.fixture()
            run.roundtrip()
            run.collisions()
        finally:
            run.cleanup()
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        run.report(f"FAIL {error}")
        return 1
    run.report("PASS 段階3の検証")
    return 0


if __name__ == "__main__":
    sys.exit(main())
