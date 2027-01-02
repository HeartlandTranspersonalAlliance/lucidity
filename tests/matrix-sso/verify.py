"""Dex 2.45.1 local rehearsal. Never sends requests to any remote service."""
import base64
from contextlib import contextmanager
import hashlib
import html
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qs, urlencode, urljoin, urlsplit

import bcrypt
import jwt
import yaml

ROOT = Path(__file__).resolve().parent
PUBLIC = '127.0.0.1'
PRIVATE = '127.0.0.2'
CLIENT = 'lucidity-matrix'
ORIGIN = 'https://matrix.heartlandta.org'
RETURN_PATH = '/_continuwuity/oidc/complete'
DOMAINS = ['psychedelickc.org', 'heartlandta.org', 'safejourneysanctum.org']
EMERGENCY = 'recovery-01@example.invalid'


def config():
    c = yaml.safe_load((ROOT / 'dex.example.yaml').read_text())
    assert c['issuer'] == ORIGIN + '/_auth'
    assert c['web']['http'] == '127.0.0.1:5556'
    assert c['connectors'] == [dict(type='google', id='google', name='Google', config=dict(
        clientID='$GOOGLE_BROKER_CLIENT_ID', clientSecret='$GOOGLE_BROKER_CLIENT_SECRET',
        redirectURI=c['issuer'] + '/callback', scopes=['profile', 'email'], hostedDomains=DOMAINS))]
    assert c['staticClients'] == [dict(id=CLIENT, name='Heartland Matrix',
                                       secretEnv='MATRIX_BROKER_CLIENT_SECRET',
                                       redirectURIs=[ORIGIN + RETURN_PATH])]
    assert c['enablePasswordDB'] and len(c['staticPasswords']) == 1
    p = c['staticPasswords'][0]
    assert p['email'] == EMERGENCY and p['hashFromEnv'] == 'MATRIX_RECOVERY_BCRYPT'
    assert not p['emailVerified'] and 'groups' not in p and 'hash' not in p
    assert c['storage']['type'] == 'sqlite3'
    assert c['oauth2']['grantTypes'] == ['authorization_code']
    assert not {'telemetry', 'grpc'} & c.keys()
    return c


@contextmanager
def server(cmd, env, port):
    proc = subprocess.Popen(cmd, cwd=env['HOME'], env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        for _ in range(120):
            if proc.poll() is not None:
                raise RuntimeError('Local process failed to start')
            try:
                with socket.create_connection((PUBLIC, port), timeout=.2):
                    break
            except OSError:
                time.sleep(.05)
        else:
            raise TimeoutError('Local process did not start')
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        proc.stderr.close()


def rehearse(tmp, dex, nginx, matrix):
    c = config()
    web = tmp / 'web'
    for folder in (dex.parent.parent / 'share/web', ROOT / 'overlay'):
        for source in folder.rglob('*'):
            if source.is_file():
                dest = web / source.relative_to(folder)
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, dest)
    with socket.socket() as a, socket.socket() as b:
        a.bind((PUBLIC, 0))
        b.bind((PUBLIC, 0))
        dexport = a.getsockname()[1]
        port = b.getsockname()[1]
    origin = f'http://{PUBLIC}:{port}'
    issuer = origin + '/_auth'
    redirect = origin + RETURN_PATH
    c['issuer'] = issuer
    c['web']['http'] = f'{PUBLIC}:{dexport}'
    c['storage']['config']['file'] = str(tmp / 'test.db')
    c['staticClients'][0]['redirectURIs'] = [redirect]
    # No real Google connector is ever initialized, even at startup.
    c['connectors'] = [dict(id='google', name='Google', type='mockCallback', config={})]
    conf = tmp / 'test.yaml'
    conf.write_text(yaml.safe_dump(c))
    secret = secrets.token_urlsafe(36)
    password = secrets.token_urlsafe(32)
    env = dict(HOME=str(tmp), TMPDIR=str(tmp), DEX_FRONTEND_DIR=str(web),
               MATRIX_BROKER_CLIENT_SECRET=secret,
               MATRIX_RECOVERY_BCRYPT=bcrypt.hashpw(password.encode(), bcrypt.gensalt(12)).decode(),
               HTTP_PROXY='http://127.0.0.1:1', HTTPS_PROXY='http://127.0.0.1:1')
    maps = (ROOT / 'routes.http.conf').read_text().replace('192.0.2.10/32', PRIVATE + '/32')
    routes = (ROOT / 'routes.server.conf').read_text().replace('127.0.0.1:5556', c['web']['http'])
    ng = tmp / 'nginx.conf'
    ng.write_text(f"""pid nginx.pid;
master_process off;
daemon off;
error_log stderr warn;
events {{}}
http {{
    access_log off;
    client_body_temp_path body;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    uwsgi_temp_path uwsgi;
    scgi_temp_path scgi;
    {maps}
    server {{
        listen 127.0.0.1:{port};
        server_name 127.0.0.1;
        {routes}
        location / {{ return 404; }}
    }}
}}
""")

    def request(url, expected=200, *, form=None, private=False, token=False):
        target = urlsplit(urljoin(origin, url))
        assert target.scheme == 'http' and target.netloc == f'{PUBLIC}:{port}'
        conn = http.client.HTTPConnection(PUBLIC, port, timeout=4,
                                          source_address=(PRIVATE if private else PUBLIC, 0))
        headers = {'X-Forwarded-For': PRIVATE, 'CF-Connecting-IP': PRIVATE}
        if token:
            headers['Authorization'] = 'Basic ' + base64.b64encode(f'{CLIENT}:{secret}'.encode()).decode()
        if form is not None:
            headers['Content-Type'] = 'application/x-www-form-urlencoded'
        try:
            path = target.path + ('?' + target.query if target.query else '')
            conn.request('GET' if form is None else 'POST', path,
                         None if form is None else urlencode(form), headers)
            response = conn.getresponse()
            body = response.read().decode()
            assert response.status == expected, (target.path, response.status, expected)
            if response.status == 200:
                assert 'no-store' in response.getheader('Cache-Control', '')
            if response.status == 200 and response.getheader('Content-Type', '').startswith('text/html'):
                for name, value in c['web']['headers'].items():
                    assert response.getheader(name) == value
                assert response.getheader('Referrer-Policy') == 'no-referrer'
            if expected in (302, 303):
                return urljoin(url, response.getheader('Location'))
            return body
        finally:
            conn.close()

    def login(local, negatives=True):
        state, nonce, verifier = (secrets.token_urlsafe(48) for _ in range(3))
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip('=')
        args = dict(client_id=CLIENT, scope='openid profile', response_type='code',
                    redirect_uri=redirect, state=state, nonce=nonce,
                    code_challenge=challenge, code_challenge_method='S256')
        auth = issuer + '/auth?' + urlencode(args)
        page = request(auth, private=local)
        assert page.index('Sign in with Google') < page.index('Emergency administrator access')
        assert 'type="password"' not in page
        for asset in re.findall(r'(?:src|href)="([^"]+\.(?:css|svg))"', page):
            assert request(urljoin(auth, html.unescape(asset)))
        links = [urljoin(auth, html.unescape(x)) for x in re.findall(r'<a [^>]*href="([^"]+)"', page)]
        assert [urlsplit(x).path for x in links] == ['/_auth/auth/google', '/_auth/auth/local']
        if negatives:
            bad = dict(args, redirect_uri=origin + '/unregistered')
            request(issuer + '/auth/google?' + urlencode(bad), 400)
            request(issuer + '/auth/local?' + urlencode(bad), 400, private=True)
            forced = request(auth + '&connector_id=local', 302)
            request(forced, 404)
        if local:
            request(links[1], 404)
            form = request(links[1], 302, private=True)
            assert form.startswith(issuer + '/auth/local/login?')
            request(form, 404)
            request(form, 404, form=dict(login=EMERGENCY, password=password))
            markup = request(form, private=True)
            assert 'Recovery email' in markup and 'name="password"' in markup
            action = html.unescape(re.search(r'<form [^>]*action="([^"]+)"', markup)[1])
            assert urljoin(form, action) == form
            if negatives:
                assert 'Back to sign in' in markup
                for name, candidate in [('recovery-01', password), ('uninvited@example.invalid', password),
                                        (EMERGENCY, 'invalid')]:
                    rejected = request(form, 401, private=True, form=dict(login=name, password=candidate))
                    assert 'role="alert"' in rejected and password not in rejected
            result = request(form, 303, private=True, form=dict(login=EMERGENCY, password=password))
        else:
            callback = request(links[0], 302)
            assert callback.startswith(issuer + '/callback?')
            result = request(callback, 303)
        assert result.startswith(redirect + '?')
        params = parse_qs(urlsplit(result).query)
        assert params['state'] == [state]
        exchange = dict(grant_type='authorization_code', code_verifier=verifier,
                        redirect_uri=redirect, code=params['code'][0])
        invalid = dict(exchange, code_verifier=secrets.token_urlsafe(48))
        request(issuer + '/token', 400, form=invalid, token=True)
        tokens = json.loads(request(issuer + '/token', form=exchange, token=True))
        request(issuer + '/token', 400, form=exchange, token=True)
        assert 'refresh_token' not in tokens
        keys = jwt.PyJWKSet.from_dict(json.loads(request(issuer + '/keys')))
        id_token = tokens['id_token']
        kid = jwt.get_unverified_header(id_token)['kid']
        claims = jwt.decode(id_token, keys[kid].key, algorithms=['RS256'], issuer=issuer,
                            audience=CLIENT, options={'require': ['exp', 'iat', 'sub']})
        assert claims['nonce'] == nonce and claims['sub']
        assert not {'groups', 'roles', 'admin'} & claims.keys()
        return claims['sub']

    def homeserver(binary):
        """Run the pinned server against the mock connector with a fresh database."""
        from http.cookies import SimpleCookie
        with socket.socket() as sock:
            sock.bind((PUBLIC, 0))
            hs_port = sock.getsockname()[1]
        local = f'http://{PUBLIC}:{hs_port}'
        db = tmp / 'matrix'
        db.mkdir()
        keyfile = tmp / 'client-secret'
        keyfile.write_text(secret)
        cfg = tmp / 'matrix.toml'
        cfg.write_text(f"""
[global]
server_name = "example.invalid"
address = "127.0.0.1"
port = {hs_port}
database_path = "{db}"
allow_federation = false
allow_registration = false
allow_announcements_check = false
startup_netburst = false
db_cache_capacity_mb = 64
log = "warn"
[global.well_known]
client = "{origin}"
[global.oauth.oidc]
discovery_url = "{issuer}"
client_id = "{CLIENT}"
client_secret_file = "{keyfile}"
prompt_for_localpart = true
provider_name = "Google Workspace"
""")
        # Seed three local accounts on the same database while legacy login
        # is enabled. Keep their sessions to verify permissions after cutover.
        names = ('returning', 'recovery', 'ordinary')
        old = {name: 'fixture-' + secrets.token_hex(18) for name in names}
        cmd = [str(binary), '-c', str(cfg)]
        child_env = {'HOME': str(tmp), 'TMPDIR': str(tmp)}
        api = '/_matrix/client/v3/'
        admin = '/_continuwuity/admin/rooms/list'
        matrix_config = cfg.read_text()
        base, oidc = matrix_config.split('[global.oauth.oidc]')

        def write_config(extra='', delegated=True):
            text = base.replace('[global]', '[global]\nadmins_from_room = false\n' + extra)
            if delegated:
                text += '[global.oauth.oidc]' + oidc
            new = cfg.with_suffix('.new')
            new.write_text(text)
            new.replace(cfg)

        def call(path, payload=None, token=None):
            conn = http.client.HTTPConnection(PUBLIC, hs_port, timeout=5)
            try:
                headers = {'Content-Type': 'application/json'}
                if token:
                    headers['Authorization'] = 'Bearer ' + token
                conn.request('POST' if payload is not None else 'GET', path,
                             json.dumps(payload) if payload is not None else None, headers)
                response = conn.getresponse()
                return response.status, response.read()
            finally:
                conn.close()

        def seed():
            commands = [f'users create {name} {value}' for name, value in old.items()]
            write_config('admin_execute = ' + json.dumps(commands), delegated=False)
            devices = {}
            with server(cmd, child_env, hs_port):
                for name in names:
                    for _ in range(80):
                        if call(api + 'profile/@' + name + ':example.invalid')[0] == 200:
                            break
                        time.sleep(.1)
                    else:
                        raise RuntimeError('Synthetic accounts unavailable')
                    status, reply = call(api + 'login', dict(type='m.login.password',
                        identifier={'type': 'm.id.user', 'user': name}, password=old[name]))
                    assert status == 200, status
                    devices[name] = json.loads(reply)['access_token']
            return devices

        def permissions(devices):
            return tuple(call(admin, token=devices[name])[0] for name in names)

        def set_admins(usernames):
            write_config('admins_list = ' + json.dumps([f'@{name}:example.invalid' for name in usernames]))

        devices = seed()
        set_admins(['recovery'])
        cookies = SimpleCookie()

        def visit(url, form=None):
            target = urlsplit(urljoin(origin, url))
            assert target.scheme == 'http' and target.netloc in {urlsplit(local).netloc, urlsplit(origin).netloc}
            assert target.path.startswith('/_continuwuity/')
            conn = http.client.HTTPConnection(PUBLIC, hs_port, timeout=10)
            try:
                headers = {'Host': urlsplit(origin).netloc, 'Origin': origin, 'Sec-Fetch-Site': 'same-origin',
                           'Sec-Fetch-Mode': 'navigate', 'Sec-Fetch-Dest': 'document', 'Sec-Fetch-User': '?1'}
                if cookies:
                    headers['Cookie'] = '; '.join(f'{k}={v.value}' for k, v in cookies.items())
                if form:
                    headers['Content-Type'] = 'application/x-www-form-urlencoded'
                conn.request('POST' if form else 'GET', target.path + ('?' + target.query if target.query else ''),
                             urlencode(form) if form else None, headers)
                resp = conn.getresponse()
                for key, value in resp.getheaders():
                    if key.lower() == 'set-cookie':
                        cookies.load(value)
                page = resp.read().decode()
                if resp.status in {302, 303, 307, 308}:
                    return resp.getheader('Location')
                assert resp.status == 200, (target.path, resp.status)
                return page
            finally:
                conn.close()

        def authorize(emergency=False):
            cookies.clear()
            page = visit('/_continuwuity/account/login')
            assert 'Continue with Google Workspace' in page
            auth = html.unescape(re.search(r'<a class="button provider-button" href="([^"]+)"', page)[1])
            assert auth.startswith(issuer + '/auth?')
            chooser = request(auth)
            links = [urljoin(auth, html.unescape(x)) for x in re.findall(r'<a [^>]*href="([^"]+)"', chooser)]
            if emergency:
                form = request(links[1], 302, private=True)
                complete = request(form, 303, private=True, form=dict(login=EMERGENCY, password=password))
            else:
                complete = request(request(links[0], 302), 303)
            assert complete.startswith(redirect + '?')
            return complete

        with server(cmd, child_env, hs_port) as proc:
            active = permissions(devices)
            assert active == (403, 200, 403), active
            url = authorize()
            assert 'name="username"' in visit(url)
            assert 'name="password"' in visit(url, dict(username='returning'))
            assert 'name="password"' in visit(url, dict(username='returning', password='wrong'))
            account = visit(url, dict(username='returning', password=old['returning']))
            assert '@returning:example.invalid' in visit(account)
            print('PASS  Existing Matrix ID requires old password and links successfully')
            assert '@returning:example.invalid' in visit(visit(authorize()))
            print('PASS  Repeat sign-in returns to the linked account')
            url = authorize(True)
            assert 'name="username"' in visit(url)
            assert 'name="password"' in visit(url, dict(username='recovery'))
            recovery = visit(url, dict(username='recovery', password=old['recovery']))
            assert '@recovery:example.invalid' in visit(recovery)
            assert '@recovery:example.invalid' in visit(visit(authorize(True)))
            print('PASS  Recovery uses an independent Matrix account')
            # The test adapter supplies a verified fixture. The service account
            # and Google's live Directory are deliberately outside this test.
            sys.path.insert(0, str(ROOT.parents[1]))
            from scripts import matrix_board as board
            assert set(DOMAINS) == board.DOMAINS
            email = 'synthetic@heartlandta.org'
            mxid = '@returning:heartlandta.org'
            protected = {'@recovery:heartlandta.org'}
            member = board.Member(subject='10001', email=email, kind='USER', status='ACTIVE',
                                  direct=True, internal=True, suspended=False)
            binding = board.Binding(subject=member.subject, hosted_domain='psychedelickc.org',
                                    email=email, mxid=mxid, verified=True, email_verified=True)
            managed = frozenset()
            for members, expected in [((member,), (200, 200, 403)), ((), (403, 200, 403))]:
                now = int(time.time())
                roster = board.Roster(group_id='fixture', email=board.GROUP, fetched_at=now,
                                      complete=True, members=members)
                plan = board.plan(pinned_group_id='fixture', roster=roster, bindings=[binding],
                                  admins=managed | protected, managed=managed, protected=protected,
                                  now=now, max_age=300)
                assert (plan.grant if members else plan.revoke) == {mxid}
                # Use only the two fixture accounts on example.invalid.
                assert plan.managed <= {mxid}
                set_admins(['recovery', 'returning'] if mxid in plan.managed else ['recovery'])
                proc.send_signal(signal.SIGUSR1)
                for _ in range(50):
                    if permissions(devices) == expected:
                        break
                    time.sleep(.1)
                else:
                    raise AssertionError(permissions(devices))
                managed = plan.managed
            print('PASS  Admin rights granted and withdrawn on existing sessions. Recovery retained')

        # Rehearse pre-provisioning in another disposable database. The mock
        # connector has the fixed upstream ID below in the pinned Dex build.
        import dataclasses
        new_db = tmp / 'matrix-provision'
        new_db.mkdir()
        base = base.replace(str(db), str(new_db))
        member = dataclasses.replace(member, subject='0-385-28089-0', email='fresh@heartlandta.org')
        assert board.dex_subject(member.subject) == google_sub
        roster = dataclasses.replace(roster, members=(member,))
        inputs = dict(pinned_group_id='fixture', roster=roster, reserved=protected,
                      now=int(time.time()), max_age=300)
        create = board.provision(**inputs, occupied=set(), links={})
        assert create == board.Provisioning((('@fresh:heartlandta.org', google_sub),), frozenset())
        # Both actions run together in the server's ordered admin command
        # queue. Never enable ignore-errors or stage commands in a live log.
        mxid, subject = create.create[0]
        name = mxid.split(':')[0][1:]
        commands = [f'users create {name}', f'oidc link @{name}:example.invalid {subject}']
        write_config('admin_signal_execute = ' + json.dumps(commands))
        with server(cmd, child_env, hs_port) as proc:
            for _ in range(80):
                if call('/_matrix/client/versions')[0] == 200:
                    break
                time.sleep(.1)
            else:
                raise RuntimeError('Provisioning fixture did not start')
            proc.send_signal(signal.SIGUSR2)
            for _ in range(70):
                if call(api + 'profile/@fresh:example.invalid')[0] == 200:
                    break
                time.sleep(.1)
            else:
                raise RuntimeError('Account was not provisioned')
            assert '@fresh:example.invalid' in visit(visit(authorize()))
            rerun = board.provision(**inputs, occupied={mxid}, links={subject:mxid})
            assert not rerun.create and not rerun.review
            print('PASS  Board account created, linked, signed in without setup and skipped on rerun')

    args = [str(dex), 'serve', str(conf)]
    with server([str(nginx), '-e', 'stderr', '-p', str(tmp), '-c', str(ng)], dict(HOME=str(tmp)), port):
        with server(args, env, dexport):
            discovery = json.loads(request(issuer + '/.well-known/openid-configuration'))
            assert discovery['issuer'] == issuer and discovery['authorization_endpoint'] == issuer + '/auth'
            assert discovery['grant_types_supported'] == ['authorization_code']
            assert request(issuer + '/theme/styles.css').find('.google') >= 0
            assert '<svg' in request(issuer + '/static/img/google-icon.svg')
            for path in ('/auth/local', '/auth/local/login', '/auth/local/login/', '/auth/%6cocal',
                         '/auth/local%2Flogin', '/auth//local/login', '/device/code', '/token/introspect'):
                request(issuer + path, 404)
            request(issuer + '/token', 400, form=dict(grant_type='password', username=EMERGENCY,
                                                      password=password), token=True)
            print('PASS  Discovery, theme assets, private route gate, password grant denied')
            google_sub = login(False)
            local_sub = login(True)
            assert local_sub != google_sub
            print('PASS  Mock callback and private login, bcrypt denials, PKCE and distinct signed identities')
            if matrix:
                homeserver(matrix)
        # Reboot Dex against the same SQLite file with a deliberately offline local IdP.
        c['connectors'] = [dict(id='google', name='Google', type='oidc', config=dict(
            issuer=origin + '/unavailable', clientID='offline', clientSecret='offline',
            redirectURI=issuer + '/callback'))]
        conf.write_text(yaml.safe_dump(c))
        with server(args, env, dexport):
            assert login(True, negatives=False) == local_sub
            print('PASS  Local recovery keeps its subject after restart with upstream discovery unavailable')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in {3,4}:
        raise SystemExit('Usage: python3 -I -B verify.py /path/to/bin/dex /path/to/bin/nginx [continuwuity]')
    os.umask(0o077)
    dex, nginx = [Path(p).resolve(strict=True) for p in sys.argv[1:3]]
    assert 'v2.45.1' in subprocess.check_output([dex, 'version'], env={}, text=True)
    binary = Path(sys.argv[3]).resolve(strict=True) if len(sys.argv) == 4 else None
    if binary:
        assert b'26.11.1' in subprocess.check_output([str(binary), '-V'], env={})
    with tempfile.TemporaryDirectory(prefix='.rehearsal-') as tmp:
        rehearse(Path(tmp), dex, nginx, binary)
