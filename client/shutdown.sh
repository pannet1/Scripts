#!/usr/bin/env bash
set -euo pipefail

NO_POWEROFF="${NO_POWEROFF:-0}"
if [ "${1:-}" = "--no-poweroff" ] || [ "${1:-}" = "--dry-run" ]; then
    NO_POWEROFF=1
fi

# System upgrade (unattended)
if [ "$NO_POWEROFF" -eq 0 ]; then
    topgrade -y --no-ask-retry --no-tmux || true
fi

# Sync tasks.json from sales.db (generated strictly within fastapi-apps/ dir)
python3 - <<'PY'
import json
import os
import re
import sqlite3
import subprocess
import sys
from datetime import datetime, timedelta, timezone

offset_str = os.environ.get('ALERT_TZ_OFFSET', '+5:30').strip()
tz_match = re.match(r'^([+-]?)(\d{1,2}):(\d{2})$', offset_str)
if tz_match:
    sign = -1 if tz_match.group(1) == '-' else 1
    alert_tz = timezone(sign * timedelta(hours=int(tz_match.group(2)), minutes=int(tz_match.group(3))))
else:
    alert_tz = timezone(timedelta(hours=5, minutes=30))

TIME_RE = re.compile(r'^(\d{1,2}):(\d{2})(?::(\d{2}))?$')

db_candidates = [
    os.path.expanduser('~/programs/github.com/pannet1/fastapi-apps/apps/breadwinner/data/sales.db'),
    os.path.expanduser('~/programs/github.com/pannet1/fastapi-apps/apps/sales-marketing/data/sales.db'),
    os.path.expanduser('~/programs/github.com/pannet1/breadwinner/data/sales.db'),
    os.path.expanduser('~/programs/github.com/pannet1/sales-marketing/data/sales.db')
]
db_path = next((p for p in db_candidates if os.path.isfile(p)), None)
if not db_path:
    sys.stderr.write('Error: sales.db not found in any candidate path.\n')
    sys.exit(1)

try:
    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    c = conn.cursor()
    c.execute("SELECT id, task, action, time, status FROM active_actions WHERE LOWER(TRIM(COALESCE(status, ''))) != 'done' ORDER BY time, id")
    rows = c.fetchall()
    conn.close()
except Exception as e:
    sys.stderr.write(f'Error: db query failed ({e})\n')
    sys.exit(1)

fastapi_apps_dir = os.path.expanduser('~/programs/github.com/pannet1/fastapi-apps')
target_paths = [
    os.path.join(fastapi_apps_dir, 'data', 'tasks.json'),
    os.path.join(fastapi_apps_dir, 'tasks.json')
]
state_path = os.path.join(fastapi_apps_dir, 'data', '.task_sync_state.json')


def parse_scheduled(value, base_date):
    value = (value or '').strip()
    if not value:
        return None
    m = TIME_RE.match(value)
    if m:
        h, mn, s = int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)
        if h > 23 or mn > 59 or s > 59:
            return None
        dt = datetime(base_date.year, base_date.month, base_date.day, h, mn, s, tzinfo=alert_tz)
        return dt, dt.strftime('%Y-%m-%d %H:%M:%S' if s else '%Y-%m-%d %H:%M')
    try:
        dt = datetime.fromisoformat(value.replace('Z', '+00:00'))
    except ValueError:
        return None
    dt = dt.replace(tzinfo=alert_tz) if dt.tzinfo is None else dt.astimezone(alert_tz)
    return dt, dt.strftime('%Y-%m-%d %H:%M:%S' if dt.second else '%Y-%m-%d %H:%M')


def load_json(path, default):
    if not os.path.isfile(path):
        return default
    try:
        with open(path, 'r', encoding='utf-8') as f:
            return json.load(f)
    except Exception:
        return default


def fetch_remote_keys():
    try:
        res = subprocess.run(
            [
                'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5',
                'carrierc@srv1',
                'if [ -f ./ecomsense.in/data/tasks.json ]; then cat ./ecomsense.in/data/tasks.json; else echo "[]"; fi'
            ],
            capture_output=True, text=True, timeout=10
        )
        if res.returncode != 0:
            return False, set()
        raw = json.loads(res.stdout or '[]')
        if not isinstance(raw, list):
            return False, set()
        keys = set()
        for item in raw:
            if isinstance(item, dict):
                t = str(item.get('task') or '').strip()
                tm = str(item.get('time') or item.get('start_time') or '').strip()
                if t and tm:
                    keys.add(f'{t}|{tm}')
        return True, keys
    except Exception:
        return False, set()


now = datetime.now(alert_tz)
remote_ok, remote_keys = fetch_remote_keys()

state = load_json(state_path, {})
exported = state.get('exported') if isinstance(state, dict) else None
if not isinstance(exported, dict):
    exported = {}

local_existing = load_json(target_paths[0], [])
local_by_task = {}
if isinstance(local_existing, list):
    for item in local_existing:
        if isinstance(item, dict):
            lt = str(item.get('task') or '').strip()
            la = str(item.get('action') or '').strip()
            ltm = str(item.get('time') or item.get('start_time') or '').strip()
            if lt and ltm:
                local_by_task[(lt, la)] = ltm

# Reconcile previously exported tasks: once popped by srv1 or past due, keep them popped permanently
for entry in exported.values():
    if not isinstance(entry, dict) or entry.get('processed'):
        continue
    parsed = parse_scheduled(entry.get('scheduled_time', ''), now.date())
    if (remote_ok and entry.get('key', '') not in remote_keys) or parsed is None or parsed[0] <= now:
        entry['processed'] = True

active_ids = set()
scheduled = []
seen = set()

for r in rows:
    row_id = str(r['id'])
    t = str(r['task'] or '').strip()
    action = str(r['action'] or '').strip()
    raw_time = str(r['time'] or '').strip()
    if not t or not raw_time:
        continue
    active_ids.add(row_id)

    sig = f'{t}\x00{action}\x00{raw_time}'
    prev = exported.get(row_id)

    if isinstance(prev, dict) and prev.get('sig') == sig:
        if prev.get('processed'):
            continue
        parsed = parse_scheduled(prev.get('scheduled_time', ''), now.date())
        if parsed is None or parsed[0] <= now:
            prev['processed'] = True
            continue
        due_dt, out_time = parsed
    else:
        seeded_time = local_by_task.get((t, action)) if prev is None else None
        if seeded_time:
            s_parsed = parse_scheduled(seeded_time, now.date())
            if s_parsed is not None and ((remote_ok and f'{t}|{seeded_time}' not in remote_keys) or s_parsed[0] <= now):
                exported[row_id] = {
                    'sig': sig,
                    'scheduled_time': s_parsed[1],
                    'key': f'{t}|{s_parsed[1]}',
                    'processed': True
                }
                continue

        parsed = parse_scheduled(raw_time, now.date())
        if parsed is None:
            sys.stderr.write(f'Notice: skipping invalid time {raw_time!r} for task {t!r}\n')
            continue
        due_dt, out_time = parsed
        if due_dt <= now:
            # Never roll past slots to tomorrow; mark processed so it cannot repeat next day
            exported[row_id] = {
                'sig': sig,
                'scheduled_time': out_time,
                'key': f'{t}|{out_time}',
                'processed': True
            }
            continue
        exported[row_id] = {
            'sig': sig,
            'scheduled_time': out_time,
            'key': f'{t}|{out_time}',
            'processed': False
        }

    key = (t, out_time)
    if key in seen:
        continue
    seen.add(key)
    scheduled.append((due_dt, {
        'task': t,
        'action': action,
        'time': out_time
    }))

exported = {k: v for k, v in exported.items() if k in active_ids}
scheduled.sort(key=lambda item: item[0])
actions = [item[1] for item in scheduled]

# Export tasks.json and sync state strictly within fastapi-apps/
for p in target_paths:
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, 'w', encoding='utf-8') as f:
        json.dump(actions, f, indent=2, ensure_ascii=False)
        f.write('\n')

os.makedirs(os.path.dirname(state_path), exist_ok=True)
with open(state_path, 'w', encoding='utf-8') as f:
    json.dump({'exported': exported}, f, indent=2, ensure_ascii=False)
    f.write('\n')

print(f'Successfully synced {len(actions)} tasks to {target_paths[0]}')
PY

TASKS_FILE="$HOME/programs/github.com/pannet1/fastapi-apps/data/tasks.json"
if [ ! -f "$TASKS_FILE" ]; then
    TASKS_FILE="$HOME/programs/github.com/pannet1/fastapi-apps/tasks.json"
fi

# Push tasks to remote server
if [ -f "$TASKS_FILE" ]; then
    echo "Pushing tasks to remote server (srv1)..."
    scp "$TASKS_FILE" carrierc@srv1:./ecomsense.in/data/tasks.json
    echo "Tasks successfully pushed to srv1:./ecomsense.in/data/tasks.json."
else
    echo "Error: $TASKS_FILE not found." >&2
    exit 1
fi

# Poweroff (unconditional unless running in --no-poweroff / --dry-run)
if [ "$NO_POWEROFF" -eq 0 ]; then
    echo "Powering off system..."
    systemctl poweroff
else
    echo "Dry run complete (poweroff skipped)."
fi
