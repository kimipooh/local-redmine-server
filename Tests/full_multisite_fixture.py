"""Offline two-site WordPress network, including exact URL admission and recovery."""
import hashlib
import http.client
import json
import os
import select
import subprocess
import time


def verify_network(a, b, slot, root, cli_fixture, php, setup_wp, cache, manifest):
    site = a.folder('blog')
    domain = f'localhost:{a.port}'
    url = 'http://' + domain + '/blog/'
    sample = 'wp-content/uploads/sites/2/network-fixture.bin'
    body = b'two-site backup'
    def wp(code):
        result = subprocess.run([cli_fixture.BREW / ('opt/php@' + php) / 'bin/php', cli_fixture.BREW / 'bin/wp',
            '--skip-packages', '--path=' + str(site), '--url=' + url, 'eval', code], timeout=180,
            env=dict(a.env, HOME=str(a.home), WP_CLI_DISABLE_AUTO_CHECK_UPDATE='1',
                     LOCALREDMINE_SITE_CONFIG=str(a.home / 'config/db-blog.php')), capture_output=True)
        if result.returncode:
            import re
            match = re.search(rb'(?:Call to undefined (?:function|method)|Class) ([A-Za-z0-9_:\\]+)', result.stderr)
            cause = match.group(0).decode() if match else 'exit ' + str(result.returncode)
            raise RuntimeError('Offline network installation failed: ' + cause)
    def check(env):
        for path, expected in [('/blog/', 'BackupFixture'), ('/blog/child/', 'BackupChild')]:
            conn = http.client.HTTPConnection('127.0.0.1', env.port, timeout=20)
            try:
                conn.request('GET', path, headers={'Host': domain})
                response = conn.getresponse()
                marker = expected.encode() in response.read()
                assert response.status == 200 and marker, f'{path} returned HTTP {response.status}, {expected} present={marker}'
            finally:
                conn.close()
        assert env.sql('blog', "SELECT option_value FROM wp_2_options WHERE option_name='blogname'") == 'BackupChild'
        assert hashlib.sha256((env.folder('blog') / sample).read_bytes()).digest() == hashlib.sha256(body).digest()
    try:
        setup_wp(a, cache)
        plugins = site / 'wp-content/mu-plugins'
        plugins.mkdir(exist_ok=True)
        (plugins / 'offline-fixture.php').write_text("<?php add_filter('pre_wp_mail','__return_true');")
        wp("global $wpdb; require_once ABSPATH.'wp-admin/includes/upgrade.php'; "
           "foreach ($wpdb->tables('ms_global') as $table => $name) { $wpdb->$table=$name; } install_network(); "
           f"$v=populate_network(1,'{domain}','fixture@example.invalid','BackupFixture','/blog/',false); "
           "if (is_wp_error($v)) exit(2);")
        config = site / 'wp-config.php'
        constants = {'MULTISITE':'true','SUBDOMAIN_INSTALL':'false','DOMAIN_CURRENT_SITE':repr(domain),
                     'PATH_CURRENT_SITE':"'/blog/'",'SITE_ID_CURRENT_SITE':'1','BLOG_ID_CURRENT_SITE':'1'}
        config.write_text(config.read_text().replace('$table_prefix=', ''.join(
            f"define('{key}',{value});\n" for key, value in constants.items()) + '$table_prefix='))
        wp(f"update_network_option(1,'siteurl','{url}'); $id=wp_insert_site(['domain'=>'{domain}',"
           "'path'=>'/blog/child/','network_id'=>1,'title'=>'BackupChild','user_id'=>1]); "
           "if (is_wp_error($id) || (int)$id !== 2) exit(2); switch_to_blog(2); "
           f"update_option('home','{url}child'); update_option('siteurl','{url}child'); update_option('blogname','BackupChild');")
        (site / '.htaccess').write_text("RewriteEngine On\nRewriteBase /blog/\nRewriteRule ^index\\.php$ - [L]\n"
            "RewriteCond %{REQUEST_FILENAME} !-f\nRewriteCond %{REQUEST_FILENAME} !-d\nRewriteRule . index.php [L]\n")
        (site / sample).parent.mkdir(parents=True, exist_ok=True)
        (site / sample).write_bytes(body)
        # The single-site PHP workers predate the new network constants and rewrite rules.
        a.call('stop')
        a.call('start', 'blog')
        check(a)
        original = (a.shared / 'sites.json').read_bytes()
        start = time.monotonic()
        generation = a.backup('create', '--site', 'blog')['generations'][0]['generation']
        elapsed = time.monotonic() - start
        vault = a.home / 'backups/full' / generation
        print(f'multisite: {sum(p.stat().st_size for p in vault.iterdir() if p.is_file())} vault bytes, {elapsed:.3f}s', flush=True)
        a.backup('verify', '--generation', generation)
        target = root / 'network.lws'
        a.backup('export', '--generation', generation, '--output', target)
        info = manifest(target)
        assert info['multisite'] == dict(mode='subdirectory', siteCount=2, networkURL=url)
        old = json.loads((b.shared / 'sites.json').read_bytes())
        for flag in ('--dry-run', '--confirm'):
            refusal = b.call('site-backup','import','--from',target,flag,fail=True)
            assert url.encode() in refusal, 'URL refusal must identify the required original URL'
            assert not b.folder('blog').exists() and json.loads((b.shared / 'sites.json').read_bytes()) == old
        a.call('stop')
        b.call('ports','--site',a.port,'--health',cli_fixture.ports('127.0.0.1',1,(a.port,))[0])
        b.port = a.port
        assert url.encode() in b.call('site-backup','import','--from',target,'--path','moved','--dry-run',fail=True)
        b.backup('import','--from',target,'--dry-run')
        b.backup('import','--from',target,'--confirm')
        rows = json.loads((b.shared / 'sites.json').read_bytes())
        assert rows[:-1] == old and rows[-1]['multisiteDomain'] == domain
        assert all((site / name).read_bytes() == (b.folder('blog') / name).read_bytes() for name in ('.htaccess','wp-config.php'))
        b.call('start','blog')
        check(b)
        b.call('stop')
        print('PASS multisite import, unchanged URL, both HTTP pages, child options and upload', flush=True)
        a.call('start','blog')
        a.sql('blog', "UPDATE wp_2_options SET option_value='changed' WHERE option_name='blogname'")
        (site / sample).write_bytes(b'changed')
        a.backup('restore','--site','blog','--generation',generation,'--confirm-shared-files')
        check(a)
        a.call('stop')
        for recovery in ('resume','rollback'):
            (site / sample).write_bytes(b'changed')
            with subprocess.Popen([slot / 'bin/backup-interrupt',a.home,'blog',generation,'switching-database'],
                                  env=a.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
                try:
                    assert select.select([child.stdout],[],[],600)[0] and child.stdout.readline().strip() == b'switching-database'
                finally:
                    child.kill()
                    child.wait()
            a.backup('restore','--site','blog','--' + recovery,'--confirm-shared-files')
            assert (site / sample).read_bytes() == (body if recovery == 'resume' else b'changed')
        assert (a.shared / 'sites.json').read_bytes() == original
        print('PASS multisite same-site restore, resume and rollback', flush=True)
        a.call('start', 'blog')
        child_host = 'child.' + domain
        old_config = config.read_bytes()
        assert old_config.count(b"define('SUBDOMAIN_INSTALL',false);") == 1
        config.write_bytes(old_config.replace(b"define('SUBDOMAIN_INSTALL',false);", b"define('SUBDOMAIN_INSTALL',true);"))
        a.sql('blog', f"UPDATE wp_blogs SET domain='{child_host}',path='/blog/' WHERE blog_id=2; "
              f"UPDATE wp_2_options SET option_value='http://{child_host}/blog' WHERE option_name IN ('home','siteurl'); "
              "UPDATE wp_sitemeta SET meta_value='1' WHERE meta_key='subdomain_install';")
        subdomain = a.backup('create', '--site', 'blog')
        notice = subdomain['notice']
        assert '子サイト' in notice or 'Child sites' in notice
        archive = root / 'subdomain.lws'
        a.backup('export','--generation',subdomain['generations'][0]['generation'],'--output',archive)
        a.call('stop')
        third = type(b)('network/c', [a.port, cli_fixture.ports('127.0.0.1',1,(a.port,))[0]])
        try:
            imported = third.backup('import','--from',archive,'--confirm')
            assert notice in imported['notice']
            third.call('start','blog')
            assert cli_fixture.request(a.port, '/blog/', host=domain)[0] == 200
            assert cli_fixture.request(a.port, '/blog/', host=child_host)[0] == 421
            print('PASS subdomain create/import notices, parent HTTP 200, child HTTP 421', flush=True)
        finally:
            third.call('stop')
    finally:
        for env in (a,b): env.call('stop')
