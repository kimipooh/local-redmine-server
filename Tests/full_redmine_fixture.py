"""Full-generation checks on private, offline Redmine installations."""
import hashlib
import http.client
import json
import os
from pathlib import Path
import pwd
import select
import subprocess
import threading
import time
from urllib.parse import unquote, urlsplit

CACHE = Path.home() / 'lws-test/lan-110/gem-cache'
ARCHIVE = Path.home() / 'lws-test/fresh/manual/redmine-7.0.4.tar.gz'


def verify_standard(a, b, root, run, cli, fixture, secrets, manifest, inventory, interruptions=False):
    site = 'standard'
    ports = fixture.ports('127.0.0.1', 4, (a.port, b.port))
    def red(env, action, name=site, *args):
        return env.call('redmine', action, '--site', name, *args)
    def status(env, name=site):
        return json.loads(red(env, 'status', name, '--json'))
    def sql(env, query):
        st = status(env)
        folder = env.home / 'redmine' / site
        assert Path(unquote(urlsplit(st['dataDirectory']).path)) == folder / 'mariadb'
        assert st['databaseConnected'] and st['database'] == 'lw_' + site
        socket = Path(st['databaseSocket'])
        assert socket.is_socket()
        result = subprocess.run([fixture.BREW / 'opt/mariadb@11.8/bin/mariadb', '--no-defaults', '--protocol=socket',
            '--socket=' + str(socket), '--user=' + pwd.getpwuid(os.getuid()).pw_name, '--batch', '--skip-column-names',
            'lw_' + site], input=query.encode(), capture_output=True)
        assert result.returncode == 0, 'Synthetic SQL failed'
        return result.stdout.decode().strip()
    def login(port):
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
        try:
            conn.request('GET', '/login')
            response = conn.getresponse()
            return response.status == 200 and b'id="username"' in response.read()
        finally:
            conn.close()
    def install(name, pair):
        a.call('site', 'create', '--kind', 'redmine', '--id', name)
        red(a, 'install', name, '--puma-port', pair[0], '--web-port', pair[1], '--archive', ARCHIVE, '--gem-cache', CACHE)
        folder = a.home / 'redmine' / name
        secrets.extend((folder / 'secrets' / key).read_text().strip() for key in ('app', 'rails', 'maintenance', 'read'))
        red(a, 'start', name)
    active = []
    try:
        for name, pair in [(site, ports[:2]), ('redpeer', ports[2:])]:
            active.append((a, name))
            install(name, pair)
        shared = inventory(a.shared / 'sites.json'), inventory(a.shared / 'db-dumps')
        peer = a.home / 'redmine/redpeer'
        def peer_identity():
            records = [peer / 'run' / (name + '.json') for name in ('supervisor-direct', 'apache', 'mariadb', 'puma')]
            assert all(record.is_file() for record in records)
            return inventory(peer / 'state'), [inventory(record) for record in records], (peer / 'mariadb').stat().st_ino
        original_peer = peer_identity()
        def capture(label):
            stop = threading.Event()
            checks = []
            def watch():
                while not stop.is_set():
                    try: checks.append(login(ports[3]) and fixture.request(a.port, '/peer/index.html')[0] == 200)
                    except OSError: checks.append(False)
                    stop.wait(.2)
            thread = threading.Thread(target=watch)
            thread.start()
            start = time.monotonic()
            try: row = a.backup('create', '--site', site)['generations'][0]
            finally:
                stop.set()
                thread.join()
            duration = time.monotonic() - start
            assert checks and all(checks), 'Peer service interrupted'
            directory = a.home / 'backups/full' / row['generation']
            print(f'{label}: {sum(p.stat().st_size for p in directory.iterdir() if p.is_file())} vault bytes, '
                  f'{duration:.3f}s, {len(checks)} paired HTTP probes', flush=True)
            return row['generation']
        generation = capture('redmine-standard-empty')
        assert status(a)['responding']
        sql(a, "INSERT INTO issues (tracker_id,project_id,subject,status_id,priority_id,author_id,created_on,updated_on) "
               "VALUES (1,1,'full-backup-ticket',1,1,1,NOW(),NOW())")
        payload = b'full-backup synthetic attachment'
        sha = hashlib.sha256(payload).hexdigest()
        attachment = a.home / 'redmine' / site / 'attachments/sample.bin'
        attachment.write_bytes(payload)
        sql(a, "INSERT INTO attachments(filename,disk_filename,filesize,digest,author_id) "
               f"VALUES ('sample.bin','sample.bin',{len(payload)},'{sha}',1)")
        generation = capture('redmine-standard-attachment')
        red(a, 'stop')
        a.call('db-admin', 'db-start', '--target', 'redmine:' + site)
        a.call('site-backup', 'create', '--site', site, fail=True)
        a.call('db-admin', 'db-stop', '--target', 'redmine:' + site)
        stopped = capture('redmine-standard-stopped')
        assert not status(a)['databaseConnected']
        a.backup('verify', '--generation', stopped)
        a.backup('verify', '--generation', generation)
        archive = root / 'standard.lws'
        a.backup('export', '--generation', generation, '--output', archive)
        info = manifest(archive)
        assert not info['redmine']['lanEnabled'] and 'secret_key_base/secret_token' in info['secretTypes']
        old = json.loads((b.shared / 'sites.json').read_bytes())
        b.call('site-backup', 'import', '--from', archive, '--confirm', fail=True)
        assert not (b.home / 'redmine' / site).exists()
        b.backup('import', '--from', archive, '--dry-run', '--gem-cache', CACHE)
        b.backup('import', '--from', archive, '--confirm', '--gem-cache', CACHE)
        active.append((b, site))
        rows = json.loads((b.shared / 'sites.json').read_bytes())
        assert rows[:-1] == old and rows[-1]['id'] == site and rows[-1]['creationId'] != info['creationId']
        assert not status(b)['databaseConnected']
        red(b, 'start')
        assert login(json.loads((b.home / 'redmine' / site / 'state/install.json').read_bytes())['ports']['web'])
        def check(env):
            assert sql(env, "SELECT COUNT(*) FROM issues WHERE subject='full-backup-ticket'") == '1'
            assert sql(env, "SELECT digest FROM attachments WHERE filename='sample.bin'") == sha
            assert (env.home / 'redmine' / site / 'attachments/sample.bin').read_bytes() == payload
            return sql(env, "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE()")
        red(a, 'start')
        assert check(a) == check(b)
        red(b, 'stop')
        sql(a, "UPDATE issues SET subject='changed-ticket' WHERE subject='full-backup-ticket'")
        attachment.write_bytes(b'changed')
        sql(a, "UPDATE attachments SET filesize=7,digest=SHA2('changed',256) WHERE filename='sample.bin'")
        a.backup('restore', '--site', site, '--generation', generation, '--gem-cache', CACHE)
        assert login(ports[1]) and check(a)
        red(a, 'stop')
        if interruptions:
            for phase in ('quiescing', 'evacuating', 'prepared', 'switching', 'testing', 'checked'):
                for direction in ('resume','rollback'):
                    # A regular extra file in app is retained by both capture and rollback.
                    marker = a.home / 'redmine' / site / 'app/fixture-note.txt'
                    marker.write_text('pre-restore')
                    with subprocess.Popen([run / 'bin/backup-interrupt', a.home, site, generation, phase, cli, CACHE],
                                          env=a.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                        try:
                            assert select.select([child.stdout], [], [], 400)[0]
                            assert child.stdout.readline().strip() == phase.encode(), phase
                        finally:
                            child.kill()
                            child.wait()
                    a.call('redmine', 'start', '--site', site, fail=True)
                    a.backup('restore', '--site', site, '--' + direction, '--gem-cache', CACHE)
                    assert marker.exists() == (direction == 'rollback')
                    print('PASS standard interruption', phase, direction, flush=True)
        assert shared == (inventory(a.shared / 'sites.json'), inventory(a.shared / 'db-dumps'))
        assert original_peer == peer_identity()
        print('PASS standard Redmine round trip and restore', flush=True)
    finally:
        for env, name in reversed(active):
            red(env, 'stop', name)
