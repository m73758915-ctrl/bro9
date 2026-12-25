#!/usr/bin/env bash
# bro9 — independent coding agent runner (free-claude-code + Claude Code)
set -uo pipefail

echo "== bro9 start: $(date -u +%FT%TZ) =="
python3 --version
node --version
fcc-server --version || true

mkdir -p "$HOME/.fcc"
cat > "$HOME/.fcc/.env" <<ENV
OPENROUTER_API_KEY=${OPENROUTER_API_KEY:-}
GROQ_API_KEY=${GROQ_API_KEY:-}
NVIDIA_NIM_API_KEY=${NVIDIA_NIM_API_KEY:-}
MODEL=${BRO9_MODEL:-nvidia_nim/nvidia/nemotron-3.5-super-vl-120b-a12b}
HOST=127.0.0.1
PORT=8082
ENV

nohup fcc-server > /tmp/fcc-server.log 2>&1 &
for i in $(seq 1 90); do
  if curl -sf http://127.0.0.1:8082/v1/models > /tmp/models.json; then break; fi
  sleep 1
done
echo "== models =="
head -c 600 /tmp/models.json 2>/dev/null || echo "no models.json"
echo
echo "== server log tail =="
tail -20 /tmp/fcc-server.log 2>/dev/null || true

PROMPT="${BRO9_TASK:-}"
if [ -z "$PROMPT" ]; then
  PROMPT="$(cat TASK.md 2>/dev/null || echo 'No task set. Write a task into TASK.md or dispatch this workflow with the task input.')"
fi

echo "== task =="
printf '%s\n' "$PROMPT"

fcc-claude -p "$PROMPT" --dangerously-skip-permissions --output-format text 2>&1 | tee /tmp/bro9-out.txt
status=${PIPESTATUS[0]}
echo "== bro9 exit: $status =="
exit "$status"
