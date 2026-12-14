#!/usr/bin/env bash
# Download a video URL, remux to faststart mp4/mkv without re-encoding,
# split into <=1900MiB parts when needed.
# Usage: leech.sh <video_url> <output_basename> [headers_json]
# Produces: parts/part_000 ... and prints part count to parts/count
set -euo pipefail

BROWSER_UA="Mozilla/5.0 (X11; Linux x86_64; rv:109.0) Gecko/20100101 Firefox/116.0"

URL="$1"
OUTBASE="${2:-video}"
HEADERS_JSON="${3:-}"

WORK="$(pwd)/leech_work"
PARTS="$(pwd)/parts"
# clear contents (not the directories themselves: they may be symlinks to a bigger disk)
mkdir -p "$WORK" "$PARTS"
find "$WORK" "$PARTS" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

# background progress reporter: maps download progress into 10-66%
if [[ -n "${PROGRESS_URL:-}" && -n "${JOB_ID:-}" ]]; then
  (
    while sleep 20; do
      frac=""
      if [[ -f "$WORK/expected_size" ]]; then
        exp=$(cat "$WORK/expected_size" 2>/dev/null || echo 0)
        cur=0
        [[ -f "$WORK/raw.bin" ]] && cur=$(stat -c%s "$WORK/raw.bin" 2>/dev/null || echo 0)
        if (( exp > 0 && cur > 0 )); then frac=$(python3 -c "print(min(0.99, $cur/$exp))"); fi
      fi
      if [[ -z "$frac" && -f "$WORK/expected_segs" && -d "$WORK/segs" ]]; then
        exp=$(cat "$WORK/expected_segs" 2>/dev/null || echo 0)
        cur=$(ls "$WORK/segs" 2>/dev/null | wc -l)
        if (( exp > 0 && cur > 0 )); then frac=$(python3 -c "print(min(0.99, $cur/$exp))"); fi
      fi
      if [[ -n "$frac" ]]; then
        pct=$(python3 -c "print(int(10 + 40*$frac))")
        python3 scripts/progress.py "$pct" downloading || true
      fi
    done
  ) &
  PROG_PID=$!
  trap 'kill $PROG_PID 2>/dev/null || true' EXIT
fi


PREFETCHED=0
# Warm per-colo Cloudflare Edge cache for Movy (/pl/<base64>) from the runner's own colo
if [[ "$URL" == *"movy"* && "$URL" == *"/pl/"* ]]; then
  MOVY_WARM=$(python3 -c '
import sys, base64, re
u = sys.argv[1]
origin, b64 = u.split("/pl/", 1)
b64 = b64.split("?")[0]
b64 += "=" * (-len(b64) % 4)
dec = base64.urlsafe_b64decode(b64).decode("utf-8", "ignore")
m = re.search(r"/pl/(movie|series)/([^/?#]+)", dec)
if m:
    print(f"{origin}/stream/{m.group(1)}/{m.group(2)}.json")
' "$URL" 2>/dev/null || true)
  if [[ -n "$MOVY_WARM" ]]; then
    echo "[leech] Warming Movy edge cache on runner colo: $MOVY_WARM"
    curl -sS --max-time 25 "$MOVY_WARM" >/dev/null || true
  fi
fi
# Download AbyssCDN (abysscdn.com/?v=...) decrypted MP4 directly via Chrome CDP + Service Worker replay
if [[ "$URL" == *"abysscdn.com"* ]]; then
  echo "[leech] AbyssCDN detected ($URL) — downloading decrypted MP4 via headless Chrome CDP..."
  CHROME_BIN=$(command -v google-chrome || command -v chromium-browser || command -v chromium || true)
  if [[ -z "$CHROME_BIN" ]]; then
    echo "[leech] ERROR: google-chrome not found on runner for AbyssCDN" >&2
    exit 1
  fi
  node --experimental-websocket - "$URL" "$CHROME_BIN" "$WORK/raw.bin" "$WORK/expected_size" <<'ABYSS_EOF'
const fs = require("fs");
const { spawn } = require("child_process");
const targetUrl = process.argv[2];
const chromeBin = process.argv[3];
const outFile = process.argv[4];
const sizeFile = process.argv[5];

async function startAbyssSession(sessionNum) {
  const profDir = `/tmp/abyss_chrome_${Date.now()}_${sessionNum}`;
  const dbgPort = 9222 + ((process.pid + sessionNum * 17) % 500);
  const chrome = spawn(chromeBin, [
    "--headless=new",
    "--no-sandbox",
    "--disable-gpu",
    "--disable-dev-shm-usage",
    "--disable-blink-features=AutomationControlled",
    "--user-agent=Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    `--remote-debugging-port=${dbgPort}`,
    "--window-size=1280,720",
    `--user-data-dir=${profDir}`,
    "about:blank",
  ], { stdio: "ignore" });

  let ws = null;
  const closeSession = () => {
    try { if (ws) ws.close(); } catch {}
    try { chrome.kill("SIGKILL"); } catch {}
    try { fs.rmSync(profDir, { recursive: true, force: true }); } catch {}
  };

  let tab = null;
  for (let i = 0; i < 40; i++) {
    await new Promise((r) => setTimeout(r, 300));
    try {
      const r = await fetch(`http://127.0.0.1:${dbgPort}/json/list`);
      const arr = await r.json();
      tab = arr.find((t) => t.type === "page");
      if (tab) break;
    } catch {}
  }
  if (!tab) { closeSession(); throw new Error("Chrome tab failed to start"); }

  ws = new WebSocket(tab.webSocketDebuggerUrl);
  let id = 1;
  const send = (method, params = {}, sessionId = undefined, timeoutMs = 35000) => new Promise((resolve, reject) => {
    const mid = id++;
    const timer = setTimeout(() => {
      ws.removeEventListener("message", fn);
      reject(new Error(`CDP timeout: ${method}`));
    }, timeoutMs);
    const fn = (ev) => {
      const m = JSON.parse(ev.data);
      if (m.id === mid) {
        clearTimeout(timer);
        ws.removeEventListener("message", fn);
        if (m.error) reject(new Error(m.error.message || JSON.stringify(m.error)));
        else resolve(m.result);
      }
    };
    ws.addEventListener("message", fn);
    const msg = { id: mid, method, params };
    if (sessionId) msg.sessionId = sessionId;
    ws.send(JSON.stringify(msg));
  });

  await new Promise((r) => ws.addEventListener("open", r));
  await send("Page.enable");
  await send("Network.enable");
  await send("Fetch.enable", { patterns: [{ urlPattern: "https://clbphimxua.com/__telehub_embed__" }] });
  await send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });
  const embedHtml = `<!doctype html><html><body style="margin:0;background:#000"><iframe src="${targetUrl.replace(/"/g, "&quot;")}" width="1280" height="720" frameborder="0" allowfullscreen></iframe></body></html>`;
  await send("Page.addScriptToEvaluateOnNewDocument", {
    source: 'Object.defineProperty(navigator, "webdriver", { get: () => undefined });'
  });

  let foundUrl = "";
  let totalSize = 0;
  let swSid = undefined;

  ws.addEventListener("message", async (ev) => {
    const m = JSON.parse(ev.data);
    if (m.method === "Fetch.requestPaused") {
      try {
        await send("Fetch.fulfillRequest", {
          requestId: m.params.requestId,
          responseCode: 200,
          responseHeaders: [{ name: "Content-Type", value: "text/html; charset=utf-8" }],
          body: Buffer.from(embedHtml).toString("base64"),
        });
      } catch {}
      return;
    }
    if (m.method === "Target.attachedToTarget") {
      const sid = m.params.sessionId;
      const ti = m.params.targetInfo || {};
      try {
        if (ti.type === "service_worker") {
          if (/abyss|sw\.import/i.test(ti.url || "")) swSid = sid;
          await send("Runtime.evaluate", {
            expression: `(() => {
              const orig = self.addEventListener.bind(self);
              self.addEventListener = function(type, fn, opts) {
                if (type === "fetch") {
                  const origFn = fn;
                  self.__fetchHandler = origFn;
                  fn = function(ev) {
                    if (ev && ev.request && /storage\\.googleapis\\.com.*\\.mp4/i.test(ev.request.url)) {
                      self.__lastVideoReq = {
                        url: ev.request.url,
                        method: ev.request.method,
                        mode: ev.request.mode,
                        destination: ev.request.destination,
                        referrer: ev.request.referrer,
                        credentials: ev.request.credentials,
                        headers: Object.fromEntries(ev.request.headers.entries()),
                        clientId: ev.clientId,
                      };
                    }
                    return origFn.call(this, ev);
                  };
                }
                return orig(type, fn, opts);
              };
            })()`
          }, sid);
        }
        await send("Network.enable", {}, sid);
        await send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true }, sid);
        await send("Runtime.runIfWaitingForDebugger", {}, sid);
      } catch {}
    }
    if (m.method === "Network.responseReceived" && !foundUrl) {
      const r = m.params.response || {};
      const ct = String(r.mimeType || "").toLowerCase();
      if ((ct.includes("video/mp4") || /storage\.googleapis\.com.*\.mp4/i.test(r.url || "")) && r.status >= 200 && r.status < 300) {
        foundUrl = r.url;
        const cr = r.headers["content-range"] || r.headers["Content-Range"] || "";
        const mm = cr.match(/\/(\d+)$/);
        if (mm) totalSize = parseInt(mm[1], 10);
      }
    }
  });

  await send("Page.navigate", { url: "https://clbphimxua.com/__telehub_embed__" });
  for (let attempt = 0; attempt < 15 && (!foundUrl || !swSid || !totalSize); attempt++) {
    await new Promise((r) => setTimeout(r, 2000));
    if (attempt === 2 || attempt === 5 || attempt === 8 || attempt === 11) {
      await send("Input.dispatchMouseEvent", { type: "mousePressed", x: 640, y: 360, button: "left", clickCount: 1 }).catch(() => {});
      await send("Input.dispatchMouseEvent", { type: "mouseReleased", x: 640, y: 360, button: "left", clickCount: 1 }).catch(() => {});
    }
  }
  if (!foundUrl || !swSid || !totalSize) {
    closeSession();
    throw new Error(`Failed to capture player stream (url=${!!foundUrl}, sw=${!!swSid}, size=${totalSize})`);
  }
  return { send, swSid, totalSize, closeSession };
}

(async () => {
  const fd = fs.openSync(outFile, "w");
  const CHUNK = 2 * 1024 * 1024;
  let offset = 0;
  let totalSize = 0;
  let lastLogPct = -10;
  let sess = null;
  let sessionCount = 0;
  let sessionBytes = 0;
  const MAX_SESSIONS = 12;
  const ROTATE_BYTES = 64 * 1024 * 1024; // Rotate Chrome session every 64 MiB to stay ahead of Abyss ~80 MiB throttle

  try {
    while (totalSize === 0 || offset < totalSize) {
      if (!sess) {
        sessionCount++;
        if (sessionCount > MAX_SESSIONS) {
          throw new Error(`Exceeded ${MAX_SESSIONS} Chrome resume sessions at offset ${offset}`);
        }
        if (sessionCount > 1) {
          console.log(`[abyss] Refreshing Chrome/SW session #${sessionCount} — resuming from ${(offset / 1048576).toFixed(1)} MiB...`);
        }
        sess = await startAbyssSession(sessionCount);
        sessionBytes = 0;
        if (!totalSize) {
          totalSize = sess.totalSize;
          fs.writeFileSync(sizeFile, String(totalSize));
          console.log(`[abyss] Captured stream (${(totalSize / 1048576).toFixed(1)} MiB) — streaming decrypted chunks...`);
        }
      }

      const end = Math.min(offset + CHUNK - 1, totalSize - 1);
      let chunkBuf = null;
      for (let retry = 0; retry < 2; retry++) {
        try {
          const res = await sess.send("Runtime.evaluate", {
            awaitPromise: true,
            returnByValue: true,
            expression: `(async () => {
              const info = self.__lastVideoReq;
              if (!info || !self.__fetchHandler) return { ok: false, err: "missing handler" };
              const hdrs = new Headers({ ...info.headers, range: "bytes=${offset}-${end}" });
              const fakeReq = { ...info, headers: hdrs };
              let p = null;
              self.__fetchHandler({
                isTrusted: true,
                request: fakeReq,
                clientId: info.clientId,
                respondWith: (prom) => { p = prom; },
                waitUntil: () => {},
              });
              if (!p) return { ok: false, err: "no respondWith" };
              const resp = await Promise.race([
                p,
                new Promise((_, rej) => setTimeout(() => rej(new Error("SW fetch timeout")), 25000))
              ]);
              if (resp.status !== 206 && resp.status !== 200) return { ok: false, err: "HTTP " + resp.status };
              const reader = resp.body.getReader();
              const parts = [];
              let total = 0;
              const deadline = Date.now() + 45000;
              while (Date.now() < deadline) {
                const step = await Promise.race([
                  reader.read(),
                  new Promise((res) => setTimeout(() => res({ __idle: true }), 15000))
                ]);
                if (step.__idle) {
                  try { reader.cancel(); } catch {}
                  break;
                }
                if (step.done) break;
                if (step.value && step.value.length) {
                  parts.push(step.value);
                  total += step.value.length;
                }
              }
              if (total === 0) return { ok: false, err: "0 bytes read (idle)" };
              const u8 = new Uint8Array(total);
              let pos = 0;
              for (const part of parts) { u8.set(part, pos); pos += part.length; }
              let bin = "";
              for (let i = 0; i < u8.length; i += 32768) {
                bin += String.fromCharCode.apply(null, u8.subarray(i, i + 32768));
              }
              return { ok: true, b64: btoa(bin), got: total };
            })()`
          }, sess.swSid, 55000);
          const val = res && res.result && res.result.value;
          if (val && val.ok && val.b64) {
            chunkBuf = Buffer.from(val.b64, "base64");
            break;
          }
          console.error(`[abyss] chunk ${offset}-${end} retry ${retry + 1}:`, JSON.stringify(val || res));
        } catch (err) {
          console.error(`[abyss] chunk ${offset}-${end} retry ${retry + 1} err:`, err.message);
        }
        await new Promise((r) => setTimeout(r, 1000));
      }

      if (!chunkBuf || !chunkBuf.length) {
        // Service Worker died or CDN token expired — close and auto-resume from exact byte offset!
        sess.closeSession();
        sess = null;
        await new Promise((r) => setTimeout(r, 1500));
        continue;
      }

      fs.writeSync(fd, chunkBuf);
      offset += chunkBuf.length;
      sessionBytes += chunkBuf.length;
      const pct = Math.floor((offset * 100) / totalSize);
      if (pct >= lastLogPct + 10 || offset >= totalSize) {
        lastLogPct = pct;
        console.log(`[abyss] Downloaded ${(offset / 1048576).toFixed(1)} / ${(totalSize / 1048576).toFixed(1)} MiB (${pct}%)`);
      }

    }

    console.log(`[abyss] Complete! Written ${offset} bytes across ${sessionCount} session(s)`);
  } catch (err) {
    console.error(`[abyss] Aborting:`, err.message || err);
    if (sess) sess.closeSession();
    try { fs.closeSync(fd); } catch {}
    process.exit(3);
  }
  if (sess) sess.closeSession();
  try { fs.closeSync(fd); } catch {}
})();
ABYSS_EOF
  PREFETCHED=1
fi

header_args=()
if [[ -n "$HEADERS_JSON" && "$HEADERS_JSON" != "{}" ]]; then
  while IFS= read -r line; do
    header_args+=(-H "$line")
  done < <(python3 -c "
import json, sys
for k, v in json.loads(sys.argv[1]).items():
    print(f'{k}: {v}')
" "$HEADERS_JSON")
fi

lower_url="${URL%%\?*}"
lower_url="${lower_url,,}"

IS_HLS=0
if [[ "$PREFETCHED" == "1" ]]; then
  IS_HLS=0
elif [[ "$lower_url" == *.m3u8 || "$lower_url" == *.m3u ]]; then
  IS_HLS=1
elif [[ "$lower_url" != *.mp4 && "$lower_url" != *.mkv && "$lower_url" != *.avi && "$lower_url" != *.mov && "$lower_url" != *.ts && "$lower_url" != *.webm ]]; then
  # unknown extension: probe content for HLS playlist signature
  probe_headers=(-s -r 0-64 --max-time 15 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    probe_headers+=(-H "${header_args[i+1]}")
  done
  sig=$(curl "${probe_headers[@]}" "$URL" 2>/dev/null | head -c 7 || true)
  if [[ "$sig" == "#EXTM3U" ]]; then
    echo "[leech] content-probe: HLS playlist detected (no .m3u8 extension)"
    IS_HLS=1
  fi
fi

if [[ "$IS_HLS" == "1" ]]; then
  echo "[leech] HLS input detected"
  SEGDIR="$WORK/segs"
  mkdir -p "$SEGDIR"
  curl_flags=(-sS --fail --retry 3 --retry-delay 2 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    curl_flags+=(-H "${header_args[i+1]}")
  done
  # fetch playlist
  curl "${curl_flags[@]}" -o "$WORK/playlist.m3u8" "$URL"
  # if master playlist, pick highest-bandwidth variant
  if grep -q "EXT-X-STREAM-INF" "$WORK/playlist.m3u8"; then
    VURL=$(python3 - "$WORK/playlist.m3u8" "$URL" <<'PYV'
import sys, re
doc = open(sys.argv[1]).read()
base = sys.argv[2].rsplit("/", 1)[0] + "/"
best, best_bw = None, -1
lines = [l.strip() for l in doc.splitlines() if l.strip()]
for i, l in enumerate(lines):
    if l.startswith("#EXT-X-STREAM-INF"):
        bw = int((re.search(r"BANDWIDTH=(\d+)", l) or re.search(r"BANDWIDTH=(0)", l)).group(1))
        url = lines[i+1] if i+1 < len(lines) else ""
        if url and bw > best_bw:
            best, best_bw = url, bw
if best and not best.startswith("http"):
    best = base + best
print(best or "")
PYV
)
    AUDIO_INFO=$(python3 - "$WORK/playlist.m3u8" "$URL" <<'PYA'
import sys, re
doc = open(sys.argv[1]).read()
base = sys.argv[2].rsplit("/", 1)[0] + "/"
cands = []
for line in doc.splitlines():
    line = line.strip()
    if line.startswith("#EXT-X-MEDIA:") and "TYPE=AUDIO" in line:
        um = re.search(r'URI="([^"]+)"', line)
        if not um:
            continue
        uri = um.group(1)
        if not uri.startswith("http"):
            uri = base + uri
        lm = re.search(r'LANGUAGE="([^"]+)"', line)
        lang = (lm.group(1) if lm else "und").lower()
        is_def = "DEFAULT=YES" in line
        score = (100 if is_def else 0) + (50 if lang.startswith("en") else 40 if lang.startswith("vi") else 0)
        cands.append((score, lang, uri))
cands.sort(key=lambda x: -x[0])
if cands:
    _, lang, uri = cands[0]
    print(f"{lang}\t{uri}")
PYA
)
    ALANG=$(printf "%s" "$AUDIO_INFO" | cut -f1)
    AURL=$(printf "%s" "$AUDIO_INFO" | cut -f2-)
    echo "[leech] master playlist, variant: $VURL"
    [[ -n "$AURL" ]] && echo "[leech] separate audio track ($ALANG): $AURL"
    curl "${curl_flags[@]}" -o "$WORK/playlist.m3u8" "$VURL"
  fi
  # build ordered segment list: EXT-X-MAP init first, then media segs
  python3 - "$WORK/playlist.m3u8" "$URL" "$WORK/seglist.txt" <<'PYS'
import sys, re
doc = open(sys.argv[1]).read()
base = sys.argv[2].rsplit("/", 1)[0] + "/"
segs = []
m = re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc)
if m:
    segs.append(m.group(1))
for line in doc.splitlines():
    line = line.strip()
    if line and not line.startswith("#"):
        segs.append(line)
def absu(u):
    return u if u.startswith("http") else base + u
with open(sys.argv[3], "w") as f:
    for i, u in enumerate(segs):
        f.write(f"{i:08d}\t{absu(u)}\n")
PYS
  NSEG=$(wc -l < "$WORK/seglist.txt" | tr -d ' ')
  echo "[leech] downloading $NSEG segments"
  echo "$NSEG" > "$WORK/expected_segs"
  python3 - "$WORK/seglist.txt" "$SEGDIR" "$BROWSER_UA" "$HEADERS_JSON" <<'PYD' || { echo "[leech] segment download failed"; exit 8; }
import sys, subprocess, json
from concurrent.futures import ThreadPoolExecutor

seglist, segdir, ua, headers_json = sys.argv[1:5]
entries = []
for line in open(seglist):
    line = line.rstrip("\n")
    if not line:
        continue
    idx, url = line.split("\t", 1)
    entries.append((idx, url))

extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() == "user-agent":
            continue
        extra += ["-H", f"{k}: {v}"]
except Exception:
    pass

import time, random, threading

rate_limit_until = [0.0]
rl_lock = threading.Lock()

def note_failure():
    with rl_lock:
        rate_limit_until[0] = time.time() + 12

def wait_gate():
    while True:
        with rl_lock:
            remaining = rate_limit_until[0] - time.time()
        if remaining <= 0:
            return
        time.sleep(min(remaining, 5) + random.random())

def dl(entry):
    idx, url = entry
    out = f"{segdir}/seg_{idx}"
    cmd = ["curl", "-sS", "--fail", "--connect-timeout", "15", "--max-time", "45", "--retry", "2", "--retry-delay", "2", "--retry-all-errors",
           "-A", ua] + extra + ["-o", out, url]
    for attempt in range(6):
        wait_gate()
        r = subprocess.run(cmd, capture_output=True)
        if r.returncode == 0:
            return None
        err = r.stderr.decode()
        if " 403" in err or " 502" in err or " 429" in err:
            note_failure()
            time.sleep(10 + random.random() * 10)
        else:
            time.sleep(2)
    return f"seg {idx} failed: {r.stderr.decode()[:120]}"

errors = []
done = 0
with ThreadPoolExecutor(max_workers=10) as ex:
    for res in ex.map(dl, entries):
        done += 1
        if res:
            errors.append(res)
        if done % 100 == 0:
            print(f"[hls] {done}/{len(entries)}", flush=True)
if errors:
    print("\n".join(errors[:5]))
    print(f"[hls] {len(errors)} segments failed")
    sys.exit(1)
print(f"[hls] all {len(entries)} segments downloaded")
PYD

  # decrypt AES-128 HLS segments if playlist uses #EXT-X-KEY:METHOD=AES-128
  if grep -q "METHOD=AES-128" "$WORK/playlist.m3u8"; then
    echo "[leech] AES-128 HLS detected: decrypting segments"
    python3 - "$WORK/playlist.m3u8" "$URL" "$SEGDIR" "$BROWSER_UA" "$HEADERS_JSON" <<'PYDEC' || { echo "[leech] AES-128 decrypt failed"; exit 9; }
import sys, re, json, subprocess, os

pl_path, base_url, segdir, ua, headers_json = sys.argv[1:6]
doc = open(pl_path).read()
base = base_url.rsplit("/", 1)[0] + "/"

extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() == "user-agent":
            continue
        extra += ["-H", f"{k}: {v}"]
except Exception:
    pass

def absu(u):
    return u if u.startswith("http") else base + u

key_cache = {}
def fetch_key_hex(uri):
    u = absu(uri)
    if u not in key_cache:
        cmd = ["curl", "-sS", "--fail", "--retry", "3", "-A", ua] + extra + [u]
        kb = subprocess.check_output(cmd)
        if len(kb) != 16:
            raise RuntimeError(f"invalid AES-128 key length {len(kb)} from {u}")
        key_cache[u] = kb.hex()
    return key_cache[u]

seq_m = re.search(r"#EXT-X-MEDIA-SEQUENCE:(\d+)", doc)
media_seq = int(seq_m.group(1)) if seq_m else 0
has_map = bool(re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc))

cur_key_uri = None
cur_iv_hex = None
seg_idx = 1 if has_map else 0
seq_num = media_seq
decrypted = 0

for raw in doc.splitlines():
    line = raw.strip()
    if not line:
        continue
    if line.startswith("#EXT-X-KEY:"):
        attrs = line[len("#EXT-X-KEY:"):]
        if "METHOD=NONE" in attrs:
            cur_key_uri = None
            cur_iv_hex = None
        elif "METHOD=AES-128" in attrs:
            um = re.search(r'URI="([^"]+)"', attrs)
            cur_key_uri = um.group(1) if um else None
            ivm = re.search(r"IV=0x([0-9a-fA-F]+)", attrs)
            cur_iv_hex = ivm.group(1).zfill(32) if ivm else None
        continue
    if line.startswith("#"):
        continue
    if cur_key_uri:
        key_hex = fetch_key_hex(cur_key_uri)
        iv_hex = cur_iv_hex if cur_iv_hex else f"{seq_num:032x}"
        seg_path = os.path.join(segdir, f"seg_{seg_idx:08d}")
        tmp_path = seg_path + ".dec"
        subprocess.check_call([
            "openssl", "enc", "-d", "-aes-128-cbc",
            "-K", key_hex, "-iv", iv_hex,
            "-in", seg_path, "-out", tmp_path,
        ])
        os.replace(tmp_path, seg_path)
        decrypted += 1
    seg_idx += 1
    seq_num += 1

print(f"[hls] decrypted {decrypted} AES-128 segments", flush=True)
PYDEC
  fi

  # concatenate in order
  INIT=""
  grep -q "EXT-X-MAP" "$WORK/playlist.m3u8" && INIT="fmp4"
  : > "$WORK/combined.bin"
  for f in "$SEGDIR"/seg_*; do cat "$f" >> "$WORK/combined.bin"; done
  # Download separate HLS audio track if master playlist declared #EXT-X-MEDIA:TYPE=AUDIO
  HAS_SEP_AUDIO=0
  if [[ -n "${AURL:-}" ]]; then
    echo "[leech] downloading separate audio track ($ALANG)"
    ASEGDIR="$WORK/asegs"
    mkdir -p "$ASEGDIR"
    curl "${curl_flags[@]}" -o "$WORK/audio.m3u8" "$AURL"
    python3 - "$WORK/audio.m3u8" "$AURL" "$WORK/aseglist.txt" <<'PYAS'
import sys, re
doc = open(sys.argv[1]).read()
base = sys.argv[2].rsplit("/", 1)[0] + "/"
segs = []
m = re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc)
if m:
    segs.append(m.group(1))
for line in doc.splitlines():
    line = line.strip()
    if line and not line.startswith("#"):
        segs.append(line)
with open(sys.argv[3], "w") as f:
    for i, u in enumerate(segs):
        absu = u if u.startswith("http") else base + u
        f.write(f"{i:08d}\t{absu}\n")
PYAS
    ANSEG=$(wc -l < "$WORK/aseglist.txt" | tr -d " ")
    echo "[leech] downloading $ANSEG audio segments"
    python3 - "$WORK/aseglist.txt" "$ASEGDIR" "$BROWSER_UA" "$HEADERS_JSON" <<'PYAD'
import sys, subprocess, json, time, random
from concurrent.futures import ThreadPoolExecutor
seglist, segdir, ua, headers_json = sys.argv[1:5]
entries = [tuple(l.rstrip("\n").split("\t", 1)) for l in open(seglist) if l.strip()]
extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() != "user-agent":
            extra += ["-H", f"{k}: {v}"]
except Exception:
    pass
def dl(entry):
    idx, url = entry
    out = f"{segdir}/seg_{idx}"
    cmd = ["curl", "-sS", "--fail", "--connect-timeout", "15", "--max-time", "45", "--retry", "3", "--retry-delay", "2", "--retry-all-errors", "-A", ua] + extra + ["-o", out, url]
    for _ in range(5):
        r = subprocess.run(cmd, capture_output=True)
        if r.returncode == 0:
            return None
        time.sleep(2 + random.random() * 2)
    return f"audio seg {idx} failed"
errs = [e for e in ThreadPoolExecutor(max_workers=10).map(dl, entries) if e]
if errs:
    print(f"[hls-audio] {len(errs)} segments failed", flush=True)
    sys.exit(1)
print(f"[hls-audio] all {len(entries)} audio segments downloaded", flush=True)
PYAD
    if [[ $? -eq 0 ]]; then
      : > "$WORK/audio.bin"
      for f in "$ASEGDIR"/seg_*; do cat "$f" >> "$WORK/audio.bin"; done
      HAS_SEP_AUDIO=1
      echo "[leech] audio concatenated $(du -h "$WORK/audio.bin" | cut -f1)"
    fi
    rm -rf "$ASEGDIR"
  fi

  if [[ "$INIT" == "fmp4" ]]; then
    echo "[leech] fMP4 HLS: remuxing to standard seekable faststart MP4"
    if [[ "$HAS_SEP_AUDIO" == "1" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.bin" -i "$WORK/audio.bin" -map 0:v -map 1:a -c copy -movflags +faststart -metadata:s:a:0 language="${ALANG:-eng}" "$WORK/video.mp4" && rm -f "$WORK/combined.bin" "$WORK/audio.bin"
    else
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.bin" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" && rm -f "$WORK/combined.bin"
    fi
    [[ -f "$WORK/video.mp4" ]] || mv "$WORK/combined.bin" "$WORK/video.mp4"
    echo "[leech] fMP4 HLS: ready $(du -h "$WORK/video.mp4" | cut -f1)"
  else
    mv "$WORK/combined.bin" "$WORK/combined.ts"
    echo "[leech] TS HLS: remuxing locally"
    if [[ "$HAS_SEP_AUDIO" == "1" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -i "$WORK/audio.bin" -map 0:v -map 1:a -c copy -bsf:a aac_adtstoasc -movflags +faststart -metadata:s:a:0 language="${ALANG:-eng}" "$WORK/video.mp4" || ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -i "$WORK/audio.bin" -map 0:v -map 1:a -c copy -movflags +faststart "$WORK/video.mp4"
      rm -f "$WORK/audio.bin"
    else
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0 -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4" || ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0 -c copy -movflags +faststart "$WORK/video.mp4"
    fi
  fi
  rm -rf "$SEGDIR"
else
  if [[ "$PREFETCHED" == "1" ]]; then
    echo "[leech] using prefetched raw.bin ($(stat -c%s "$WORK/raw.bin" 2>/dev/null || echo 0) bytes)"
  else
  echo "[leech] direct download"
  cl_headers=(-sI -L --max-time 15 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    cl_headers+=(-H "${header_args[i+1]}")
  done
  curl "${cl_headers[@]}" "$URL" 2>/dev/null | grep -i '^content-length:' | tail -1 | tr -dc '0-9' > "$WORK/expected_size" || true
  aria_args=(aria2c -x 16 -s 16 -k 8M --max-tries=5 --retry-wait=3
    --file-allocation=none --console-log-level=warn --summary-interval=30
    -d "$WORK" -o raw.bin)
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    aria_args+=(--header="${header_args[i+1]}")
  done
  "${aria_args[@]}" "$URL" || {
    echo "[leech] aria2 failed, trying ffmpeg direct"
    ffmpeg -hide_banner -loglevel warning -y -i "$URL" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$URL" -map 0 -c copy -c:s mov_text -movflags +faststart "$WORK/video.mp4"
  }
  fi
  if [[ -f "$WORK/raw.bin" && ! -f "$WORK/video.mp4" && ! -f "$WORK/video.mkv" ]]; then
    fmt=$(ffprobe -v error -show_entries format=format_name -of default=nw=1:nk=1 "$WORK/raw.bin" 2>/dev/null || echo "")
    echo "[leech] probe format: $fmt"
    if [[ "$fmt" == *matroska* ]]; then
      echo "[leech] mkv source: keeping original container (no remux)"
      mv "$WORK/raw.bin" "$WORK/video.mkv"
    elif [[ "$fmt" == *mov* || "$fmt" == *mp4* ]]; then
      echo "[leech] mp4/mov source: keeping original container (no remux)"
      mv "$WORK/raw.bin" "$WORK/video.mp4"
    else
      echo "[leech] remuxing to mp4"
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/raw.bin" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/raw.bin" -map 0 -c copy -c:s mov_text -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/raw.bin" -map 0:v -map 0:a -c copy -movflags +faststart "$WORK/video.mp4" || {
        echo "[leech] remux failed, keeping original container"
        mv "$WORK/raw.bin" "$WORK/video.mp4"
      }
      rm -f "$WORK/raw.bin"
    fi
  fi
fi

VIDEO="$WORK/video.mp4"
if [[ -f "$WORK/video.mkv" ]]; then VIDEO="$WORK/video.mkv"; echo ".mkv" > "$PARTS/ext"; else echo ".mp4" > "$PARTS/ext"; fi
python3 scripts/progress.py 68 processing 2>/dev/null || true
# sanity: require a valid video file with real content
if [[ ! -f "$VIDEO" || $(stat -c %s "$VIDEO" 2>/dev/null || echo 0) -lt 52428800 ]]; then
  echo "[leech] FATAL: no valid video produced (missing or <50MB)"
  echo "no valid video produced — link junk hoac expired" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || echo "no valid video produced" > /tmp/failure_reason.txt
  exit 8
fi

# Optional Dual-Audio mux (e.g. Vietsub video + Thuyet Minh / Long Tieng audio track)
if [[ -n "${EXTRA_AUDIO_URL:-}" ]]; then
  echo "[leech] Dual-Audio enabled (${EXTRA_AUDIO_LABEL:-Thuyet Minh}): downloading secondary stream..."
  EXTRA_RAW="$WORK/extra_audio_raw.ts"
  rm -rf "$WORK/extra_segs" "$EXTRA_RAW" "$WORK/extra_playlist.m3u8" "$WORK/video_dual.mp4" 2>/dev/null || true
  if curl -sSL --connect-timeout 15 --max-time 30 -A "$BROWSER_UA" "${header_args[@]}" "$EXTRA_AUDIO_URL" -o "$WORK/extra_playlist.m3u8" 2>/dev/null && head -n 5 "$WORK/extra_playlist.m3u8" | grep -q "#EXTM3U"; then
    python3 - "$WORK/extra_playlist.m3u8" "$EXTRA_AUDIO_URL" "$WORK/extra_segs" "$EXTRA_RAW" "$BROWSER_UA" <<'DUALPY' || true
import concurrent.futures, os, subprocess, sys, time, urllib.parse
pl_path, base_url, seg_dir, out_file, ua = sys.argv[1:6]
os.makedirs(seg_dir, exist_ok=True)
def fetch_text(u):
    r = subprocess.run(["curl", "-sSL", "--connect-timeout", "15", "--max-time", "30", "-A", ua, u], capture_output=True)
    return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else ""
txt = open(pl_path, "r", encoding="utf-8", errors="replace").read()
lines = [l.strip() for l in txt.splitlines() if l.strip()]
# If master playlist, pick highest-bandwidth variant
if any(l.startswith("#EXT-X-STREAM-INF") for l in lines):
    best_bw, best_u = -1, None
    for i, l in enumerate(lines):
        if l.startswith("#EXT-X-STREAM-INF") and i + 1 < len(lines):
            bw = 0
            for tok in l.split(","):
                if "BANDWIDTH=" in tok:
                    try: bw = int(tok.split("BANDWIDTH=")[1].split(",")[0])
                    except Exception: pass
            u2 = urllib.parse.urljoin(base_url, lines[i + 1])
            if bw >= best_bw:
                best_bw, best_u = bw, u2
    if best_u:
        base_url = best_u
        txt = fetch_text(best_u)
        lines = [l.strip() for l in txt.splitlines() if l.strip()]
segs = [urllib.parse.urljoin(base_url, l) for l in lines if not l.startswith("#")]
print(f"[leech] dual-audio: downloading {len(segs)} segments", flush=True)
if not segs:
    sys.exit(1)
def dl_one(idx_u):
    idx, u = idx_u
    dst = os.path.join(seg_dir, f"{idx:06d}.ts")
    for attempt in range(4):
        r = subprocess.run(["curl", "-sSLf", "--connect-timeout", "15", "--max-time", "45", "-A", ua, u, "-o", dst], capture_output=True)
        if r.returncode == 0 and os.path.exists(dst) and os.path.getsize(dst) > 0:
            return True
        time.sleep(1.5 * (attempt + 1))
    return False
with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
    results = list(ex.map(dl_one, enumerate(segs)))
ok = sum(1 for x in results if x)
if ok < max(1, int(len(segs) * 0.95)):
    print(f"[leech] dual-audio: too many failed segments ({ok}/{len(segs)}), skipping", flush=True)
    sys.exit(1)
with open(out_file, "wb") as out:
    for i in range(len(segs)):
        p = os.path.join(seg_dir, f"{i:06d}.ts")
        if os.path.exists(p):
            with open(p, "rb") as f:
                out.write(f.read())
print(f"[leech] dual-audio: downloaded {ok}/{len(segs)} segments -> {os.path.getsize(out_file)} bytes", flush=True)
DUALPY
  else
    curl -sSLf --connect-timeout 15 --max-time 600 -A "$BROWSER_UA" "${header_args[@]}" "$EXTRA_AUDIO_URL" -o "$EXTRA_RAW" || true
  fi

  if [[ -f "$EXTRA_RAW" && $(stat -c %s "$EXTRA_RAW" 2>/dev/null || echo 0) -gt 1048576 ]]; then
    DUR1=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$VIDEO" 2>/dev/null || echo 0)
    DUR2=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$EXTRA_RAW" 2>/dev/null || echo 0)
    SYNC_OK=$(python3 -c "
d1, d2 = float('${DUR1:-0}' or 0), float('${DUR2:-0}' or 0)
diff = abs(d1 - d2)
print('yes' if (d1 > 30 and d2 > 30 and diff <= 4.0) else f'no:{d1:.1f}:{d2:.1f}:{diff:.1f}')
")
    if [[ "$SYNC_OK" == "yes" ]]; then
      EXTRA_LABEL="${EXTRA_AUDIO_LABEL:-Thuyet Minh}"
      echo "[leech] Dual-Audio sync OK (${DUR1}s vs ${DUR2}s) — muxing Track 1: $EXTRA_LABEL + Track 2: Original"
      if ffmpeg -hide_banner -loglevel warning -y -i "$VIDEO" -i "$EXTRA_RAW" \
        -map 0:v:0 -map 1:a:0 -map 0:a:0 -map 0:s? \
        -c copy \
        -metadata:s:a:0 language=vie -metadata:s:a:0 "title=$EXTRA_LABEL" \
        -metadata:s:a:1 "title=Original (Vietsub)" \
        -disposition:a:0 default -disposition:a:1 0 \
        -movflags +faststart "$WORK/video_dual.mp4"; then
        if [[ -f "$WORK/video_dual.mp4" && $(stat -c %s "$WORK/video_dual.mp4" 2>/dev/null || echo 0) -gt 52428800 ]]; then
          mv "$WORK/video_dual.mp4" "$VIDEO"
          echo "[leech] Dual-Audio MP4 ready!"
        fi
      else
        echo "[leech] Dual-Audio ffmpeg mux failed, keeping original single-audio video"
      fi
    else
      echo "[leech] Dual-Audio skipped (duration mismatch: $SYNC_OK)"
    fi
  else
    echo "[leech] Dual-Audio skipped (secondary stream unavailable)"
  fi
  rm -rf "$WORK/extra_segs" "$EXTRA_RAW" "$WORK/extra_playlist.m3u8" "$WORK/video_dual.mp4" 2>/dev/null || true
fi

SIZE=$(stat -c%s "$VIDEO")
echo "[leech] final size: $SIZE bytes"

# SKIP_SPLIT=1: leave the whole file for scripts/transcode.py and record its path.
if [[ "${SKIP_SPLIT:-0}" == "1" ]]; then
  echo "$VIDEO" > "$WORK/source_path"
  echo "[leech] source kept for transcoding: $VIDEO"
  exit 0
fi

bash scripts/split.sh "$VIDEO" "$PARTS"
ls -la "$PARTS"
