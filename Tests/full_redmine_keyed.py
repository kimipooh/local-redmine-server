"""Round trip an offline Redmine plugin migration, theme, attachment and encrypted repository password."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import select
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace


def wait_for_checkpoint(child, errors, phase, check_secrets):
    deadline = time.monotonic() + 600
    expected = phase.encode()
    pending = b''
    while select.select([child.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
        chunk = os.read(child.stdout.fileno(), 4096)
        if not chunk:
            break
        *lines, pending = (pending + chunk).split(b'\n')
        if any(line.strip() == expected for line in lines):
            return
    else:
        raise AssertionError(f'backup-interrupt timed out before {phase}')
    code = child.wait(timeout=max(0, deadline - time.monotonic()))
    errors.seek(0)
    stderr = errors.read()
    try:
        check_secrets(stderr)
    except RuntimeError:
        raise AssertionError(f'backup-interrupt exited {code} before {phase} (stderr withheld)') from None
    head = b"\n".join(stderr.splitlines()[:3])[:1200].decode(errors="replace")
    raise AssertionError(f'backup-interrupt exited {code} before {phase}: {head}')


def verify_restore_ownership_failure(a, fixture, cli, cache, generation, app, theme):
    # Shadow only the synthetic site's client. The supervisor and cleanup sessions
    # use the real client; inject a single reply in the restoring CLI process.
    local_config = a.local / 'config/local.json'
    original_config = local_config.read_bytes()
    prefix = fixture.make_prefix(a.root / 'ownership-fixture')
    formula = prefix / 'opt/mariadb@11.8'
    real = formula.resolve(strict=True)
    formula.unlink()
    (formula / 'bin').mkdir(parents=True)
    for source in real.iterdir():
        if source.name != 'bin':
            (formula / source.name).symlink_to(source)
    for executable in (real / 'bin').iterdir():
        if executable.name != 'mariadb':
            (formula / 'bin' / executable.name).symlink_to(executable)
    wrapper = formula / 'bin/mariadb'
    injector = prefix / 'marker-client.py'
    real_client = real / 'bin/mariadb'
    wrapper.write_text(f'''#!/bin/sh
if [ -f {shlex.quote(str(prefix))}/"$PPID" ]; then
    exec /usr/bin/python3 {shlex.quote(str(injector))} "$@"
fi
exec {shlex.quote(str(real_client))} "$@"
''')
    injector.write_text(f"""
import os, stat, sys, time
from pathlib import Path
control = Path({str(prefix)!r}) / str(os.getppid())
if control.exists() and stat.S_ISREG(os.fstat(0).st_mode):
    if os.pread(0, 256, 0).startswith(b'SELECT token FROM '):
        mode = control.read_text()
        control.unlink()
        if mode == 'timeout':
            time.sleep(10)
        else:
            print('different-owner')
        sys.exit(0)
os.execv({str(real_client)!r}, [{str(real_client)!r}, *sys.argv[1:]])
""")
    wrapper.chmod(0o700)
    site = a.local / 'redmine/keyed'
    files = [app / theme, app / 'config/database.yml', app / 'config/configuration.yml',
             app / 'config/initializers/secret_token.rb', site / 'attachments/keyed.bin',
             site / 'state/install.json', a.shared / 'sites.json']
    before = [path.read_bytes() for path in files]
    journal = a.local / 'state/.full-restore-keyed.json'
    lease = site / 'state/.full-backup-db-lease.json'
    generations = a.local / 'backups/full'
    previous = set(generations.iterdir())
    try:
        fixture.write_prefix(a.local, prefix)
        for mode in ('mismatch', 'timeout'):
            args = [cli, '--home', a.local, 'site-backup', 'restore', '--site', 'keyed',
                    '--generation', generation, '--gem-cache', cache, '--json']
            with subprocess.Popen(args, env=a.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                control = prefix / str(child.pid)
                control.write_text(mode)
                try:
                    out, err = child.communicate(timeout=1200)
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()
            a.assert_clean(out + err)
            assert child.returncode == 1 and not control.exists()
            receipt = (a.local / 'state/.full-backup-last-failure-keyed.json').read_bytes()
            a.assert_clean(receipt)
            failure = json.loads(receipt)
            assert failure['reason'] == json.loads(err)['error']
            if mode == 'timeout':
                detail = failure['ownership']
                assert any(term in failure['reason'] for term in ('wait and retry', '再試行してください'))
                assert detail['caller'] == 'withRedmineReadLock'
                assert detail['stage'] == 'marker' and detail['timedOut'] and detail['exitCode'] == -1
                assert detail['elapsedMilliseconds'] >= 3000
                assert set(detail) == {'caller', 'stage', 'elapsedMilliseconds', 'exitCode', 'timedOut'}
                print('INJECTED ownership timeout', json.dumps(failure, ensure_ascii=False), flush=True)
            else:
                assert any(term in failure['reason'] for term in ('creation ID', '引き継'))
                assert 'ownership' not in failure
            assert not journal.exists() and not lease.exists() and previous == set(generations.iterdir())
            assert not list((a.local / 'backups/redmine').glob('restore-*'))
            assert [path.read_bytes() for path in files] == before
    finally:
        local_config.write_bytes(original_config)
    a.lws('db-admin', 'db-start', '--target', 'redmine:keyed')
    try:
        socket = Path(a.redmine_status()['databaseSocket'])
        assert a.sql(socket, 'lw_keyed', 'SELECT label FROM fixture_backup_rows') == 'fixture-row'
    finally:
        a.lws('db-admin', 'db-stop', '--target', 'redmine:keyed')
    print('PASS restore refused before switching for owner mismatch and timeout, original site retained', flush=True)


def verify_keyed(cli, slot, root, fixture, *, code=True):
    cache = Path.home() / 'lws-test/lan-110/gem-cache'
    archive = Path.home() / 'lws-test/fresh/manual/redmine-7.0.4.tar.gz'
    opts = SimpleNamespace(cli=cli, archive=archive, gem_cache=cache)
    envs = []
    for name in ('a', 'b'):
        directory = root / (('coded-' if code else 'keyed-') + name)
        directory.mkdir(mode=0o700)
        scenario = fixture.Scenario(opts, directory)
        scenario.local = directory / name
        scenario.site = 'keyed'
        scenario.lws('init', '--shared-root', scenario.shared)
        ports = fixture.ports('127.0.0.1', 2)
        scenario.lws('ports', '--site', ports[0], '--health', ports[1])
        envs.append(scenario)
    a, b = envs
    plaintext = secrets.token_hex(24)
    key = secrets.token_hex(32)
    def folder(env):
        return env.local / 'redmine/keyed'
    def rails(env, args, data='', *, install=False):
        st = env.redmine_status()
        assert st['databaseConnected'] and st['database'] == 'lw_keyed'
        site = folder(env)
        bundler = fixture.BREW / 'opt/ruby/bin'
        config = dict(env.env, RAILS_ENV='production', BUNDLE_GEMFILE=str(site / 'app/Gemfile'),
            BUNDLE_PATH=str(site / 'gems'), BUNDLE_APP_CONFIG=str(site / 'config/bundler'),
            BUNDLE_USER_HOME=str(site / 'config/bundler'), BUNDLE_FROZEN='true', BUNDLE_WITHOUT='development:test',
            HOME=str(site), TMPDIR=str(site / 'tmp'), LOCALREDMINE_REDMINE_DATABASE='lw_keyed',
            LOCALREDMINE_REDMINE_DB_SOCKET=st['databaseSocket'], LOCALREDMINE_REDMINE_DB_SECRET=str(site / 'secrets/app'),
            LOCALREDMINE_REDMINE_RAILS_SECRET=str(site / 'secrets/rails'), LOCALREDMINE_REDMINE_ATTACHMENTS=str(site / 'attachments'),
            LOCALREDMINE_REDMINE_CIPHER_KEY=str(site / 'secrets/database-cipher-key'),
            LOCALREDMINE_REDMINE_CONFIGURATION=str(site / 'secrets/configuration.json'),
            PATH=str(bundler) + ':/usr/bin:/bin:/usr/sbin:/sbin')
        if install:
            config['BUNDLE_FROZEN'] = 'false'
        p = subprocess.run([bundler / 'ruby', bundler / 'bundle', *([] if install else ['exec']), *args], cwd=site / 'app',
                           env=config, input=data.encode(), capture_output=True, timeout=180)
        if p.returncode:
            env.assert_clean(p.stderr + p.stdout)
            # Report only the error class or missing gem name, never the Rails inputs.
            detail = re.search(rb"(?:Could not find gem '[A-Za-z0-9_.-]+'|[A-Za-z_:]+(?:Error|Exception))", p.stderr)
            reason = detail.group().decode() if detail else 'exit ' + str(p.returncode)
            raise AssertionError(f'Synthetic bundle {args[0]} failed: {reason}')
    theme = 'themes/fixture/stylesheets/application.css'
    expected_css = b'body { color: #364354; }\n'
    expected_hash = hashlib.sha256(expected_css).digest()
    payload = b'keyed-attachment'
    attach_sha = hashlib.sha256(payload).hexdigest()
    active = []
    ports = fixture.ports('127.0.0.1', 2)
    def backup(env, *args):
        return json.loads(env.lws('site-backup', *args, '--json', timeout=1200))
    def sql(env, stmt):
        return env.sql(Path(env.redmine_status()['databaseSocket']), 'lw_keyed', stmt)
    def check(env):
        assert sql(env, 'SELECT label FROM fixture_backup_rows') == 'fixture-row'
        assert hashlib.sha256((folder(env) / 'app' / theme).read_bytes()).digest() == expected_hash
        if code:
            assert hashlib.sha256((folder(env) / 'app' / script).read_bytes()).digest() == js_hash
        assert (folder(env) / 'attachments/keyed.bin').read_bytes() == payload
        assert sql(env, "SELECT digest FROM attachments WHERE filename='keyed.bin'") == attach_sha
        rails(env, ['rails', 'runner', """
          row = Repository.where(url: 'fixture-local').first!
          abort unless row.read_attribute(:password).start_with?('aes-256-cbc:')
          abort unless row.password == STDIN.read
          abort unless Redmine::Plugin.find(:fixture_backup).version == '1.0'
        """], plaintext)
    try:
        a.lws('site', 'create', '--id', 'keyed', '--kind', 'redmine')
        a.redmine('install', '--puma-port', ports[0], '--web-port', ports[1], *a.install, timeout=3600)
        active.append(a)
        app = folder(a) / 'app'
        plugin = app / 'plugins/fixture_backup'
        migrations = plugin / 'db/migrate'
        migrations.mkdir(parents=True)
        (plugin / 'init.rb').write_text("Redmine::Plugin.register :fixture_backup do\n  name 'Fixture backup'\n  version '1.0'\nend\n")
        (migrations / '001_create_fixture_backup_rows.rb').write_text("""
class CreateFixtureBackupRows < ActiveRecord::Migration[7.0]
  def up
    create_table(:fixture_backup_rows) { |t| t.string :label }
    execute "INSERT INTO fixture_backup_rows (label) VALUES ('fixture-row')"
  end
  def down
    drop_table :fixture_backup_rows
  end
end
""")
        if code:
            (plugin / 'lib').mkdir()
            (plugin / 'lib/fixture_hook.rb').write_text("class FixtureHook < Redmine::Hook::ViewListener\n"
                "  render_on :view_layouts_base_body_bottom, partial: 'fixture_backup/marker'\nend\n")
            with (plugin / 'init.rb').open('a') as f:
                f.write("require_relative 'lib/fixture_hook'\n")
            views = plugin / 'app/views/fixture_backup'
            views.mkdir(parents=True)
            (views / '_marker.html.erb').write_text('<span id="fixture-backup-hook">Fixture</span>')
            (plugin / 'assets').mkdir()
            (plugin / 'assets/fixture.css').write_text('.fixture { color: navy; }')
            script = 'themes/fixture/javascripts/theme.js'
            (app / script).parent.mkdir(parents=True)
            (app / script).write_bytes(b'/* fixture theme */\n')
            js_hash = hashlib.sha256((app / script).read_bytes()).digest()
            standard = set(re.findall(r'^    ([A-Za-z0-9_.-]+) \(', (app / 'Gemfile.lock').read_text(), re.M))
            cached = {m[1] for gem in cache.glob('*.gem')
                      if (m := re.fullmatch(r'([A-Za-z0-9_.-]+?)-[0-9].*\.gem', gem.name))}
            extras = sorted(cached - standard)
            extra_gem = 'mini_portile2' if 'mini_portile2' in extras else next(iter(extras), None)
            if extra_gem:
                (plugin / 'Gemfile').write_text(f"gem '{extra_gem}', require: false\n")
            else:
                print('SKIP additional gem: all cached gems are in the standard lock', flush=True)
        (app / theme).parent.mkdir(parents=True)
        (app / theme).write_bytes(expected_css)
        (folder(a) / 'secrets/database-cipher-key').write_text(key)
        for env in (a, b):
            env.test_secrets += [key, plaintext, json.loads((folder(a) / 'state/install.json').read_bytes())['token']] + [(folder(a) / 'secrets' / name).read_text().strip()
                                                    for name in ('rails','app','maintenance','read')]
        a.lws('db-admin', 'db-start', '--target', 'redmine:keyed')
        try:
            if code and extra_gem:
                # Bundler prunes unused gems from vendor/cache during the standard install.
                local_cache = app / 'vendor/cache'
                local_cache.mkdir(parents=True, exist_ok=True)
                for gem in cache.glob('*.gem'):
                    target = local_cache / gem.name
                    if not target.exists(): shutil.copyfile(gem, target)
                rails(a, ['install','--local'], install=True)
            rails(a, ['rake', 'redmine:plugins:migrate'])
            rails(a, ['rails', 'runner', """
              password = Redmine::Ciphering.encrypt_text(STDIN.read)
              abort unless password.start_with?('aes-256-cbc:')
              Repository.insert_all!([{url: 'fixture-local', password: password}])
            """], plaintext)
            (folder(a) / 'attachments/keyed.bin').write_bytes(payload)
            sql(a, "INSERT INTO attachments(filename,disk_filename,filesize,digest,author_id) "
                   f"VALUES ('keyed.bin','keyed.bin',{len(payload)},'{attach_sha}',1)")
        finally:
            a.lws('db-admin', 'db-stop', '--target', 'redmine:keyed')
        a.redmine('start')
        check(a)
        shared = (a.shared / 'sites.json').read_bytes()
        start = time.monotonic()
        setting = 'config/configuration.yml'
        managed = (app / setting).read_bytes()
        edited = managed + b'\n'
        if code: (app / setting).write_bytes(edited)
        created = backup(a, 'create', '--site', 'keyed')
        generation = created['generations'][0]['generation']
        assessment = created['redmineImport']
        if code:
            assert assessment['classification'] == 'requiresTrust'
            assert any('fixture_backup' in r for r in assessment['reasons'])
            assert any('themes/fixture/javascripts/theme.js' in r for r in assessment['reasons'])
            if extra_gem: assert any(extra_gem in r and 'rubygems.org' in r for r in assessment['reasons'])
            assert assessment['managedSettings'] == [setting] and setting in created['notice']
            assert (app / setting).read_bytes() == edited
        else:
            assert assessment['classification'] == 'standard'
        print('PASS create', assessment['classification'], assessment['reasons'], flush=True)
        elapsed = time.monotonic() - start
        vault = a.local / 'backups/full' / generation
        print(f'redmine-keyed: {sum(p.stat().st_size for p in vault.iterdir() if p.is_file())} vault bytes, {elapsed:.3f}s', flush=True)
        verified = backup(a, 'verify', '--generation', generation)
        assert verified['redmineImport'] == assessment
        if code: assert setting in verified['notice']
        output = root / ('coded.lws' if code else 'keyed.lws')
        backup(a, 'export', '--generation', generation, '--output', output)
        with output.open('rb') as stream:
            assert stream.read(6) == b'LWSB1\n'
            doc = stream.read(int.from_bytes(stream.read(8),'big'))
            a.assert_clean(doc)
            assert 'database_cipher_key' in json.loads(doc)['secretTypes']
            if code:
                stream.read(32)
                for member in json.loads(doc)['members']:
                    if member['path'] == 'site/app/' + setting:
                        assert stream.read(member['size']) == edited
                        break
                    stream.seek(member['size'], 1)
                else: raise AssertionError('Managed setting missing from export')
        previous = json.loads((b.shared / 'sites.json').read_bytes())
        flags = ['--trust-site-code'] if code else []
        def unchanged():
            processes = subprocess.check_output(['/bin/ps','-axo','pid=,command='], text=True)
            scoped = [line for line in processes.splitlines() if str(b.local) + '/' in line]
            return (b.shared / 'sites.json').stat().st_mtime_ns, (b.shared / 'sites.json').read_bytes(), folder(b).exists(), scoped
        before = unchanged()
        preview = backup(b, 'import', '--from', output, '--dry-run')
        assert preview['redmineImport'] == assessment and before == unchanged()
        if code:
            assert setting in preview['notice']
            b.lws('site-backup','import','--from',output,'--confirm', fail=('--trust-site-code',))
            assert before == unchanged() and not folder(b).exists()
        placed = backup(b, 'import', '--from', output, '--gem-cache', cache, '--confirm', *flags)
        if code: assert setting in placed['notice'] and (folder(b) / 'app' / setting).read_bytes() == managed
        active.append(b)
        assert not b.redmine_status()['databaseConnected']
        rows = json.loads((b.shared / 'sites.json').read_bytes())
        assert rows[:-1] == previous and rows[-1]['id'] == 'keyed'
        b.redmine('start')
        port = json.loads((folder(b) / 'state/install.json').read_bytes())['ports']['web']
        assert port not in fixture.EXCLUDED
        http = fixture.request(port, '/login')
        assert http[0] == 200 and 'id="username"' in http[1]
        if code:
            assert 'id="fixture-backup-hook"' in http[1]
            rails(b, ['rails','runner','abort if ActionMailer::Base.perform_deliveries || Setting.webhooks_enabled? || Setting.autofetch_changesets?'])
        check(b)
        print('PASS keyed import, plugin data, file hashes, login and decryption', flush=True)
        b.redmine('stop')
        sql(a, "UPDATE fixture_backup_rows SET label='changed'")
        (app / theme).write_bytes(b'changed')
        restored = backup(a, 'restore', '--site', 'keyed', '--generation', generation, '--gem-cache', cache)
        if code: assert setting in restored['notice'] and (app / setting).read_bytes() == managed
        check(a)
        print('PASS keyed same-site restore', flush=True)
        a.redmine('stop')
        for recovery in ('resume', 'rollback'):
            (app / theme).write_bytes(b'changed')
            with tempfile.TemporaryFile() as errors, subprocess.Popen([slot / 'bin/backup-interrupt', a.local, 'keyed', generation, 'switching',
                                   cli, cache], env=a.env, stdout=subprocess.PIPE, stderr=errors) as child:
                try:
                    wait_for_checkpoint(child, errors, 'switching', a.assert_clean)
                finally:
                    child.kill()
                    child.wait()
            backup(a, 'restore', '--site', 'keyed', '--' + recovery, '--gem-cache', cache)
            assert (app / theme).read_bytes() == (expected_css if recovery == 'resume' else b'changed')
            print('PASS keyed switching', recovery, flush=True)
        if code:
            verify_restore_ownership_failure(a, fixture, cli, cache, generation, app, theme)
            # Retry the same restore and stop just after its candidate DB starts.
            phase = 'candidate-database-started'
            with tempfile.TemporaryFile() as errors, subprocess.Popen([slot / 'bin/backup-interrupt', a.local, 'keyed', generation, phase,
                                   cli, cache], env=a.env, stdout=subprocess.PIPE, stderr=errors) as child:
                try:
                    wait_for_checkpoint(child, errors, phase, a.assert_clean)
                finally:
                    child.kill()
                    child.wait()
            try:
                candidates = list((a.local / 'backups/redmine').glob('restore-*/candidate'))
                assert len(candidates) == 1
                candidate = candidates[0]
                journal = candidate / 'state/install.json'
                receipt = json.loads((candidate / 'run/mariadb.json').read_bytes())
                pid = receipt['process']['pid']
                def owns_candidate():
                    p = subprocess.run(['/bin/ps','-p',str(pid),'-o','command='], capture_output=True, text=True)
                    return p.returncode == 0 and str(candidate) in p.stdout
                assert json.loads(journal.read_bytes())['dataIdentity'] and owns_candidate()
                moved = journal.with_suffix('.fixture')
                journal.rename(moved)
                try:
                    outcome = subprocess.run([cli,'--home',a.local,'site-backup','restore','--site','keyed','--rollback','--json'],
                                             env=a.env, capture_output=True, timeout=180)
                    a.assert_clean(outcome.stderr)
                    assert outcome.returncode == 1 and json.loads(outcome.stderr)['error'] and candidate.exists() and owns_candidate()
                finally:
                    moved.rename(journal)
            finally:
                backup(a,'restore','--site','keyed','--rollback')
            assert not candidate.exists() and not owns_candidate()
            print('PASS candidate ownership persisted before spawn, ambiguous cleanup retained it, verified cleanup stopped it', flush=True)

            pending = migrations / '002_pending_fixture.rb'
            pending.write_text('# fixture migration intentionally not applied\n')
            pending_id = backup(a,'create','--site','keyed')['generations'][0]['generation']
            pending.unlink()
            pending_file = root / 'pending.lws'
            backup(a,'export','--generation',pending_id,'--output',pending_file)
            b.lws('site-backup','import','--from',pending_file,'--site','pending','--confirm',*flags,'--gem-cache',cache,
                  fail=('fixture_backup',),timeout=1200)
            a.lws('site-backup','restore','--generation',pending_id,'--site','keyed','--gem-cache',cache,
                  fail=('fixture_backup',),timeout=1200)
            lock = app / 'Gemfile.lock'
            original_lock = lock.read_bytes()
            try:
                lock.write_bytes(original_lock.replace(b'https://rubygems.org/', b'https://fixture.invalid/'))
                invalid = backup(a,'create','--site','keyed')
                assert invalid['redmineImport']['classification'] == 'unavailable'
                assert 'fixture.invalid' in ' '.join(invalid['redmineImport']['reasons'])
            finally:
                lock.write_bytes(original_lock)
            bad = root / 'unavailable.lws'
            backup(a,'export','--generation',invalid['generations'][0]['generation'],'--output',bad)
            b.lws('site-backup','import','--from',bad,'--site','unavailable','--confirm',*flags,fail=('fixture.invalid',))
            external = app / 'fixture-external'
            external.symlink_to('../unavailable-fixture-target')
            try:
                linked = backup(a,'create','--site','keyed')
                assessment = linked['redmineImport']
                assert assessment['classification'] == 'unavailable' and 'fixture-external' in ' '.join(assessment['reasons'])
                linked_id = linked['generations'][0]['generation']
                assert backup(a,'verify','--generation',linked_id)['redmineImport'] == assessment
            finally:
                external.unlink()
            print('PASS unapplied migration refused on both paths; unsupported gem source refused with trust; link captured without opening target', flush=True)
        assert (a.shared / 'sites.json').read_bytes() == shared
        for env in (a, b):
            for directory in (env.local / 'logs', folder(env) / 'logs', folder(env) / 'app/log'):
                for path in directory.glob('*'):
                    if path.is_file(): env.assert_clean(path.read_bytes())
        print('PASS keyed plugin, migration row, theme, decrypted password, attachment, restore and interruption', flush=True)
    finally:
        for env in reversed(active):
            env.redmine('stop')


if __name__ == '__main__':
    os.umask(0o077)
    slot = Path(sys.argv[1]).resolve(strict=True)
    base = Path.home() / 'lws-test/dbadmin-0101'
    assert slot.parent == base.resolve()
    root = Path(tempfile.mkdtemp(prefix='bk-', dir=base))
    spec = importlib.util.spec_from_file_location('db_fixture', Path(__file__).with_name('verify-db-admin.py'))
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    print('Retained keyed fixture', root, flush=True)
    verify_keyed(slot / 'bin/localredmine', slot, root, fixture)
