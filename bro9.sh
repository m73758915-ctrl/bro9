#!/usr/bin/env bash
# bro9 — independent coding agent (free-claude-code + Claude Code) with a task queue.
set -uo pipefail
LOG=run.log
exec > >(tee -a "$LOG") 2>&1

echo "== bro9 start $(date -u +%FT%TZ) =="
python3 --version || true
node --version || true
fcc-server --version || true

mkdir -p "$HOME/.fcc"
cat > "$HOME/.fcc/.env" <<ENV
OPENROUTER_API_KEY=${OPENROUTER_API_KEY:-}
GROQ_API_KEY=${GROQ_API_KEY:-}
MODEL=${BRO9_MODEL:-groq/llama-3.3-70b-versatile}
MODEL_OPUS=${BRO9_MODEL:-groq/llama-3.3-70b-versatile}
MODEL_SONNET=${BRO9_MODEL:-groq/llama-3.3-70b-versatile}
MODEL_HAIKU=${BRO9_MODEL:-groq/llama-3.3-70b-versatile}
MODEL_FABLE=${BRO9_MODEL:-groq/llama-3.3-70b-versatile}
HOST=127.0.0.1
PORT=8082
ENV

echo "== keys check =="
kc() { echo "$1: HTTP $(curl -s -o /tmp/kc.json -w '%{http_code}' -m 30 "$2" -H "Authorization: Bearer $3")"; head -c 120 /tmp/kc.json; echo; }
[ -n "${OPENROUTER_API_KEY:-}" ] && kc openrouter https://openrouter.ai/api/v1/key "$OPENROUTER_API_KEY"
[ -n "${GROQ_API_KEY:-}" ] && kc groq https://api.groq.com/openai/v1/models "$GROQ_API_KEY"
if [ -n "${GEMINI_API_KEY:-}" ]; then
  echo "gemini: HTTP $(curl -s -o /tmp/kg.json -w '%{http_code}' -m 30 "https://generativelanguage.googleapis.com/v1beta/models?key=${GEMINI_API_KEY}")"; head -c 120 /tmp/kg.json; echo
fi

nohup fcc-server > /tmp/fcc-server.log 2>&1 &
for i in $(seq 1 60); do
  curl -sf http://127.0.0.1:8082/v1/models >/dev/null && break
  sleep 1
done
echo "-- server log --"
tail -15 /tmp/fcc-server.log 2>/dev/null || true

QUEUE=tasks/queue.md
TASK="${BRO9_TASK:-}"
FROM_QUEUE=0
if [ -z "$TASK" ] && [ -f "$QUEUE" ]; then
  TASK=$(grep -m1 -E '^- \[ \] ' "$QUEUE" | sed -E 's/^- \[ \] //')
  if [ -n "$TASK" ]; then FROM_QUEUE=1; fi
fi
echo "== task: ${TASK:-<none>} (from_queue=$FROM_QUEUE) =="

if [ -z "$TASK" ]; then
  echo "queue is empty, nothing to do"
  git config user.name bro9
  git config user.email bro9@users.noreply.github.com
  git add -A || true
  git commit -m "bro9: run log (queue empty)" || echo "nothing to commit"
  git push || echo "push failed"
  sleep 1
  exit 0
fi

echo "== model ids =="
curl -s http://127.0.0.1:8082/v1/models | python3 -c "import json,sys;d=json.load(sys.stdin);print('\n'.join(m['id'] for m in d['data']))" | tee /tmp/ids.txt
CLAUDE_MODEL=$(grep '^claude-' /tmp/ids.txt | head -1)
echo "picked claude model: ${CLAUDE_MODEL:-NONE}"
fcc-claude ${CLAUDE_MODEL:+--model "$CLAUDE_MODEL"} -p "$TASK" --dangerously-skip-permissions --output-format text
status=$?
echo "== agent exit: $status =="

if [ "$FROM_QUEUE" = "1" ] && [ "$status" = "0" ]; then
  python3 - "$TASK" <<'PY'
import pathlib, sys
task = sys.argv[1]
p = pathlib.Path('tasks/queue.md')
if p.exists():
    lines = p.read_text().splitlines()
    for i, l in enumerate(lines):
        if l.strip() == f'- [ ] {task}'.strip():
            lines[i] = f'- [x] {task}'
            break
    p.write_text('\n'.join(lines) + '\n')
PY
fi

git config user.name bro9
git config user.email bro9@users.noreply.github.com
git add -A || true
git commit -m "bro9: ${TASK:0:60}" || echo "nothing to commit"
git push || echo "push failed"
sleep 1
exit "$status"
