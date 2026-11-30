#!/bin/bash
# notify-done.sh <done|ask|start|prompt> — события Claude Code для Solar Copilot.
#   done   (хук Stop)             — Claude дописал ответ: плашка с началом ответа и названием сессии
#   ask    (хук Notification)     — Claude ждёт разрешения или выбора: плашка
#   start  (хук SessionStart)     — началась сессия: только звук, если вы положили свои звуки
#   prompt (хук UserPromptSubmit) — отправлен запрос: только звук, если вы положили свои звуки
# Клик по плашке открывает нужную сессию в приложении Claude. Если Копилот не запущен,
# для done и ask показывается обычное системное уведомление. Скрипт ничего не печатает.

KIND="${1:-done}"
INPUT=$(cat)
APP_ID="${__CFBundleIdentifier:-}"

URLQ=$(printf '%s' "$INPUT" | KIND="$KIND" APP="$APP_ID" /usr/bin/python3 -c '
import sys, json, os, re, glob, urllib.parse as u

kind = os.environ.get("KIND", "done")
try:
    d = json.loads(sys.stdin.read() or "{}")
except Exception:
    d = {}

title, body, link, session = "", "", "", ""

if kind == "done":
    tp = d.get("transcript_path")
    last = None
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
                            if isinstance(b, dict) and b.get("type") == "text" and b.get("text", "").strip():
                                last = b["text"].strip()
                    elif isinstance(content, str) and content.strip():
                        last = content.strip()
        except Exception:
            pass
    text = last or "Задача завершена."
    # убрать разметку: **жирный**, код, заголовки, ссылки [текст](адрес)
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"[*_`#>|]+", "", text)
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > 240:
        text = text[:237].rstrip() + "..."
    m = re.match(r"(.{0,60}?[.!?…])\s", text)
    title = (m.group(1) if m else text[:60]).strip()
    body = text[len(title):].strip() or text
elif kind == "ask":
    body = re.sub(r"\s+", " ", str(d.get("message") or "")).strip()[:240]

# Название сессии и ссылка на неё в приложении Claude (если сессия идёт в нём).
sid = d.get("session_id") or ""
if kind in ("done", "ask") and re.fullmatch(r"[0-9a-fA-F-]{20,}", sid):
    base = os.path.expanduser("~/Library/Application Support/Claude/claude-code-sessions")
    try:
        for path in glob.glob(os.path.join(base, "*", "*", "local_*.json")):
            try:
                raw = open(path, encoding="utf-8").read()
            except Exception:
                continue
            if sid not in raw:
                continue
            try:
                j = json.loads(raw)
            except Exception:
                continue
            if j.get("cliSessionId") == sid and str(j.get("sessionId", "")).startswith("local_"):
                session = str(j.get("title") or "")[:60]
                link = "claude://claude.ai/epitaxy/" + j["sessionId"]
                break
    except Exception:
        pass

print(u.urlencode({"kind": kind, "title": title, "body": body, "app": os.environ.get("APP", ""),
                   "link": link, "session": session}, quote_via=u.quote))
' 2>/dev/null)

[ -z "$URLQ" ] && exit 0

# Копилот запущен → отдаём событие прямо запущенному приложению (по его пути).
for PAIR in "copilotmac:CopilotMac.app/Contents/MacOS/CopilotMac" "solarcopilot:SolarCopilot.app/Contents/MacOS/SolarCopilot"; do
    SCHEME="${PAIR%%:*}"; PATTERN="${PAIR#*:}"
    PID=$(/usr/bin/pgrep -f "$PATTERN" 2>/dev/null | head -1)
    [ -z "$PID" ] && continue
    EXE=$(/bin/ps -o comm= -p "$PID" 2>/dev/null)
    APP_PATH="${EXE%/Contents/MacOS/*}"
    URL="$SCHEME://event?$URLQ"
    if [ -d "$APP_PATH" ] && /usr/bin/open -g -a "$APP_PATH" "$URL" >/dev/null 2>&1; then exit 0; fi
    if /usr/bin/open -g "$URL" >/dev/null 2>&1; then exit 0; fi
done

# Копилот не запущен → системное уведомление, только для done и ask.
case "$KIND" in done|ask) ;; *) exit 0 ;; esac
TITLE=$(printf '%s' "$URLQ" | /usr/bin/python3 -c 'import sys,urllib.parse as u; q=u.parse_qs(sys.stdin.read()); print((q.get("title") or [""])[0])' 2>/dev/null)
BODY=$(printf '%s' "$URLQ" | /usr/bin/python3 -c 'import sys,urllib.parse as u; q=u.parse_qs(sys.stdin.read()); print((q.get("body") or [""])[0])' 2>/dev/null)
HEAD="Claude закончил"; [ "$KIND" = "ask" ] && HEAD="Claude ждёт вас"
TN="$(command -v terminal-notifier 2>/dev/null)"
if [ -n "$TN" ]; then
    "$TN" -title "$HEAD" -subtitle "$TITLE" -message "${BODY:-$HEAD}" -group "claude-$KIND" ${APP_ID:+-activate "$APP_ID"} >/dev/null 2>&1
else
    /usr/bin/osascript -e "display notification \"${BODY//\"/\\\"}\" with title \"$HEAD\" subtitle \"${TITLE//\"/\\\"}\"" >/dev/null 2>&1
fi
exit 0
