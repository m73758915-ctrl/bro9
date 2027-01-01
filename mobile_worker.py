#!/usr/bin/env python3
"""Mobile worker for the MS12 Android apps.

Reads one request queued by the Apps Script bridge (a base64 JSON payload that
arrives as a workflow_dispatch input), answers it with the agent's own free
provider chain, and commits the reply to mobile/out/<id>.json so the bridge can
read it back from raw.githubusercontent.com.

No secrets are stored here: the provider keys come from the workflow env.
"""
import base64
import html
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

UA = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0 Safari/537.36"
OUT_DIR = "mobile/out"
MAX_TOOL_ROUNDS = 2


def env(name, default=""):
    value = os.environ.get(name)
    return value if value else default


def log(msg):
    print("[mobile] %s" % msg, flush=True)


def decode_payload(raw):
    raw = (raw or "").strip().replace(" ", "+")
    if not raw:
        return None
    pad = "=" * (-len(raw) % 4)
    return json.loads(base64.b64decode(raw + pad).decode("utf-8"))


def read_request():
    for name in ("BRO9_TASK", "BRO8_NOTE", "MOBILE_PAYLOAD"):
        value = env(name)
        if value.startswith("MOBILE:"):
            return decode_payload(value[7:])
    path = env("GITHUB_EVENT_PATH")
    if path and os.path.exists(path):
        try:
            with open(path, encoding="utf-8") as handle:
                event = json.load(handle)
            for value in (event.get("inputs") or {}).values():
                if isinstance(value, str) and value.startswith("MOBILE:"):
                    return decode_payload(value[7:])
        except Exception as exc:  # noqa: BLE001
            log("event payload unreadable: %s" % exc)
    return None


# ---------------------------------------------------------------- tools
def http_get(url, timeout=20):
    request = urllib.request.Request(url, headers={
        "User-Agent": UA,
        "Accept-Language": "ar,en;q=0.8",
    })
    with urllib.request.urlopen(request, timeout=timeout) as response:
        charset = response.headers.get_content_charset() or "utf-8"
        return response.read().decode(charset, "replace")


def strip_html(raw):
    text = re.sub(r"(?is)<(script|style)[^>]*>.*?</\1>", " ", raw)
    text = re.sub(r"(?s)<[^>]+>", " ", text)
    text = html.unescape(text)
    return re.sub(r"[ \t\r\f\v]+", " ", text).strip()


def wiki(query):
    for lang in ("ar", "en"):
        try:
            url = ("https://%s.wikipedia.org/w/api.php?action=query&list=search&srlimit=3"
                   "&format=json&utf8=1&srsearch=%s" % (lang, urllib.parse.quote(query)))
            data = json.loads(http_get(url))
            hits = (data.get("query") or {}).get("search") or []
            if not hits:
                continue
            title = hits[0]["title"]
            url2 = ("https://%s.wikipedia.org/w/api.php?action=query&prop=extracts&explaintext=1"
                    "&exintro=1&redirects=1&format=json&utf8=1&titles=%s"
                    % (lang, urllib.parse.quote(title)))
            page = json.loads(http_get(url2))
            pages = (page.get("query") or {}).get("pages") or {}
            for item in pages.values():
                extract = (item.get("extract") or "").strip()
                if extract:
                    return "%s (Wikipedia %s):\n%s" % (title, lang, extract[:1200])
        except Exception as exc:  # noqa: BLE001
            log("wiki %s failed: %s" % (lang, exc))
    return ""


def ddg(query):
    try:
        url = "https://html.duckduckgo.com/html/?q=" + urllib.parse.quote(query)
        raw = http_get(url)
        parts = raw.split('class="result__a"')
        out = []
        for chunk in parts[1:5]:
            title = re.search(r">([^<]{3,200})</a>", chunk)
            snippet = re.search(r'class="result__snippet"[^>]*>(.*?)</a>', chunk, re.S)
            link = re.search(r'href="([^"]+)"', chunk)
            href = html.unescape(link.group(1)) if link else ""
            if "uddg=" in href:
                href = urllib.parse.unquote(href.split("uddg=")[1].split("&")[0])
            line = "- %s" % (strip_html(title.group(1)) if title else "result")
            if href:
                line += " (%s)" % href
            if snippet:
                line += ": " + strip_html(snippet.group(1))[:300]
            out.append(line)
        return "\n".join(out)
    except Exception as exc:  # noqa: BLE001
        log("ddg failed: %s" % exc)
        return ""


def search(query):
    result = ddg(query)
    if len(result) < 40:
        result = wiki(query)
    return result[:4000] or "ما لقيت نتائج."


def open_page(url):
    if not re.match(r"^https?://", url):
        url = "https://" + url
    try:
        text = strip_html(http_get(url, timeout=25))
        return text[:6000] or "الصفحة فاضية."
    except Exception as exc:  # noqa: BLE001
        return "تعذّر فتح الصفحة: %s" % exc


# ---------------------------------------------------------------- models
def post_json(url, body, headers, timeout=90):
    data = json.dumps(body).encode("utf-8")
    request = urllib.request.Request(url, data=data, method="POST", headers=headers)
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.loads(response.read().decode("utf-8", "replace"))


def chat_openai(url, key, model, messages):
    body = {"model": model, "messages": messages, "temperature": 0.3, "max_tokens": 900}
    data = post_json(url, body, {
        "Content-Type": "application/json",
        "Authorization": "Bearer " + key,
    })
    choices = data.get("choices") or []
    if not choices:
        raise RuntimeError("no choices: %s" % json.dumps(data)[:200])
    return (choices[0].get("message") or {}).get("content") or ""


def chat_gemini(key, model, messages):
    system = "\n".join(m["content"] for m in messages if m["role"] == "system")
    user = "\n\n".join(m["content"] for m in messages if m["role"] != "system")
    url = ("https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent?key=%s"
           % (model, key))
    body = {
        "systemInstruction": {"parts": [{"text": system}]},
        "contents": [{"role": "user", "parts": [{"text": user}]}],
        "generationConfig": {"temperature": 0.3, "maxOutputTokens": 900},
    }
    data = post_json(url, body, {"Content-Type": "application/json"})
    parts = ((data.get("candidates") or [{}])[0].get("content") or {}).get("parts") or []
    return "".join(p.get("text") or "" for p in parts)


BRO6_VISION_API = ("https://script.google.com/macros/s/"
                   "AKfycbzU5A4Xq34PcbC_hU-l_MGg380jutpSpOWozRRK_mpkhh3r2nKrEDEJOnLHhcpCZzFTMA/exec")


def describe_via_bro6(b64data, mime):
    """Last resort: bro6's own Gemini endpoint on the owner's account describes the picture."""
    if not b64data:
        return ""
    body = {
        "message": "صِف هاي الصورة بالتفصيل بالعربي: الأشياء، النص المكتوب، الأرقام، والألوان. بلا مقدمات.",
        "image": {"mime": mime or "image/jpeg", "data": b64data},
    }
    try:
        data = post_json(BRO6_VISION_API, body, {"Content-Type": "application/json"}, timeout=120)
        text = (data.get("reply") or "").strip()
        if text:
            log("vision via bro6 ok")
        return text[:1500]
    except Exception as exc:  # noqa: BLE001
        log("vision via bro6 failed: %s" % exc)
        return ""


GROQ_VISION_MODELS = [
    "meta-llama/llama-4-scout-17b-16e-instruct",
    "meta-llama/llama-4-maverick-17b-128e-instruct",
    "llama-3.2-11b-vision-preview",
]


def describe_image_groq(key, b64data, mime):
    """Same job as describe_image, but on Groq's multimodal model (the key bro8 already has)."""
    if not key or not b64data:
        return ""
    url = "https://api.groq.com/openai/v1/chat/completions"
    for model in GROQ_VISION_MODELS:
        body = {
            "model": model,
            "messages": [{"role": "user", "content": [
                {"type": "text", "text": "صِف هاي الصورة بالتفصيل المفيد بالعربي: الأشياء، النص المكتوب، والأرقام إذا في."},
                {"type": "image_url", "image_url": {
                    "url": "data:%s;base64,%s" % (mime or "image/jpeg", b64data)}},
            ]}],
            "temperature": 0.2,
            "max_tokens": 600,
        }
        try:
            data = post_json(url, body, {
                "Content-Type": "application/json",
                "Authorization": "Bearer " + key,
            })
            text = (((data.get("choices") or [{}])[0].get("message") or {}).get("content") or "").strip()
            if text:
                log("groq vision ok with %s" % model)
                return text
        except Exception as exc:  # noqa: BLE001
            log("groq vision %s failed: %s" % (model, exc))
    return ""


VISION_MODELS = ["gemini-3.5-flash-lite", "gemini-3.5-flash",
                 "gemini-2.5-flash-lite", "gemini-2.5-flash"]


def describe_image(key, b64data, mime):
    """Ask Gemini what is in the picture; empty string when that is not possible."""
    if not key or not b64data:
        return ""
    body = {
        "contents": [{"role": "user", "parts": [
            {"text": "صِف هاي الصورة بالتفصيل المفيد بالعربي: الأشياء، النص المكتوب، والأرقام إذا في."},
            {"inline_data": {"mime_type": mime or "image/jpeg", "data": b64data}},
        ]}],
        "generationConfig": {"temperature": 0.2, "maxOutputTokens": 600},
    }
    for model in VISION_MODELS:
        url = ("https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent?key=%s"
               % (model, key))
        try:
            data = post_json(url, body, {"Content-Type": "application/json"})
            parts = ((data.get("candidates") or [{}])[0].get("content") or {}).get("parts") or []
            text = "".join(p.get("text") or "" for p in parts).strip()
            if text:
                log("vision ok with %s" % model)
                return text
        except Exception as exc:  # noqa: BLE001
            log("vision %s failed: %s" % (model, exc))
    return ""


def llm(messages, provider):
    """Answer with the agent's own provider chain.

    bro8 uses its own Groq client (bro8_llm.py), which discovers the models the
    key can actually use. bro9 tries OpenRouter free models first, then the same
    Groq client, then Gemini.
    """
    errors = []
    if provider == "bro9" and env("OPENROUTER_API_KEY"):
        for model in ("qwen/qwen3-coder:free", "deepseek/deepseek-chat-v3.1:free",
                      "meta-llama/llama-3.3-70b-instruct:free"):
            try:
                text = chat_openai("https://openrouter.ai/api/v1/chat/completions",
                                   env("OPENROUTER_API_KEY"), model, messages)
                if text.strip():
                    log("answered with openrouter/%s" % model)
                    return text.strip()
            except Exception as exc:  # noqa: BLE001
                errors.append("openrouter/%s: %s" % (model, exc))
    try:
        import bro8_llm
        message = bro8_llm.chat(messages, temperature=0.3, max_tokens=900)
        text = (message.get("content") or "").strip()
        if text:
            log("answered with groq/%s" % message.get("_model", "?"))
            return text
    except Exception as exc:  # noqa: BLE001
        errors.append("groq: %s" % exc)
        log("groq failed: %s" % exc)
    if env("GEMINI_API_KEY"):
        for model in ("gemini-2.5-flash-lite", "gemini-2.5-flash"):
            try:
                text = chat_gemini(env("GEMINI_API_KEY"), model, messages)
                if text.strip():
                    log("answered with gemini/%s" % model)
                    return text.strip()
            except Exception as exc:  # noqa: BLE001
                errors.append("gemini/%s: %s" % (model, exc))
    raise RuntimeError("; ".join(errors[-3:]) or "no provider available")


# ---------------------------------------------------------------- reply
SYSTEM = """أنت وكيل برمجي مستقل تابع لمحمد سعيد (Broo)، شغال جوّا تطبيقه على الأندرويد.
تكتب بالعربي العامي الفلسطيني، مختصر ومحدد.
عندك أداتان: بحث في الويب وفتح صفحة. إذا الطلب بحاجة معلومة حديثة أو مصدر اكتب بسطر لحاله
[[SEARCH: الاستعلام]] أو [[OPEN: رابط]] وبيوصلك النتيجة، وبعدها اكتب الجواب النهائي بلا أي [[...]].
للمهام البرمجية: اكتب الكود كامل بكتلة كود وحدة، واذكر الملف المطلوب. ما تخترع معلومة، وإذا ما لقيت قول بصراحة.
"""


def attachment_notes(request):
    """Turn the app's attachments into text the model can use."""
    notes = []
    files = request.get("files") or []
    for item in files[:3]:
        if not item or not item.get("data"):
            continue
        name = item.get("name") or "ملف"
        mime = (item.get("mime") or "").lower()
        data = item["data"]
        if mime.startswith("image/"):
            described = describe_image(env("GEMINI_API_KEY"), data, mime)
            if not described:
                described = describe_image_groq(env("GROQ_API_KEY"), data, mime)
            if not described:
                described = describe_via_bro6(data, mime)
            if described:
                notes.append("محمد أرفق صورة (%s) وهاد وصفها: %s" % (name, described))
            else:
                notes.append("ملاحظة إلزامية: محمد أرفق صورة (%s) وما قدرت تشوفها هالمرة. "
                             "قول له بصراحة إنك ما شفت الصورة وما تقدر توصفها، وما تخترع وصف أبداً." % name)
        else:
            try:
                pad = "=" * (-len(data) % 4)
                text = base64.b64decode(data + pad).decode("utf-8", "replace")
                notes.append("محمد أرفق ملف (%s) ومحتواه:\n%s" % (name, text[:6000]))
            except Exception as exc:  # noqa: BLE001
                notes.append("محمد أرفق ملف (%s) وما قدرت أقراه: %s" % (name, exc))
    return notes


def build_messages(request):
    history = request.get("history") or []
    lines = []
    for item in history[-6:]:
        if not item or not item.get("text"):
            continue
        who = "محمد" if item.get("role") == "user" else "إنت"
        lines.append("%s: %s" % (who, str(item["text"])[:500]))
    prompt = request.get("message") or ""
    if lines:
        prompt = "آخر المحادثة:\n" + "\n".join(lines) + "\n\nرسالة محمد الآن:\n" + prompt
    notes = attachment_notes(request)
    if notes:
        prompt = prompt + "\n\n" + "\n\n".join(notes)
    return [
        {"role": "system", "content": SYSTEM},
        {"role": "user", "content": prompt},
    ]


TOOL_RE = re.compile(r"\[\[(SEARCH|OPEN):\s*([^\]\n]+)\]\]", re.I)


def answer(request, provider):
    messages = build_messages(request)
    steps = []
    text = llm(messages, provider)
    rounds = 0
    while rounds < MAX_TOOL_ROUNDS:
        match = TOOL_RE.search(text or "")
        if not match:
            break
        kind, arg = match.group(1).upper(), match.group(2).strip()
        result = search(arg) if kind == "SEARCH" else open_page(arg)
        steps.append({"tool": kind.lower(), "arg": arg, "chars": len(result)})
        messages.append({"role": "assistant", "content": text})
        messages.append({"role": "user", "content":
                         "نتيجة الأداة (%s: %s):\n%s\n\nاكتب الآن جوابك النهائي لمحمد بلا أي [[...]]."
                         % (kind.lower(), arg, result)})
        text = llm(messages, provider)
        rounds += 1
    clean = TOOL_RE.sub("", text or "").strip()
    return clean or "ما وصلني جواب من المزوّد.", steps


def commit(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False)
    subprocess.run(["git", "config", "user.name", "ms12-mobile"], check=False)
    subprocess.run(["git", "config", "user.email", "ms12-mobile@users.noreply.github.com"], check=False)
    subprocess.run(["git", "add", path], check=False)
    subprocess.run(["git", "commit", "-m", "mobile reply %s" % data["id"]], check=False)
    for _ in range(3):
        pushed = subprocess.run(["git", "push"], capture_output=True, text=True)
        if pushed.returncode == 0:
            return True
        log("push failed: %s" % (pushed.stderr or "")[-300:])
        subprocess.run(["git", "pull", "--rebase", "--autostash"], capture_output=True)
        time.sleep(3)
    return False


def run_if_requested(provider):
    request = read_request()
    if not request:
        return False
    request_id = str(request.get("id") or "").strip()
    if not request_id:
        log("request without id")
        return True
    log("request %s from %s" % (request_id, provider))
    started = time.time()
    try:
        reply, steps = answer(request, provider)
        payload = {"id": request_id, "provider": provider, "done": True,
                   "reply": reply, "steps": steps,
                   "seconds": round(time.time() - started, 1)}
    except Exception as exc:  # noqa: BLE001
        payload = {"id": request_id, "provider": provider, "done": True,
                   "reply": "تعذّر تنفيذ الطلب: %s" % exc, "steps": [],
                   "error": str(exc), "seconds": round(time.time() - started, 1)}
        log("failed: %s" % exc)
    ok = commit(os.path.join(OUT_DIR, request_id + ".json"), payload)
    log("reply committed=%s" % ok)
    return True


if __name__ == "__main__":
    provider = sys.argv[1] if len(sys.argv) > 1 else env("MS12_PROVIDER", "bro8")
    if not run_if_requested(provider):
        log("no mobile request in this run")
