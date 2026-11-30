#!/bin/bash
# Подключает уведомление «Claude закончил» к Claude Code: кладёт хук и прописывает его в Stop.
# Повторный запуск ничего не дублирует. Перед правкой settings.json делает копию.
set -e
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOKS_DIR="$HOME/.claude/hooks"
SETTINGS="$HOME/.claude/settings.json"
mkdir -p "$HOOKS_DIR"
cp "$SRC_DIR/notify-done.sh" "$HOOKS_DIR/notify-done.sh"
chmod +x "$HOOKS_DIR/notify-done.sh"
CMD="bash $HOOKS_DIR/notify-done.sh"
/usr/bin/python3 - "$SETTINGS" "$CMD" <<'PY'
import json, os, sys, shutil
settings, cmd = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(settings), exist_ok=True)
d = {}
if os.path.exists(settings):
    shutil.copy(settings, settings + ".bak.solar-copilot")
    try: d = json.load(open(settings))
    except Exception:
        print("Файл настроек Claude Code повреждён, ничего не менял."); sys.exit(2)
stop = d.setdefault("hooks", {}).setdefault("Stop", [])
if any("notify-done.sh" in str(h.get("command", "")) for g in stop if isinstance(g, dict) for h in g.get("hooks", [])):
    print("Уже подключено.")
else:
    stop.append({"hooks": [{"type": "command", "command": cmd}]})
    json.dump(d, open(settings, "w"), ensure_ascii=False, indent=2)
    print("Подключено.")
PY
