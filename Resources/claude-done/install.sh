#!/bin/bash
# Подключает события Claude Code к Solar Copilot: кладёт скрипт и прописывает хуки
# Stop (закончил), Notification (ждёт разрешения), SessionStart и UserPromptSubmit (звуки).
# Повторный запуск ничего не дублирует. Перед правкой settings.json делает копию.
set -e
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOKS_DIR="$HOME/.claude/hooks"
SETTINGS="$HOME/.claude/settings.json"
mkdir -p "$HOOKS_DIR"
cp "$SRC_DIR/notify-done.sh" "$HOOKS_DIR/notify-done.sh"
chmod +x "$HOOKS_DIR/notify-done.sh"
/usr/bin/python3 - "$SETTINGS" "$HOOKS_DIR/notify-done.sh" <<'PY'
import json, os, sys, shutil
settings, script = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(settings), exist_ok=True)
d = {}
if os.path.exists(settings):
    shutil.copy(settings, settings + ".bak.solar-copilot")
    try: d = json.load(open(settings))
    except Exception:
        print("Файл настроек Claude Code повреждён, ничего не менял."); sys.exit(2)
hooks = d.setdefault("hooks", {})
plan = [("Stop", "done", None), ("Notification", "ask", "permission_prompt"),
        ("SessionStart", "start", None), ("UserPromptSubmit", "prompt", None)]
added = 0
for event, kind, matcher in plan:
    groups = hooks.setdefault(event, [])
    cmds = [str(h.get("command", "")) for g in groups if isinstance(g, dict) for h in g.get("hooks", [])]
    have = any("notify-done.sh" in c and (c.rstrip().endswith(" " + kind) or (kind == "done" and c.rstrip().endswith("notify-done.sh"))) for c in cmds)
    if have:
        continue
    entry = {"hooks": [{"type": "command", "command": f"bash {script} {kind}", "timeout": 10}]}
    if matcher: entry["matcher"] = matcher
    groups.append(entry); added += 1
if added:
    json.dump(d, open(settings, "w"), ensure_ascii=False, indent=2)
    print(f"Подключено событий: {added}.")
else:
    print("Уже подключено.")
PY
