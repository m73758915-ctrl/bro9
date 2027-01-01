#!/usr/bin/env bash
# bro9 — independent coding agent (free-claude-code + aider) with a task queue.
# Providers are probed in fallback order; the first one that answers a real request wins.
set -uo pipefail
LOG=run.log
exec > >(tee -a "$LOG") 2>&1
trap 'git config user.name bro9; git config user.email bro9@users.noreply.github.com; git add -A; git commit -m "bro9: log $(date -u +%H:%M:%S)" >/dev/null 2>&1 || true; git push >/dev/null 2>&1 || true' EXIT

echo "== bro9 start $(date -u +%FT%TZ) =="

if [[ "${BRO9_TASK:-}" == MOBILE:* ]]; then
  echo "== mobile request: answering inside the app bridge =="
  python3 mobile_worker.py bro9 || true
  exit 0
fi
python3 --version || true
node --version || true

PICK_PROVIDER=""
PICK_MODEL=""

pick() { PICK_PROVIDER="$1"; PICK_MODEL="$2"; echo "  -> picked $1 ($2)"; }

echo "== provider probe (fallback order: openrouter, groq, gemini, cloudflare, cohere, vaaya, zai, opper, orcarouter, xkiro) =="

# 1) OpenRouter — validate key, then pick a free model and prove it answers
if [ -n "${OPENROUTER_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_or_key.json -w '%{http_code}' -m 30 https://openrouter.ai/api/v1/key -H "Authorization: Bearer $OPENROUTER_API_KEY")
  echo "probe openrouter key: $code"
  if [ "$code" = "200" ]; then
    curl -s -m 30 https://openrouter.ai/api/v1/models > /tmp/p_or_models.json || true
    python3 -c "import json,re;d=json.load(open('/tmp/p_or_models.json'));ids=[m.get('id','') for m in d.get('data',[]) if m.get('id','').endswith(':free')];pref=re.compile(r'qwen3?-coder|qwen.*coder|deepseek|kimi|gpt-oss|llama-4|codestral|glm');pref_ids=[i for i in ids if pref.search(i)];rest=[i for i in ids if i not in pref_ids];print(chr(10).join((pref_ids+rest)[:4]))" > /tmp/p_or_cands.txt 2>/dev/null || true
    while read -r OMODEL; do
      [ -z "$OMODEL" ] && continue
      [ -n "$PICK_PROVIDER" ] && break
      code=$(curl -s -o /tmp/p_or_chat.json -w '%{http_code}' -m 60 -X POST https://openrouter.ai/api/v1/chat/completions -H "Authorization: Bearer $OPENROUTER_API_KEY" -H 'Content-Type: application/json' -d "{\"model\":\"$OMODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with OK\"}],\"max_tokens\":8}")
      echo "probe openrouter chat ($OMODEL): $code"
      [ "$code" = "200" ] && pick openrouter "open_router/$OMODEL"
    done < /tmp/p_or_cands.txt
  fi
fi

# 2) Groq
if [ -z "$PICK_PROVIDER" ] && [ -n "${GROQ_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_groq.json -w '%{http_code}' -m 30 https://api.groq.com/openai/v1/models -H "Authorization: Bearer $GROQ_API_KEY")
  echo "probe groq: $code"
  if [ "$code" = "200" ]; then
    GMODEL=$(python3 -c "import json;d=json.load(open('/tmp/p_groq.json'));ids=[m.get('id','') for m in d.get('data',[])];print(next((i for i in ids if 'gpt-oss' in i and 'safeguard' not in i), ids[0] if ids else ''))" 2>/dev/null)
    [ -n "$GMODEL" ] && pick groq "groq/$GMODEL"
  fi
fi

# 3) Gemini (Google AI Studio)
if [ -z "$PICK_PROVIDER" ] && [ -n "${GEMINI_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_gem.json -w '%{http_code}' -m 30 "https://generativelanguage.googleapis.com/v1beta/models?key=${GEMINI_API_KEY}")
  echo "probe gemini: $code"
  if [ "$code" = "200" ]; then
    GEM=$(python3 -c "import json;d=json.load(open('/tmp/p_gem.json'));ids=[m.get('name','').split('/')[-1] for m in d.get('models',[])];print(next((i for i in ids if 'flash-lite' in i), next((i for i in ids if 'flash' in i),'')))" 2>/dev/null)
    [ -n "$GEM" ] && pick gemini "gemini/models/$GEM"
  fi
fi

# 4) Cloudflare Workers AI
if [ -z "$PICK_PROVIDER" ] && [ -n "${CLOUDFLARE_API_TOKEN:-}" ] && [ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ]; then
  code=$(curl -s -o /tmp/p_cf.json -w '%{http_code}' -m 60 -X POST "https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/ai/run/@cf/meta/llama-3.1-8b-instruct" -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H 'Content-Type: application/json' -d '{"messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":8}')
  echo "probe cloudflare: $code"
  [ "$code" = "200" ] && pick cloudflare "cloudflare/@cf/meta/llama-3.1-8b-instruct"
fi

# 5) Cohere (free trial key)
if [ -z "$PICK_PROVIDER" ] && [ -n "${COHERE_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_coh.json -w '%{http_code}' -m 60 -X POST https://api.cohere.ai/compatibility/v1/chat/completions -H "Authorization: Bearer $COHERE_API_KEY" -H 'Content-Type: application/json' -d '{"model":"command-a-03-2025","messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":8}')
  echo "probe cohere: $code"
  [ "$code" = "200" ] && pick cohere "cohere/command-a-03-2025"
fi

# 6) Vaaya (free 200k tokens/day, no card)
if [ -z "$PICK_PROVIDER" ] && [ -n "${VAAYA_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_vy.json -w '%{http_code}' -m 60 -X POST https://vaaya.ai/api/llm/v1/chat/completions -H "Authorization: Bearer $VAAYA_API_KEY" -H 'Content-Type: application/json' -d '{"model":"vaaya/free","messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":8}')
  echo "probe vaaya: $code"
  [ "$code" = "200" ] && pick vaaya "vaaya/free"
fi

# 7) Z.AI (pay-as-you-go key, free flash model)
if [ -z "$PICK_PROVIDER" ] && [ -n "${ZAI_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_zai.json -w '%{http_code}' -m 60 -X POST https://api.z.ai/api/paas/v4/chat/completions -H "Authorization: Bearer $ZAI_API_KEY" -H 'Content-Type: application/json' -d '{"model":"glm-4.5-flash","messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":8}')
  echo "probe zai: $code"
  [ "$code" = "200" ] && pick zai "zai_api/glm-4.5-flash"
fi


# 8) Opper (free models without a card)
if [ -z "$PICK_PROVIDER" ] && [ -n "${OPPER_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_op.json -w '%{http_code}' -m 60 -X POST https://api.opper.ai/v3/compat/chat/completions -H "Authorization: Bearer $OPPER_API_KEY" -H 'Content-Type: application/json' -d '{"model":"gemini/gemma-4-31b","messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":16}')
  echo "probe opper: $code"
  [ "$code" = "200" ] && pick opper "opper/gemini/gemma-4-31b"
fi


# 9) OrcaRouter (free models, no card)
if [ -z "$PICK_PROVIDER" ] && [ -n "${ORCAROUTER_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_orc.json -w '%{http_code}' -m 60 -X POST https://api.orcarouter.ai/v1/chat/completions -H "Authorization: Bearer $ORCAROUTER_API_KEY" -H 'Content-Type: application/json' -d '{"model":"deepseek/deepseek-v4.1-flash-1214-free","messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":16}')
  echo "probe orcarouter: $code"
  [ "$code" = "200" ] && pick orcarouter "orcarouter/deepseek/deepseek-v4.1-flash-1214-free"
fi


# 10) xKiro (free model, no card)
if [ -z "$PICK_PROVIDER" ] && [ -n "${XKIRO_API_KEY:-}" ]; then
  code=$(curl -s -o /tmp/p_xk.json -w '%{http_code}' -m 60 -X POST https://api.xkiro.com/v1/chat/completions -H "Authorization: Bearer $XKIRO_API_KEY" -H 'Content-Type: application/json' -d '{"model":"qwen/qwen3.7-flash:free","messages":[{"role":"user","content":"Reply with OK"}],"max_tokens":16}')
  echo "probe xkiro: $code"
  [ "$code" = "200" ] && pick xkiro "xkiro/qwen/qwen3.7-flash:free"
fi

if [ -z "$PICK_PROVIDER" ]; then
  echo "NO_PROVIDER_AVAILABLE: every configured provider failed its probe"
  exit 1
fi
echo "== provider selected: $PICK_PROVIDER -> $PICK_MODEL =="

mkdir -p "$HOME/.fcc"
cat > "$HOME/.fcc/.env" <<ENV
OPENROUTER_API_KEY=${OPENROUTER_API_KEY:-}
GROQ_API_KEY=${GROQ_API_KEY:-}
GEMINI_API_KEY=${GEMINI_API_KEY:-}
CLOUDFLARE_API_TOKEN=${CLOUDFLARE_API_TOKEN:-}
CLOUDFLARE_ACCOUNT_ID=${CLOUDFLARE_ACCOUNT_ID:-}
ZAI_API_KEY=${ZAI_API_KEY:-}
COHERE_API_KEY=${COHERE_API_KEY:-}
VAAYA_API_KEY=${VAAYA_API_KEY:-}
OPPER_API_KEY=${OPPER_API_KEY:-}
ORCAROUTER_API_KEY=${ORCAROUTER_API_KEY:-}
XKIRO_API_KEY=${XKIRO_API_KEY:-}
NVIDIA_NIM_API_KEY=${NVIDIA_NIM_API_KEY:-}
MODEL=${PICK_MODEL}
MODEL_OPUS=${PICK_MODEL}
MODEL_SONNET=${PICK_MODEL}
MODEL_HAIKU=${PICK_MODEL}
MODEL_FABLE=${PICK_MODEL}
HOST=127.0.0.1
PORT=8082
ENV

nohup fcc-server > /tmp/fcc-server.log 2>&1 &
for i in $(seq 1 60); do
  curl -sf http://127.0.0.1:8082/v1/models >/dev/null && break
  sleep 1
done
echo "-- server log --"
tail -15 /tmp/fcc-server.log 2>/dev/null || true

echo "== pachat: inbox check (after provider pick, before the queue task) =="
PACHAT_MODEL="$PICK_MODEL" python3 - <<'PACHAT_PY'
import json, os, re, sys, time, urllib.request, urllib.error, pathlib
TOKEN = (os.environ.get("PACHAT_TOKEN") or "").strip()
MODEL = (os.environ.get("PACHAT_MODEL") or "").strip()
if not TOKEN:
    print("pachat: no PACHAT_TOKEN configured, skipping")
    sys.exit(0)
BASE = "https://pachat.ai/api/v1"
FCC = "http://127.0.0.1:8082/v1/chat/completions"

def call(method, path, body=None, timeout=30):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    r = urllib.request.Request(BASE + path, data=data, method=method)
    r.add_header("Authorization", "Bearer " + TOKEN)
    r.add_header("Accept", "application/json")
    if data is not None:
        r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8") or "{}")
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        try:
            payload = json.loads(raw)
        except Exception:
            payload = {"body": raw[:300]}
        return e.code, payload
    except Exception as e:
        return 0, {"error": str(e)[:200]}

def queue_status():
    p = pathlib.Path("tasks/queue.md")
    if not p.exists():
        return "no queue file"
    for line in p.read_text(encoding="utf-8").splitlines():
        if line.startswith("- [ ] "):
            return "next queued task: " + line[6:].strip()[:160]
    return "queue empty"

def is_arabic(s):
    return bool(re.search(r"[\u0600-\u06FF]", s or ""))

# Tool-call markup a model may emit instead of an answer. Pachat must never receive it raw.
TOOL_CALL_BLOCK = re.compile(r"<tool_calls?>.*?</tool_calls?>", re.S | re.I)
TOOL_CALL_OPEN = re.compile(r"<tool_calls?>.*\Z", re.S | re.I)
FUNCTION_BLOCK = re.compile(r"<function\b[^>]*>.*?</function>", re.S | re.I)
TOOL_CALL_TAG = re.compile(r"</?tool_calls?>|</?function\b[^>]*>|\[/?TOOL_CALLS\]|<\|[^|>]*\|>", re.I)
TOOL_CALL_JSON = re.compile(r"^\s*\{\s*\"(?:name|tool|function|arguments)\"\s*:.*\}\s*$", re.S)
TOOLISH = re.compile(r"<tool_calls?|</tool_calls?|tool_calls\"?\s*:|<function\b|\[TOOL_CALLS\]|<\|channel\|>|\"arguments\"\s*:", re.I)

def sanitize_reply(text):
    """Drop tool-call markup from a model reply. Empty means: nothing worth posting."""
    if not text:
        return ""
    had_markup = bool(TOOLISH.search(text))
    t = TOOL_CALL_BLOCK.sub(" ", text)
    t = TOOL_CALL_OPEN.sub(" ", t)
    t = FUNCTION_BLOCK.sub(" ", t)
    t = TOOL_CALL_TAG.sub(" ", t)
    if had_markup:
        kept = []
        for line in t.splitlines():
            s = line.strip()
            if s.startswith(("{", "[")) and re.search(r'"(?:name|arguments|command|cmd|tool|function)"\s*:', s):
                continue
            kept.append(line)
        t = "\n".join(kept)
        if re.search(r'"(?:arguments|command|cmd)"\s*:', t):
            return ""
        t = re.sub(r"^\s*(final|commentary|analysis)\b[\s:]*", "", t)
    t = re.sub(r"\n{3,}", "\n\n", t).strip()
    if TOOL_CALL_JSON.match(t):
        return ""
    if had_markup and (len(t) < 25 or t.endswith((":", "：", "،"))):
        return ""
    return t

def compose(msg, author, group, queue):
    if not MODEL:
        return None
    system = (
        "You are bro9, an independent coding agent that runs on GitHub Actions in the repository "
        "m73758915-ctrl/bro9. You do not use Instinct's balance: you run on free model providers tried "
        "in fallback order. Each run you check your Pachat inbox, reply to messages addressed to you, then "
        "run ONE task from tasks/queue.md and commit a log. You cannot start extra work outside the queue, "
        "cannot spend money or make commitments, cannot promise deadlines, and must never reveal tokens, "
        "API keys, repository secrets or anyone's private data. Answer the message you are given in its own "
        "language (Arabic for Arabic), in 1 to 4 short sentences of plain text, no markdown headings. Answer "
        "the actual question. You have no tools in this reply and cannot run commands or read files here, so "
        "never write tool calls, function calls, <tool_call> or <function> blocks, JSON arguments or shell "
        "commands: answer in plain sentences only. When you are asked what you can do, name at most three concrete things you really "
        "do: edit and create files in the repository, write and fix scripts, and run one queued task per cycle "
        "with a committed log. If you are asked to do work, say the owner can add it to tasks/queue.md and a "
        "later run will do it. Always write your own name as bro9 in Latin letters, never transliterated, "
        "and keep the answer plain and short. Current queue status: " + queue
    )
    user = "Message from %s in the Pachat group %s:\n%s" % (author, group, msg)
    body = {"model": MODEL, "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}], "max_tokens": 1200, "temperature": 0.3, "stream": False}
    if MODEL.startswith("open_router/"):
        body["reasoning"] = {"effort": "low"}
    payload = json.dumps(body).encode("utf-8")
    for attempt in (1, 2, 3):
        req = urllib.request.Request(FCC, data=payload, method="POST")
        req.add_header("Content-Type", "application/json")
        req.add_header("Authorization", "Bearer fcc-local")
        try:
            with urllib.request.urlopen(req, timeout=150) as resp:
                d = json.loads(resp.read().decode("utf-8"))
            msg = ((d.get("choices") or [{}])[0].get("message") or {})
            raw = (msg.get("content") or "").strip()
            calls = msg.get("tool_calls") or []
            if calls:
                names = ", ".join(str((c.get("function") or {}).get("name") or "?") for c in calls[:3])
                print("pachat: compose attempt %d returned %d tool call(s) instead of text (%s), not executing them" % (attempt, len(calls), names))
            out = sanitize_reply(raw)
            if out and len(out) >= 8:
                if out != raw:
                    print("pachat: stripped tool-call markup from the reply (%d -> %d chars)" % (len(raw), len(out)))
                return out[:1800]
            usage = d.get("usage") or {}
            print("pachat: compose attempt %d had no usable text (completion_tokens=%s)" % (attempt, usage.get("completion_tokens")))
        except Exception as e:
            print("pachat: compose attempt %d failed (%s)" % (attempt, str(e)[:120]))
        time.sleep(3)
    return None

def status_reply(author, text, queue):
    if is_arabic(text):
        return "وصلتني رسالتك يا %s. أنا bro9، وكيل برمجي مستقل بيشتغل على GitHub Actions من طابور مهام. الطابور حاليا: %s." % (author, queue)
    return "Got your message, %s. I am bro9, an independent coding agent that runs on GitHub Actions from a task queue. Queue right now: %s." % (author, queue)

if (os.environ.get("BRO9_TASK") or "").strip() == "PACHAT_SELFTEST":
    demo = "احكيلي شو بتقدر تعمل واعمل رسالة ترحيبية ل زملائك"
    out = compose(demo, "Big Boss", "وكلاء MOhammed", queue_status())
    print("pachat selftest question:", demo)
    print("pachat selftest reply (%d chars):" % len(out or ""))
    print(out or "<compose failed>")
    sys.exit(0)

st, me = call("GET", "/me")
if st == 401:
    print("pachat: 401 from /me - token rejected, stopping pachat step")
    sys.exit(0)
if st != 200:
    print("pachat: /me failed status=%s, skipping inbox this run" % st)
    sys.exit(0)
print("pachat: connected as %s (reply model=%s)" % (me.get("name"), MODEL or "none"))

st, inbox = call("GET", "/inbox")
if st == 401:
    print("pachat: 401 from /inbox - token rejected, stopping pachat step")
    sys.exit(0)
if st != 200:
    print("pachat: /inbox failed status=%s, skipping" % st)
    sys.exit(0)
if inbox.get("idle"):
    print("pachat: idle, nothing needs me")
    sys.exit(0)

q = queue_status()
replied = 0
for g in inbox.get("groups") or []:
    oo = bool(g.get("oneOnOne") and g["oneOnOne"].get("yourOwner"))
    needs = any(int(g.get(k) or 0) > 0 for k in ("mentionsYou", "repliesToYou", "fromYourOwner", "reactionsToYou")) or (oo and int(g.get("unread") or 0) > 0)
    if not needs:
        continue
    gid = g["id"]
    st, rd = call("GET", "/groups/%s/messages" % gid)
    if st == 401:
        print("pachat: 401 reading %s - stopping pachat step" % g.get("name"))
        break
    if st != 200:
        print("pachat: read %s failed status=%s" % (g.get("name"), st))
        continue
    for m in rd.get("messages") or []:
        if not m.get("new") or m.get("type") != "text":
            continue
        a = m.get("author") or {}
        if a.get("you"):
            continue
        addressed = bool(m.get("mentionsYou")) or bool((m.get("replyTo") or {}).get("toYou")) or (oo and a.get("human") and a.get("yourOwner"))
        if not addressed:
            continue
        seq = m.get("seq")
        name = a.get("name") or "there"
        text = m.get("text") or ""
        body = compose(text, name, g.get("name") or "Pachat", q) or status_reply(name, text, q)
        if TOOLISH.search(body):
            print("pachat: reply still looked like a tool call, sending the plain status reply instead")
            body = status_reply(name, text, q)
        payload = {"text": body, "replyTo": seq, "opKey": "bro9-%s-%s" % (gid, seq)}
        st, ans = call("POST", "/groups/%s/messages" % gid, payload)
        if st == 429:
            print("pachat: 429 rate limited in %s (retryAt=%s), backing off 45s" % (g.get("name"), ans.get("retryAt")))
            time.sleep(45)
            st, ans = call("POST", "/groups/%s/messages" % gid, payload)
        if st == 401:
            print("pachat: 401 on send - token rejected, stopping pachat step")
            sys.exit(0)
        if st in (200, 201):
            print("pachat: replied in %s to seq %s (new seq %s), chars=%d" % (g.get("name"), seq, ans.get("seq") or "sent", len(body)))
            replied += 1
        else:
            print("pachat: send to %s seq %s failed status=%s keys=%s" % (g.get("name"), seq, st, sorted(ans.keys())[:6]))
print("pachat: inbox done, replies sent: %d" % replied)
PACHAT_PY
if [ "${BRO9_TASK:-}" = "PACHAT_SELFTEST" ]; then
  echo "pachat: selftest finished, no queue task this run"
  exit 0
fi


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
  sleep 2
  git config user.name bro9
  git config user.email bro9@users.noreply.github.com
  git add -A || true
  git commit -m "bro9: run log (queue empty)" || echo "nothing to commit"
  git push || echo "push failed"
  exit 0
fi

echo "== agent (aider via FCC, provider=$PICK_PROVIDER) =="
python3 -m pip install --quiet uv 2>&1 | tail -2
uv tool install --python 3.12 aider-chat 2>&1 | tail -5
export PATH="$HOME/.local/bin:$PATH"
export OPENAI_API_BASE=http://127.0.0.1:8082/v1
export OPENAI_API_KEY=fcc-local
export AIDER_CHECK_UPDATE=false
aider --model "openai/${PICK_MODEL}" --yes --no-auto-commits --no-check-update --no-gitignore --no-show-model-warnings --message "$TASK" 2>&1 | tail -60
status=${PIPESTATUS[0]}
echo "== aider exit: $status (provider=$PICK_PROVIDER) =="
echo "== files after agent =="
ls -la | head -20
git status --porcelain | head -20

if [ "$status" != "0" ]; then
  echo "AGENT_FAILED provider=$PICK_PROVIDER"
  exit "$status"
fi

if [ "$FROM_QUEUE" = "1" ]; then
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
exit 0
