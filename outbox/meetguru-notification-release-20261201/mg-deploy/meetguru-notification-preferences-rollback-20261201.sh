#!/bin/bash
set -euo pipefail
umask 077
/usr/bin/python3 - <<'MG_NOTIFICATION_RELEASE'
MODE = 'rollback'
PAYLOAD = {}
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

BASE = Path('/var/lib/mg-deploy/meetguru-notification-release-20261201')
DOCKER = '/usr/bin/docker'
EDGE = 'supabase-edge-functions'
DB = 'supabase-db'
ORIGIN = 'https://app.meetgu.ru/sb'
NAMES = ('index.ts', 'club.mjs')
OLD = ('91d06ee193a2f9fd38d9d5fec6dac626e92af54fbe135655e3e67a002d3d1d11',
       '724d4deef6842aa5eeb96eb1323d734adf647c0cb0366e006428dfb642db5b51')
NEW = ('4d02682bb2b110092750de20dfce4ccbbfcd378c13224e0ecf7a356fd9c16292',
       'ec1d2922dfc5053b6eb9f42c4931ecb623d2439b01ac919c229475eef57636a3')
SQL_SHA = '7cf0c7f4c782909ece43eaf63d5f69cb3e59605cdaad6e17ab084f3037c59cfc'
TRIGGERS_SQL = """BEGIN READ ONLY;
SELECT json_build_object(
 'definition', md5(pg_get_functiondef('public.trg_push_web_club()'::regprocedure)),
 'triggers', (SELECT json_object_agg(tgname, json_build_array(tgenabled, md5(pg_get_triggerdef(t.oid))))
  FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND NOT t.tgisinternal
  AND (c.relname,tgname) IN (('club_chat','trg_push_web_club_message'),('club_posts','trg_push_web_club_post'),
  ('streams','trg_push_web_stream_ins'),('streams','trg_push_web_stream_upd'),
  ('stream_chat','trg_push_web_chat_ins'),('messages','trg_push_web_message_ins'))));
COMMIT;"""
TABLE_EXISTS = "SELECT to_regclass('public.push_notification_preferences') IS NOT NULL;"
TABLE_READY = """BEGIN READ ONLY;
SELECT relrowsecurity
 AND (SELECT array_agg(attname::text || ':' || atttypid::regtype::text ORDER BY attname)
      FROM pg_attribute WHERE attrelid=c.oid AND attnum>0 AND NOT attisdropped AND attnotnull)
     = ARRAY['category:text','enabled:boolean','user_id:uuid']
 AND (SELECT array_agg(policyname::text ORDER BY policyname) FROM pg_policies
      WHERE schemaname='public' AND tablename='push_notification_preferences')
     = ARRAY['push_notification_preferences_insert_own','push_notification_preferences_select_own','push_notification_preferences_update_own']
 AND has_table_privilege('service_role',c.oid,'SELECT')
FROM pg_class c WHERE c.oid='public.push_notification_preferences'::regclass;
COMMIT;"""
ENV = {'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LANG': 'C.UTF-8'}


class Stop(Exception):
    pass


def need(condition, reason):
    if not condition:
        raise Stop(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def run(label, *args, data=None, timeout=40):
    try:
        result = subprocess.run(args, input=data, capture_output=True, env=ENV, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise Stop(label + '_timeout') from None
    if result.returncode:
        match = re.search(rb'ERROR:\s+([A-Z0-9]{5}):', result.stderr)
        raise Stop(label + '_failed' + (':' + match[1].decode() if match else ''))
    return result.stdout


def inspect(name):
    containers = json.loads(run('inspect_' + name, DOCKER, 'inspect', name))
    need(len(containers) == 1 and containers[0]['Name'] == '/' + name, 'unexpected_container')
    return containers[0]


def sql(statement, *, migration=False):
    db = inspect(DB)
    need(db['State']['Running'], 'database_not_running')
    env = dict(row.split('=', 1) for row in db['Config']['Env'])
    data = statement.encode() if isinstance(statement, str) else statement
    return run('migration' if migration else 'sql', DOCKER, 'exec', '-i', '-e',
               'PGOPTIONS=-c lock_timeout=5s -c statement_timeout=120s', db['Id'],
               'psql', '-X', '--no-password', '-qAt', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=verbose',
               '-U', env.get('POSTGRES_USER', 'postgres'), '-d', env.get('POSTGRES_DB', 'postgres'),
               data=data, timeout=150 if migration else 40).decode().strip()


def secure_dir(path):
    need(path.is_absolute() and '..' not in path.parts, 'unsafe_directory_path')
    for parent in (path, *path.parents):
        info = parent.lstat()
        need(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
             'unsafe_directory')


def read(path):
    secure_dir(path.parent)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as file:
        info = os.fstat(file.fileno())
        need(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o7022,
             'unsafe_file')
        need(info.st_size < 262144, 'unexpected_file_size')
        return file.read(), [info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode)]


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(path, data, meta=None):
    secure_dir(path.parent)
    fd, filename = tempfile.mkstemp(prefix='.notification-release-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as file:
            if meta:
                os.fchown(file.fileno(), *meta[:2])
                os.fchmod(file.fileno(), meta[2])
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.replace(filename, path)
        sync_dir(path.parent)
    finally:
        Path(filename).unlink(missing_ok=True)


def snapshot():
    container = inspect(EDGE)
    mounts = [m for m in container['Mounts'] if m['Destination'].rstrip('/') == '/home/deno/functions']
    need(len(mounts) == 1 and mounts[0]['Type'] == 'bind', 'unexpected_functions_mount')
    target = Path(mounts[0]['Source']) / 'web-push-send'
    secure_dir(target)
    env = dict(row.split('=', 1) for row in container['Config']['Env'])
    need(env.get('PUSH_ENABLED', '').lower() == 'true' and env.get('PUSH_CLUB_ENABLED') == 'true'
         and env.get('PUSH_ALLOWLIST', '').strip(), 'push_configuration_not_active')
    need(all(env.get(k) for k in ('PUSH_SEND_KEY', 'SUPABASE_SERVICE_ROLE_KEY', 'VAPID_PRIVATE', 'VAPID_PUBLIC')),
         'push_configuration_incomplete')
    trigger_state = json.loads(sql(TRIGGERS_SQL))
    triggers = trigger_state['triggers'] or {}
    need(len(triggers) == 6 and all(triggers.get(name, [None])[0] == 'O' for name in
         ('trg_push_web_club_message', 'trg_push_web_club_post')), 'club_triggers_not_active')
    labels = container['Config'].get('Labels') or {}
    config = {'id': container['Id'], 'target': str(target),
              'env_sha256': sha(json.dumps(sorted(env.items())).encode()),
              'compose_files': labels.get('com.docker.compose.project.config_files'),
              'triggers': trigger_state}
    return config, env, target, container['State']['Running']


def read_pair(target):
    return tuple(read(target / name) for name in NAMES)


def pair_hashes(pair):
    return tuple(sha(data) for data, _ in pair)


def save_backup(config, pair):
    staging = Path(tempfile.mkdtemp(prefix='.notification-backup-', dir=BASE.parent))
    for name, (data, _) in zip(NAMES, pair):
        write(staging / name, data)
    receipt = {'config': config, 'metadata': [meta for _, meta in pair]}
    write(staging / 'state.json', json.dumps(receipt, sort_keys=True).encode())
    os.rename(staging, BASE)
    sync_dir(BASE.parent)


def load_backup(config):
    receipt = json.loads(read(BASE / 'state.json')[0])
    need(receipt['config'] == config, 'production_configuration_drift')
    pair = tuple((read(BASE / name)[0], meta) for name, meta in zip(NAMES, receipt['metadata']))
    need(pair_hashes(pair) == OLD, 'backup_sha_mismatch')
    return pair


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def request(path, headers, payload=None):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    body = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(ORIGIN + path, headers=headers, data=body)
    try:
        response = opener.open(req, timeout=6)
    except urllib.error.HTTPError as error:
        response = error
    except (OSError, urllib.error.URLError):
        return 503, None
    with response:
        raw = response.read(4096)
        try:
            return response.status, json.loads(raw)
        except ValueError:
            return response.status, None


def wait_status(check, accepted, retryable, label):
    for attempt in range(10):
        status, body = check()
        if status == accepted:
            return body
        if status not in retryable or attempt == 9:
            raise Stop(label + '_http_' + str(status))
        time.sleep(2)


def schema_ready(env):
    need(sql(TABLE_READY) == 't', 'migration_schema_mismatch')
    sql("NOTIFY pgrst, 'reload schema';")
    key = env['SUPABASE_SERVICE_ROLE_KEY']
    result = wait_status(lambda: request('/rest/v1/push_notification_preferences?select=user_id,category,enabled&limit=0',
                                         {'apikey': key, 'Authorization': 'Bearer ' + key}),
                         200, (400, 404, 502, 503, 504), 'postgrest_preferences')
    need(result == [], 'postgrest_preferences_unexpected_response')


def smoke(env):
    path = '/functions/v1/web-push-send'
    headers = {'Content-Type': 'application/json'}
    wait_status(lambda: request(path, headers, {}), 401, (502, 503, 504), 'edge_anon')
    headers['x-push-key'] = env['PUSH_SEND_KEY']
    for event, expected in (('direct_message', 'bad_message_id'), ('stream_start', 'bad_stream_id'),
                            ('chat_message', 'bad_stream_id'), ('club_message', 'bad_club_event_id'),
                            ('club_post', 'bad_club_event_id')):
        status, body = request(path, headers, {'event': event})
        need(status == 400 and isinstance(body, dict) and body.get('error') == expected,
             'unexpected_validation_' + event)


def replace_pair(config, target, pair, expected, allowed_hashes):
    current, _, current_target, running = snapshot()
    need(current == config and current_target == target, 'production_configuration_drift')
    need(all(actual in allowed for actual, allowed in zip(pair_hashes(read_pair(target)), allowed_hashes)),
         'unexpected_live_sha')
    if running:
        run('edge_stop', DOCKER, 'stop', '-t', '10', config['id'], timeout=30)
    stopped = inspect(EDGE)
    need(stopped['Id'] == config['id'] and not stopped['State']['Running'], 'edge_did_not_stop')
    for name, (data, meta) in zip(NAMES, pair):
        write(target / name, data, meta)
    need(pair_hashes(read_pair(target)) == expected, 'edge_write_sha_mismatch')
    run('edge_start', DOCKER, 'start', config['id'], timeout=35)
    after, env, _, running = snapshot()
    need(running and after == config, 'edge_configuration_changed')
    smoke(env)


def restore(config, target, backup, hashes, env, running):
    known = tuple({old, new} for old, new in zip(OLD, NEW))
    need(all(actual in allowed for actual, allowed in zip(hashes, known)), 'unexpected_live_sha')
    if hashes == OLD and running:
        smoke(env)
    else:
        replace_pair(config, target, backup, OLD, known)


def install():
    blobs = tuple(base64.b64decode(PAYLOAD[name], validate=True) for name in NAMES)
    migration = base64.b64decode(PAYLOAD['migration'], validate=True)
    need(tuple(map(sha, blobs)) == NEW and sha(migration) == SQL_SHA, 'embedded_payload_sha_mismatch')
    config, env, target, running = snapshot()
    live = read_pair(target)
    hashes = pair_hashes(live)
    need(running and hashes in (OLD, NEW), 'unexpected_live_sha_or_edge_stopped_use_rollback_if_interrupted')
    exists = sql(TABLE_EXISTS)
    need(exists in ('t', 'f'), 'unexpected_migration_status')
    if not BASE.exists():
        need(hashes == OLD and exists == 'f', 'unexpected_baseline_or_preexisting_migration')
        save_backup(config, live)
    backup = load_backup(config)
    intent = BASE / 'migration.started'
    if exists == 't':
        need(intent.exists() and read(intent)[0] == SQL_SHA.encode(), 'untracked_migration')
    elif hashes == OLD:
        if intent.exists():
            need(read(intent)[0] == SQL_SHA.encode(), 'unexpected_migration_journal')
        else:
            write(intent, SQL_SHA.encode())
        sql(migration, migration=True)
    else:
        raise Stop('installed_edge_requires_migration')
    schema_ready(env)
    if hashes == NEW:
        smoke(env)
        print('ALREADY_INSTALLED')
        return
    pair = tuple((data, metadata) for data, (_, metadata) in zip(blobs, backup))
    try:
        replace_pair(config, target, pair, NEW, tuple({old} for old in OLD))
    except (Exception, KeyboardInterrupt) as error:
        try:
            current, current_env, current_target, running = snapshot()
            need(current == config and current_target == target, 'production_configuration_drift')
            restore(config, target, backup, pair_hashes(read_pair(target)), current_env, running)
        except (Exception, KeyboardInterrupt) as rollback_error:
            print('INSTALL_FAILURE=' + (str(error) if isinstance(error, Stop) else type(error).__name__))
            raise Stop('auto_rollback_failed:' + (str(rollback_error) if isinstance(rollback_error, Stop)
                                                  else type(rollback_error).__name__)) from None
        raise Stop('edge_restored_table_retained:' + (str(error) if isinstance(error, Stop)
                                                     else type(error).__name__)) from None
    print('INSTALLED BACKUP=' + str(BASE))


def rollback():
    config, env, target, running = snapshot()
    need(BASE.exists(), 'no_installation_backup')
    backup = load_backup(config)
    restore(config, target, backup, pair_hashes(read_pair(target)), env, running)
    print('ROLLED_BACK EDGE_RESTORED TABLE_RETAINED')


def main():
    need(os.geteuid() == 0 and os.environ.get('MG_CONFIRM') == 'yes', 'run_through_approved_mg_deploy')
    secure_dir(BASE.parent)
    lock = BASE.with_suffix('.lock')
    fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    with os.fdopen(fd, 'r+b') as handle:
        info = os.fstat(handle.fileno())
        need(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o077, 'unsafe_lock')
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Stop('release_already_running') from None
        {'install': install, 'rollback': rollback}[MODE]()


if __name__ == '__main__':
    try:
        main()
    except Stop as error:
        print('STOP=' + str(error))
        raise SystemExit(1) from None
    except (Exception, KeyboardInterrupt) as error:
        print('STOP=local_error_' + type(error).__name__)
        raise SystemExit(1) from None

MG_NOTIFICATION_RELEASE
