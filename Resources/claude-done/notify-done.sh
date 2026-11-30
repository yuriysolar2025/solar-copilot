#!/bin/bash
# notify-done.sh — уведомление «Claude закончил» для Solar Copilot.
# Stop-хук Claude Code: достаёт последний ответ из транскрипта и показывает плашку Копилота
# в правом верхнем углу. Если Копилот не запущен — обычное системное уведомление.

INPUT=$(cat)

# Разбираем stdin-JSON хука и достаём последнюю текстовую реплику ассистента.
TITLE_BODY=$(echo "$INPUT" | /usr/bin/python3 -c '
import sys, json, os, re

try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)

tp = d.get("transcript_path")
last_text = None
if tp and os.path.exists(tp):
    try:
        with open(tp) as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    e = json.loads(line)
                except Exception:
                    continue
                if e.get("type") != "assistant":
                    continue
                content = e.get("message", {}).get("content", [])
                if isinstance(content, list):
                    for b in content:
                        if isinstance(b, dict) and b.get("type") == "text":
                            t = b.get("text", "").strip()
                            if t:
                                last_text = t
                elif isinstance(content, str) and content.strip():
                    last_text = content.strip()
    except Exception:
        pass

if not last_text:
    last_text = "Задача завершена."

# Схлопываем переносы/пробелы и подрезаем под баннер.
# убрать разметку: **жирный**, `код`, заголовки #, ссылки [текст](адрес), подпись времени в конце
clean = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", last_text)
clean = re.sub(r"[*_`#>|]+", "", clean)
clean = re.sub(r"\d{2}:\d{2} • \d{2}\.\d{2}\.\d{4} • \S+\s*$", "", clean.strip())
body = re.sub(r"\s+", " ", clean).strip()
if len(body) > 240:
    body = body[:237].rstrip() + "..."

# Первая фраза в заголовок — для скан-читаемости.
m = re.match(r"(.{0,60}?[.!?…])\s", body)
title = (m.group(1) if m else body[:60]).strip()
rest = body[len(title):].strip()
if rest:
    body = rest

print(json.dumps({"title": title, "body": body}, ensure_ascii=False))
' 2>/dev/null)

[ -z "$TITLE_BODY" ] && exit 0

TITLE=$(echo "$TITLE_BODY" | /usr/bin/python3 -c 'import sys,json; print(json.load(sys.stdin)["title"])' 2>/dev/null)
BODY=$(echo "$TITLE_BODY" | /usr/bin/python3 -c 'import sys,json; print(json.load(sys.stdin)["body"])' 2>/dev/null)

[ -z "$BODY" ] && exit 0

# Приложение, из которого запущена сессия: по клику на плашку оно выйдет вперёд.
APP_ID="${__CFBundleIdentifier:-}"

# Копилот запущен → его собственная плашка. Ссылку отдаём прямо запущенному приложению (по его пути),
# чтобы не зависеть от того, как система запомнила, чья это ссылка.
for PAIR in "copilotmac:CopilotMac.app/Contents/MacOS/CopilotMac" "solarcopilot:SolarCopilot.app/Contents/MacOS/SolarCopilot"; do
    SCHEME="${PAIR%%:*}"; PATTERN="${PAIR#*:}"
    PID=$(/usr/bin/pgrep -f "$PATTERN" 2>/dev/null | head -1)
    [ -z "$PID" ] && continue
    EXE=$(/bin/ps -o comm= -p "$PID" 2>/dev/null)
    APP_PATH="${EXE%/Contents/MacOS/*}"
    URL=$(SCHEME="$SCHEME" TITLE="$TITLE" BODY="$BODY" APP="$APP_ID" /usr/bin/python3 -c 'import os,urllib.parse as u; print(os.environ["SCHEME"]+"://done?"+u.urlencode({"title":os.environ["TITLE"],"body":os.environ["BODY"],"app":os.environ["APP"]}, quote_via=u.quote))' 2>/dev/null)
    [ -z "$URL" ] && continue
    if [ -d "$APP_PATH" ] && /usr/bin/open -g -a "$APP_PATH" "$URL" >/dev/null 2>&1; then exit 0; fi
    if /usr/bin/open -g "$URL" >/dev/null 2>&1; then exit 0; fi
done

# Копилот не запущен → системное уведомление (terminal-notifier, если стоит; иначе osascript).
TN="$(command -v terminal-notifier 2>/dev/null)"
if [ -n "$TN" ]; then
    "$TN" -title "Claude закончил" -subtitle "$TITLE" -message "$BODY" -group claude-done ${APP_ID:+-activate "$APP_ID"} >/dev/null 2>&1
else
    /usr/bin/osascript -e "display notification \"${BODY//\"/\\\"}\" with title \"Claude закончил\" subtitle \"${TITLE//\"/\\\"}\"" >/dev/null 2>&1
fi

exit 0
