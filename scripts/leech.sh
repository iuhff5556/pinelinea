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
    LAST_CUR=-1
    while sleep 20; do
      frac=""
      cur_val=0
      if [[ -f "$WORK/expected_size" ]]; then
        exp=$(cat "$WORK/expected_size" 2>/dev/null || echo 0)
        cur=0
        [[ -f "$WORK/raw.bin" ]] && cur=$(stat -c%s "$WORK/raw.bin" 2>/dev/null || echo 0)
        if (( exp > 0 && cur > 0 )); then cur_val=$cur; frac=$(python3 -c "print(min(0.99, $cur/$exp))"); fi
      fi
      if [[ -z "$frac" && -f "$WORK/expected_segs" && -d "$WORK/segs" ]]; then
        exp=$(cat "$WORK/expected_segs" 2>/dev/null || echo 0)
        cur=$(ls "$WORK/segs" 2>/dev/null | wc -l)
        if (( exp > 0 && cur > 0 )); then cur_val=$cur; frac=$(python3 -c "print(min(0.99, $cur/$exp))"); fi
      fi
      if [[ -n "$frac" && "$cur_val" != "$LAST_CUR" ]]; then
        LAST_CUR="$cur_val"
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
# Direct HTTP/2 resolution for NguonC (/proxy/pl/<b64>) right on the GitHub Actions runner:
# Eliminates Cloudflare Worker / legacy HTTP/2 relay 429 rate limits!
if [[ "$URL" == *"nguonc-stremio-addon"* && "$URL" == *"/proxy/pl/"* ]]; then
  NGUONC_RESOLVED=$(python3 - "$URL" <<'PYNC' 2>/dev/null || true
import sys, base64, json, urllib.parse, subprocess
u = sys.argv[1]
b64 = u.split("/proxy/pl/", 1)[1].split("?")[0].split("#")[0]
b64 += "=" * (-len(b64) % 4)
embed = base64.urlsafe_b64decode(b64).decode("utf-8", "ignore").strip()
if not embed.startswith("http"):
    sys.exit(1)
origin = urllib.parse.urlsplit(embed)
origin_str = f"{origin.scheme}://{origin.netloc}"
ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

def post_json(payload):
    out = subprocess.check_output([
        "curl", "-sS", "--max-time", "20", "-X", "POST",
        "-H", f"User-Agent: {ua}",
        "-H", "Content-Type: application/json",
        "-H", f"Origin: {origin_str}",
        "-H", f"Referer: {embed}",
        "-d", json.dumps(payload),
        embed,
    ], timeout=25)
    return json.loads(out.decode("utf-8", "ignore"))

bj = post_json({
    "action": "bootstrap",
    "referrer": "https://phim.nguonc.com/",
    "frame_origins": ["https://phim.nguonc.com"],
    "request_grant": True,
    "playlist_format": "hls",
    "pretty_url": True,
    "path_chunks": True,
    "bootstrap_format": "json",
})
if not bj.get("bootstrap"):
    sys.exit(1)
ij = post_json({
    "action": "issue",
    "bootstrap": bj["bootstrap"],
    "turnstile_response": None,
    "playlist_format": "hls",
    "pretty_url": True,
    "path_chunks": True,
    "frame_origins": ["https://phim.nguonc.com"],
})
pl = ij.get("playlist")
if pl and pl.startswith("http"):
    print(json.dumps({"playlist": pl, "referer": origin_str + "/", "ua": ua}))
PYNC
)
  if [[ -n "$NGUONC_RESOLVED" ]]; then
    NC_PL=$(python3 -c 'import sys,json; print(json.loads(sys.argv[1]).get("playlist",""))' "$NGUONC_RESOLVED" 2>/dev/null || true)
    NC_REF=$(python3 -c 'import sys,json; print(json.loads(sys.argv[1]).get("referer",""))' "$NGUONC_RESOLVED" 2>/dev/null || true)
    NC_UA=$(python3 -c 'import sys,json; print(json.loads(sys.argv[1]).get("ua",""))' "$NGUONC_RESOLVED" 2>/dev/null || true)
    if [[ -n "$NC_PL" ]]; then
      echo "[leech] NguonC direct HTTP/2 resolved on runner (bypassing relay): ${NC_PL:0:90}..."
      URL="$NC_PL"
      [[ -n "$NC_UA" ]] && BROWSER_UA="$NC_UA"
      HEADERS_JSON=$(python3 -c 'import sys,json; h=json.loads(sys.argv[1]) if sys.argv[1] else {}; h["Referer"]=sys.argv[2]; h["User-Agent"]=sys.argv[3]; print(json.dumps(h))' "${HEADERS_JSON:-}" "$NC_REF" "$BROWSER_UA" 2>/dev/null || echo "$HEADERS_JSON")
    fi
  else
    echo "[leech] NguonC direct resolve unavailable — falling back to addon proxy playlist"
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
const { spawn } = require("child_process");
const fs = require("fs");

const targetUrl = process.argv[2];
const chromeBin = process.argv[3];
const outPath = process.argv[4];
const sizePath = process.argv[5];

async function launchChromeTab(sessionNum) {
  let lastErr = "Chrome debug target not ready";
  for (let attempt = 1; attempt <= 3; attempt++) {
    const profDir = `/tmp/abyss_chrome_${Date.now()}_${sessionNum}_${attempt}`;
    const dbgPort = 9300 + ((sessionNum * 17 + attempt * 31 + Math.floor(Math.random() * 200)) % 600);
    let stderrTail = "";
    const chrome = spawn(chromeBin, [
      "--headless=new",
      "--no-sandbox",
      "--disable-setuid-sandbox",
      "--disable-gpu",
      "--disable-dev-shm-usage",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-extensions",
      "--disable-background-networking",
      "--disable-sync",
      "--metrics-recording-only",
      "--disable-blink-features=AutomationControlled",
      "--user-agent=Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
      "--remote-debugging-address=127.0.0.1",
      `--remote-debugging-port=${dbgPort}`,
      "--window-size=1280,720",
      `--user-data-dir=${profDir}`,
      "about:blank",
    ], { stdio: ["ignore", "ignore", "pipe"] });
    if (chrome.stderr) {
      chrome.stderr.on("data", (buf) => {
        stderrTail = (stderrTail + buf.toString()).slice(-400);
      });
    }
    let exited = false;
    chrome.on("exit", () => { exited = true; });

    let tab = null;
    for (let i = 0; i < 100; i++) {
      if (exited) break;
      await new Promise((r) => setTimeout(r, 300));
      try {
        const res = await fetch(`http://127.0.0.1:${dbgPort}/json/list`, { signal: AbortSignal.timeout(1500) });
        if (res.ok) {
          const arr = await res.json();
          tab = arr.find((t) => t.type === "page");
          if (tab && tab.webSocketDebuggerUrl) break;
        }
      } catch {}
    }
    if (tab && tab.webSocketDebuggerUrl) {
      return { chrome, profDir, tab };
    }
    lastErr = `Chrome debug target not ready (attempt ${attempt}/3, exited=${exited}${stderrTail ? ", stderr=" + stderrTail.replace(/\s+/g, " ").trim().slice(-160) : ""})`;
    console.error("[abyss]", lastErr);
    try { chrome.kill("SIGKILL"); } catch {}
    try { fs.rmSync(profDir, { recursive: true, force: true }); } catch {}
    await new Promise((r) => setTimeout(r, 1500));
  }
  throw new Error(lastErr);
}

async function startAbyssSession(sessionNum, preferredLabel) {
  const { chrome, profDir, tab } = await launchChromeTab(sessionNum);

  let ws = null;
  const cleanup = () => {
    try { if (ws) ws.close(); } catch {}
    try { chrome.kill("SIGKILL"); } catch {}
    try { fs.rmSync(profDir, { recursive: true, force: true }); } catch {}
  };

  try {

    ws = new WebSocket(tab.webSocketDebuggerUrl);
    let nextId = 1;
    const pending = new Map();
    const listeners = [];

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && pending.has(msg.id)) {
        const { resolve, reject, timer } = pending.get(msg.id);
        clearTimeout(timer);
        pending.delete(msg.id);
        if (msg.error) reject(new Error(msg.error.message || JSON.stringify(msg.error)));
        else resolve(msg.result);
        return;
      }
      for (const fn of listeners) {
        try { fn(msg); } catch {}
      }
    });

    await new Promise((res, rej) => {
      ws.addEventListener("open", res, { once: true });
      ws.addEventListener("error", () => rej(new Error("CDP ws open error")), { once: true });
    });

    const send = (method, params = {}, sessionId = undefined, timeoutMs = 45000) =>
      new Promise((resolve, reject) => {
        const id = nextId++;
        const timer = setTimeout(() => {
          pending.delete(id);
          reject(new Error(`CDP timeout: ${method}`));
        }, timeoutMs);
        pending.set(id, { resolve, reject, timer });
        const payload = { id, method, params };
        if (sessionId) payload.sessionId = sessionId;
        ws.send(JSON.stringify(payload));
      });

    await send("Page.enable");
    await send("Network.enable");
    await send("Fetch.enable", {
      patterns: [{ urlPattern: "https://clbphimxua.com/__telehub_embed__" }],
    });
    await send("Target.setAutoAttach", {
      autoAttach: true,
      waitForDebuggerOnStart: true,
      flatten: true,
    });

    const embedHtml = `<!doctype html><html><body style="margin:0;background:#000"><iframe src="${targetUrl}" width="1280" height="720" frameborder="0" allowfullscreen></iframe></body></html>`;
    const iframeSids = [];
    let swSid = null;

    listeners.push(async (msg) => {
      if (msg.method === "Fetch.requestPaused") {
        try {
          await send("Fetch.fulfillRequest", {
            requestId: msg.params.requestId,
            responseCode: 200,
            responseHeaders: [{ name: "Content-Type", value: "text/html; charset=utf-8" }],
            body: Buffer.from(embedHtml).toString("base64"),
          });
        } catch {}
        return;
      }
      if (msg.method === "Target.attachedToTarget") {
        const sid = msg.params.sessionId;
        const ti = msg.params.targetInfo || {};
        if (ti.type === "iframe") iframeSids.push(sid);
        if (ti.type === "service_worker" && /abyss|sw\.import/i.test(ti.url || "")) {
          swSid = sid;
          try {
            await send("Runtime.evaluate", {
              expression: `(() => {
                const origAdd = self.addEventListener.bind(self);
                self.__origFetchHandler = null;
                self.__lastClientId = "";
                self.__lastVideoUrl = "";
                self.addEventListener = function(type, listener, opts) {
                  if (type === "fetch" && !self.__origFetchHandler) {
                    self.__origFetchHandler = listener;
                    const wrapped = function(event) {
                      if (event && event.clientId) self.__lastClientId = event.clientId;
                      const u = event && event.request && event.request.url || "";
                      if (/storage\.googleapis\.com|mediastorage|\.mp4/i.test(u)) {
                        self.__lastVideoUrl = u;
                      }
                      return listener.call(this, event);
                    };
                    return origAdd(type, wrapped, opts);
                  }
                  return origAdd(type, listener, opts);
                };
              })()`,
            }, sid);
          } catch {}
        }
        try {
          await send("Target.setAutoAttach", {
            autoAttach: true,
            waitForDebuggerOnStart: true,
            flatten: true,
          }, sid);
          await send("Runtime.runIfWaitingForDebugger", {}, sid);
        } catch {}
      }
    });

    await send("Page.navigate", { url: "https://clbphimxua.com/__telehub_embed__" });
    await new Promise((r) => setTimeout(r, 4500));

    // Click center to initialize player & Service Worker
    await send("Input.dispatchMouseEvent", { type: "mousePressed", x: 640, y: 360, button: "left", clickCount: 1 });
    await send("Input.dispatchMouseEvent", { type: "mouseReleased", x: 640, y: 360, button: "left", clickCount: 1 });

    // Poll iframe for videojs + settingsMenu().levels(), then switch to HIGHEST quality
    let picked = null;
    for (let attempt = 0; attempt < 20 && !picked; attempt++) {
      await new Promise((r) => setTimeout(r, 1000));
      for (const sid of iframeSids) {
        const r = await send("Runtime.evaluate", {
          awaitPromise: true,
          returnByValue: true,
          expression: `(async () => {
            if (!window.videojs) return null;
            const players = window.videojs.getAllPlayers();
            if (!players || !players.length) return null;
            const p = players[0];
            const sm = p.settingsMenu && p.settingsMenu();
            if (!sm) return null;
            const lvls = (typeof sm.levels === "function" ? sm.levels() : sm.levels) || [];
            if (!lvls.length) return null;
            const want = ${JSON.stringify(preferredLabel || "")};
            const score = (x) => {
              const h = Number(x && x.height) || 0;
              if (h > 0) return h;
              const m = String((x && (x.label || x.name)) || x || "").match(/(\\d{3,4})/);
              return m ? parseInt(m[1], 10) : 0;
            };
            const hasReady = lvls.some((x) => x && x.ready !== false);
            let bestIdx = -1, bestScore = -1, bestItem = null;
            lvls.forEach((x, i) => {
              if (hasReady && x && x.ready === false) return;
              if (want && String(x && x.label || "") === want) {
                bestIdx = i; bestScore = 99999; bestItem = x; return;
              }
              const sc = score(x);
              if (sc > bestScore) { bestScore = sc; bestIdx = i; bestItem = x; }
            });
            if (bestIdx >= 0) {
              if (typeof sm.pickLevel === "function") sm.pickLevel(bestIdx);
              else if (typeof sm.setQuality === "function") sm.setQuality(bestItem.label || bestIdx);
            }
            let src = "";
            for (let i = 0; i < 32; i++) {
              await new Promise((r) => setTimeout(r, 250));
              const q = typeof sm.quality === "function" ? sm.quality() : sm.quality;
              src = (q && q.src) || (p.currentSrc && p.currentSrc()) || "";
              if (bestItem && bestItem.label && src.includes("/" + bestItem.label + "/")) break;
            }
            try { p.pause(); } catch {}
            return {
              levels: lvls.map((l) => l.label || String(l.height || "")),
              label: (bestItem && bestItem.label) || "",
              height: bestScore === 99999 ? score(bestItem) : bestScore,
              src,
            };
          })()`,
        }, sid, 25000).catch(() => null);
        if (r && r.result && r.result.value && r.result.value.src) {
          picked = r.result.value;
          break;
        }
      }
      if (attempt === 6 && !picked) {
        // Second click in case first click hit overlay/ad
        await send("Input.dispatchMouseEvent", { type: "mousePressed", x: 640, y: 360, button: "left", clickCount: 1 }).catch(() => {});
        await send("Input.dispatchMouseEvent", { type: "mouseReleased", x: 640, y: 360, button: "left", clickCount: 1 }).catch(() => {});
      }
    }

    if (!swSid) throw new Error("Abyss Service Worker not attached");

    let streamUrl = picked && picked.src ? picked.src : "";
    if (!streamUrl) {
      const fb = await send("Runtime.evaluate", { returnByValue: true, expression: "self.__lastVideoUrl || ''" }, swSid, 10000);
      streamUrl = (fb && fb.result && fb.result.value) || "";
    }
    if (!streamUrl) throw new Error("Failed to capture Abyss video stream URL");

    // Probe bytes=0-1 through Service Worker to confirm 206 + exact totalSize
    const probeRes = await send("Runtime.evaluate", {
      awaitPromise: true,
      returnByValue: true,
      expression: `(async () => {
        if (!self.__origFetchHandler) return { ok: false, err: "no SW fetch handler" };
        let rp = null;
        const req = new Request(${JSON.stringify(streamUrl)}, { headers: { Range: "bytes=0-1" } });
        self.__origFetchHandler({
          request: req,
          clientId: self.__lastClientId || "",
          respondWith: (p) => { rp = Promise.resolve(p); },
          waitUntil: () => {},
        });
        const resp = await Promise.race([
          rp,
          new Promise((_, rej) => setTimeout(() => rej(new Error("SW probe timeout")), 20000)),
        ]);
        if (!resp || (resp.status !== 200 && resp.status !== 206)) {
          return { ok: false, err: "HTTP " + (resp && resp.status) };
        }
        const cr = resp.headers.get("content-range") || "";
        const cl = resp.headers.get("content-length") || "";
        try { if (resp.body) resp.body.cancel(); } catch {}
        return { ok: true, status: resp.status, cr, cl };
      })()`,
    }, swSid, 25000);

    const pv = probeRes && probeRes.result && probeRes.result.value;
    if (!pv || !pv.ok) throw new Error("SW probe failed: " + JSON.stringify(pv));

    let totalSize = 0;
    const crMatch = String(pv.cr || "").match(/\/(\d+)$/);
    if (crMatch) totalSize = parseInt(crMatch[1], 10);
    if (!totalSize) {
      const hashMatch = streamUrl.match(/#mp4\/chunk\/\d+\/(\d+)\//);
      if (hashMatch) totalSize = parseInt(hashMatch[1], 10);
    }
    if (!totalSize) totalSize = parseInt(pv.cl || "0", 10);
    if (!totalSize) throw new Error("Could not determine total MP4 size");

    return {
      swSid,
      send,
      cleanup,
      streamUrl,
      totalSize,
      label: (picked && picked.label) || "unknown",
      levels: (picked && picked.levels) || [],
    };
  } catch (err) {
    cleanup();
    throw err;
  }
}

(async () => {
  const CHUNK = 2 * 1024 * 1024; // 2 MiB matches Abyss native chunk alignment
  const WORKERS = 4; // 4 parallel Range streams to overcome Abyss per-connection ~200 KB/s throttle
  const MAX_SESSIONS = 20;
  let totalSize = 0;
  let chosenLabel = "";
  let sessionCount = 0;
  let sess = null;
  let fd = null;
  let downloadedBytes = 0;
  let lastLoggedBucket = 0;
  const queue = [];

  async function fetchRange(activeSess, start, end) {
    const res = await activeSess.send("Runtime.evaluate", {
      awaitPromise: true,
      returnByValue: true,
      expression: `(async () => {
        let rp = null;
        const req = new Request(${JSON.stringify(activeSess.streamUrl)}, {
          headers: { Range: "bytes=${start}-${end}" }
        });
        self.__origFetchHandler({
          request: req,
          clientId: self.__lastClientId || "",
          respondWith: (p) => { rp = Promise.resolve(p); },
          waitUntil: () => {},
        });
        const resp = await Promise.race([
          rp,
          new Promise((_, rej) => setTimeout(() => rej(new Error("SW header timeout")), 25000)),
        ]);
        if (!resp || (resp.status !== 200 && resp.status !== 206)) {
          return { ok: false, err: "HTTP " + (resp && resp.status) };
        }
        const reader = resp.body.getReader();
        const parts = [];
        let total = 0;
        const deadline = Date.now() + 50000;
        while (Date.now() < deadline) {
          const step = await Promise.race([
            reader.read(),
            new Promise((r) => setTimeout(() => r({ __idle: true }), 15000)),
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
      })()`,
    }, activeSess.swSid, 60000);
    return res && res.result && res.result.value;
  }

  try {
    fd = fs.openSync(outPath, "w");
    while (totalSize === 0 || queue.length > 0) {
      if (!sess) {
        sessionCount++;
        if (sessionCount > MAX_SESSIONS) {
          throw new Error(`Exceeded max ${MAX_SESSIONS} Chrome/SW sessions at ${downloadedBytes}/${totalSize}`);
        }
        if (sessionCount > 1) {
          console.log(`[abyss] Refreshing Chrome/SW session #${sessionCount} — resuming ${chosenLabel} (${(downloadedBytes / 1048576).toFixed(1)}/${(totalSize / 1048576).toFixed(1)} MiB)...`);
        }
        sess = await startAbyssSession(sessionCount, chosenLabel);
        if (!totalSize) {
          totalSize = sess.totalSize;
          chosenLabel = sess.label;
          if (sizePath) { try { fs.writeFileSync(sizePath, String(totalSize)); } catch {} }
          // Pre-allocate sparse file & enqueue all 2 MiB ranges
          for (let off = 0; off < totalSize; off += CHUNK) {
            queue.push({ start: off, end: Math.min(off + CHUNK - 1, totalSize - 1) });
          }
          console.log(`[abyss] Levels: [${(sess.levels || []).join(", ")}] -> Selected HIGHEST: ${chosenLabel} (${(totalSize / 1048576).toFixed(1)} MiB) — streaming with ${WORKERS} parallel workers...`);
        } else if (sess.totalSize !== totalSize) {
          throw new Error(`Resumed stream size mismatch: expected ${totalSize}, got ${sess.totalSize}`);
        }
      }

      let sessionBroken = false;
      const activeSess = sess;
      const tStart = Date.now();

      async function worker() {
        while (!sessionBroken && queue.length > 0) {
          const item = queue.shift();
          if (!item) break;
          let gotBytes = 0;
          for (let retry = 0; retry < 3; retry++) {
            if (sessionBroken) break;
            try {
              const val = await fetchRange(activeSess, item.start, item.end);
              if (val && val.ok && val.b64) {
                const buf = Buffer.from(val.b64, "base64");
                fs.writeSync(fd, buf, 0, buf.length, item.start);
                gotBytes = buf.length;
                break;
              }
              console.error(`[abyss] chunk ${item.start}-${item.end} retry ${retry + 1}:`, JSON.stringify(val));
            } catch (err) {
              console.error(`[abyss] chunk ${item.start}-${item.end} retry ${retry + 1} err:`, err.message);
            }
            await new Promise((r) => setTimeout(r, 1200 * (retry + 1)));
          }
          if (gotBytes === 0) {
            queue.unshift(item);
            sessionBroken = true;
            break;
          }
          const expected = item.end - item.start + 1;
          if (gotBytes < expected) {
            // Re-enqueue remaining tail of partial chunk
            queue.unshift({ start: item.start + gotBytes, end: item.end });
          }
          downloadedBytes += gotBytes;
          const bucket = Math.floor((downloadedBytes / totalSize) * 20);
          if (bucket > lastLoggedBucket || downloadedBytes >= totalSize) {
            lastLoggedBucket = bucket;
            const pct = Math.min(100, Math.round((downloadedBytes / totalSize) * 100));
            const dt = Math.max(1, (Date.now() - tStart) / 1000);
            console.log(`[abyss] Downloaded ${(downloadedBytes / 1048576).toFixed(1)} / ${(totalSize / 1048576).toFixed(1)} MiB (${pct}%)`);
          }
        }
      }

      await Promise.all(Array.from({ length: WORKERS }, worker));

      if (sessionBroken && queue.length > 0) {
        try { sess.cleanup(); } catch {}
        sess = null;
        await new Promise((r) => setTimeout(r, 2000));
      }
    }
    console.log(`[abyss] Complete! Written ${downloadedBytes} bytes (${chosenLabel}) across ${sessionCount} session(s)`);
  } catch (err) {
    console.error("[abyss] Aborting:", err.message || err);
    process.exitCode = 3;
  } finally {
    if (fd !== null) { try { fs.closeSync(fd); } catch {} }
    if (sess) { try { sess.cleanup(); } catch {} }
  }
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
elif [[ "$lower_url" == *"/proxy/pl/"* || "$lower_url" == *"/pl/"* ]]; then
  echo "[leech] proxy playlist path detected — forcing HLS mode"
  IS_HLS=1
elif [[ "$lower_url" != *.mp4 && "$lower_url" != *.mkv && "$lower_url" != *.avi && "$lower_url" != *.mov && "$lower_url" != *.ts && "$lower_url" != *.webm ]]; then
  # unknown extension: probe Content-Type and body for HLS playlist signature (#EXTM3U)
  probe_headers=(-s -L --max-time 25 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    probe_headers+=(-H "${header_args[i+1]}")
  done
  ct=$(curl -I "${probe_headers[@]}" "$URL" 2>/dev/null | grep -i '^content-type:' | tail -1 | tr '[:upper:]' '[:lower:]' || true)
  if [[ "$ct" == *"mpegurl"* || "$ct" == *"m3u8"* ]]; then
    echo "[leech] content-type probe: HLS playlist detected ($ct)"
    IS_HLS=1
  else
    sig=$(curl "${probe_headers[@]}" -r 0-256 "$URL" 2>/dev/null | head -c 256 || true)
    if [[ "$sig" == *"#EXTM3U"* ]]; then
      echo "[leech] content-probe: HLS playlist detected (no .m3u8 extension)"
      IS_HLS=1
    fi
  fi
fi

if [[ "$IS_HLS" != "1" ]] && [[ -n "${MOVY_WARM:-}" ]]; then
  echo "[leech] Movy /pl/ playlist detected — forcing HLS mode"
  IS_HLS=1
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
  for _pt in 1 2 3; do
    if curl "${curl_flags[@]}" -o "$WORK/playlist.m3u8" "$URL" && grep -q "#EXTM3U" "$WORK/playlist.m3u8"; then
      break
    fi
    if [[ -n "${MOVY_WARM:-}" ]]; then
      echo "[leech] Playlist 404 retry $_pt/3 — re-warming Movy edge cache..."
      curl -sS --max-time 25 "$MOVY_WARM" >/dev/null || true
    fi
    sleep 2
  done
  grep -q "#EXTM3U" "$WORK/playlist.m3u8" || { echo "[leech] Failed to fetch HLS playlist"; exit 22; }
  # if master playlist, pick highest-bandwidth variant
  if grep -q "EXT-X-STREAM-INF" "$WORK/playlist.m3u8"; then
    VURL=$(python3 - "$WORK/playlist.m3u8" "$URL" <<'PYV'
import sys, re
from urllib.parse import urljoin
doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
best, best_bw = None, -1
lines = [l.strip() for l in doc.splitlines() if l.strip()]
for i, l in enumerate(lines):
    if l.startswith("#EXT-X-STREAM-INF"):
        bw = int((re.search(r"BANDWIDTH=(\d+)", l) or re.search(r"BANDWIDTH=(0)", l)).group(1))
        url = lines[i+1] if i+1 < len(lines) else ""
        if url and bw > best_bw:
            best, best_bw = url, bw
if best:
    best = urljoin(base_url, best)
print(best or "")
PYV
)
    AUDIO_TRACKS=$(python3 - "$WORK/playlist.m3u8" "$URL" "${ORIG_LANG:-}" <<'PYA'
import sys, re
from urllib.parse import urljoin

doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
orig_lang = (sys.argv[3] or "").strip().lower()

# Normalize ISO-639-1 / ISO-639-2 / common names to canonical 3-letter ISO-639-2 codes
ISO_MAP = {
    "ko": "kor", "kor": "kor", "korean": "kor",
    "ja": "jpn", "jp": "jpn", "jpn": "jpn", "japanese": "jpn",
    "zh": "zho", "cn": "zho", "zh-cn": "zho", "zh-tw": "zho", "zho": "zho", "chi": "zho", "cmn": "zho", "yue": "zho", "chinese": "zho", "mandarin": "zho", "cantonese": "zho",
    "en": "eng", "eng": "eng", "en-us": "eng", "en-gb": "eng", "english": "eng",
    "vi": "vie", "vn": "vie", "vie": "vie", "vietnamese": "vie",
    "fr": "fra", "fra": "fra", "fre": "fra", "french": "fra",
    "es": "spa", "spa": "spa", "spanish": "spa",
    "de": "deu", "deu": "deu", "ger": "deu", "german": "deu",
    "th": "tha", "tha": "tha", "thai": "tha",
    "it": "ita", "ita": "ita", "italian": "ita",
    "pt": "por", "por": "por", "portuguese": "por",
    "ru": "rus", "rus": "rus", "russian": "rus",
    "hi": "hin", "hin": "hin", "hindi": "hin",
    "id": "ind", "ind": "ind", "indonesian": "ind",
    "tr": "tur", "tur": "tur", "turkish": "tur",
}
def norm_lang(code, name=""):
    c = (code or "").strip().lower()
    if c in ISO_MAP:
        return ISO_MAP[c]
    if "-" in c and c.split("-")[0] in ISO_MAP:
        return ISO_MAP[c.split("-")[0]]
    n = (name or "").strip().lower()
    for k, v in ISO_MAP.items():
        if len(k) >= 3 and re.search(r'\b' + re.escape(k) + r'\b', n):
            return v
    return c[:3] if len(c) >= 2 else "und"

want_orig = norm_lang(orig_lang) if orig_lang else ""
cands = []
seen_uris = set()
for idx, line in enumerate(doc.splitlines()):
    line = line.strip()
    if line.startswith("#EXT-X-MEDIA:") and "TYPE=AUDIO" in line:
        um = re.search(r'URI="([^"]+)"', line)
        if not um:
            continue
        uri = urljoin(base_url, um.group(1))
        if uri in seen_uris:
            continue
        seen_uris.add(uri)
        lm = re.search(r'LANGUAGE="([^"]+)"', line)
        nm = re.search(r'NAME="([^"]+)"', line)
        raw_lang = (lm.group(1) if lm else "und").strip()
        name = (nm.group(1) if nm else raw_lang).strip()
        iso3 = norm_lang(raw_lang, name)
        is_def = "DEFAULT=YES" in line
        is_orig_label = "original" in name.lower() or "orig" in name.lower()
        is_ad = "audio description" in name.lower() or "descriptive" in name.lower() or "commentary" in name.lower()
        # Primary score: TMDB original_language wins decisively over DEFAULT=YES (which sources often put on English dub!)
        score = 0
        if want_orig and iso3 == want_orig:
            score += 500
        if is_orig_label:
            score += 150
        if is_def:
            score += 80
        if is_ad:
            score -= 300
        cands.append((score, -idx, iso3, name, uri))

cands.sort(key=lambda x: (-x[0], -x[1]))
picked = []
if cands:
    primary = cands[0]
    picked.append(("1", primary[2], primary[3], primary[4]))
    # Secondary track: if primary is NOT English and playlist also has an English track, include English as Track 2!
    if primary[2] != "eng":
        eng_cands = [c for c in cands[1:] if c[2] == "eng" and c[4] != primary[4]]
        if eng_cands:
            sec = eng_cands[0]
            picked.append(("2", sec[2], sec[3], sec[4]))
for row in picked:
    print("\t".join(row))
PYA
)
    ALANG=$(printf "%s\n" "$AUDIO_TRACKS" | awk -F'\t' '$1=="1"{print $2; exit}')
    ANAME=$(printf "%s\n" "$AUDIO_TRACKS" | awk -F'\t' '$1=="1"{print $3; exit}')
    AURL=$(printf "%s\n" "$AUDIO_TRACKS" | awk -F'\t' '$1=="1"{print $4; exit}')
    ALANG2=$(printf "%s\n" "$AUDIO_TRACKS" | awk -F'\t' '$1=="2"{print $2; exit}')
    ANAME2=$(printf "%s\n" "$AUDIO_TRACKS" | awk -F'\t' '$1=="2"{print $3; exit}')
    AURL2=$(printf "%s\n" "$AUDIO_TRACKS" | awk -F'\t' '$1=="2"{print $4; exit}')
    echo "[leech] master playlist, variant: $VURL"
    [[ -n "$AURL" ]] && echo "[leech] separate audio track #1 (default, $ALANG / $ANAME): $AURL"
    [[ -n "$AURL2" ]] && echo "[leech] separate audio track #2 ($ALANG2 / $ANAME2): $AURL2"
    curl "${curl_flags[@]}" -o "$WORK/playlist.m3u8" "$VURL"
    URL="$VURL"
  fi
  # build ordered segment list: EXT-X-MAP init first, then media segs
  python3 - "$WORK/playlist.m3u8" "$URL" "$WORK/seglist.txt" <<'PYS'
import sys, re
from urllib.parse import urljoin
doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
segs = []
m = re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc)
if m:
    segs.append(m.group(1))
for line in doc.splitlines():
    line = line.strip()
    if line and not line.startswith("#"):
        segs.append(line)
def absu(u):
    return urljoin(base_url, u)
with open(sys.argv[3], "w") as f:
    for i, u in enumerate(segs):
        f.write(f"{i:08d}\t{absu(u)}\n")
PYS
  NSEG=$(wc -l < "$WORK/seglist.txt" | tr -d ' ')
  echo "[leech] downloading $NSEG segments"
  echo "$NSEG" > "$WORK/expected_segs"
  python3 - "$WORK/seglist.txt" "$SEGDIR" "$BROWSER_UA" "$HEADERS_JSON" "$URL" "${MOVY_WARM:-}" <<'PYD' || { echo "[leech] segment download failed"; exit 8; }
import sys, os, re, subprocess, json, time, random, threading
from concurrent.futures import ThreadPoolExecutor

seglist, segdir, ua, headers_json = sys.argv[1:5]
playlist_url = sys.argv[5] if len(sys.argv) > 5 else ""
movy_warm = sys.argv[6] if len(sys.argv) > 6 else ""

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

is_movy = ("movy" in playlist_url.lower()) or bool(movy_warm)
is_kkphim = "kkphim-stremio-addon" in playlist_url.lower()

# Fast 5-point HEAD pre-flight probe for Movy: detect expired/403 upstream origin in 3s instead of burning 15m!
if is_movy and len(entries) >= 20:
    sample_idxs = [0, len(entries)//4, len(entries)//2, (3*len(entries))//4, len(entries)-1]
    dead = 0
    for si in sample_idxs:
        r = subprocess.run(
            ["curl", "-sS", "-I", "--max-time", "8", "-o", "/dev/null", "-w", "%{http_code}", "-A", ua] + extra + [entries[si][1]],
            capture_output=True
        )
        code = r.stdout.decode("utf-8", "ignore").strip()
        if code in ("403", "404", "410"):
            dead += 1
    if dead >= 2:
        print(f"[hls] Movy upstream CDN segments expired/403 ({dead}/5 sampled segments dead) — aborting in 3s to free slot!", flush=True)
        sys.exit(1)

state_lock = threading.Lock()
rate_limit_until = [0.0]
consec_fail = [0]
last_ok_ts = [time.time()]
circuit_open = [False]
MAX_CONSEC_FAIL = 10
STALL_TIMEOUT_SEC = 180

def note_ok():
    with state_lock:
        consec_fail[0] = 0
        last_ok_ts[0] = time.time()

def note_failure(is_rate_limit=False):
    with state_lock:
        consec_fail[0] += 1
        if is_rate_limit:
            rate_limit_until[0] = max(rate_limit_until[0], time.time() + 4)
        if consec_fail[0] >= MAX_CONSEC_FAIL or (time.time() - last_ok_ts[0]) > STALL_TIMEOUT_SEC:
            circuit_open[0] = True

def wait_gate():
    while True:
        with state_lock:
            if circuit_open[0]:
                return False
            rem = rate_limit_until[0] - time.time()
        if rem <= 0:
            return True
        time.sleep(min(rem, 3) + random.random() * 0.4)

def dl(entry, retries=3):
    idx, url = entry
    out = f"{segdir}/seg_{idx}"
    if os.path.exists(out) and os.path.getsize(out) > 0:
        return None
    cmd = ["curl", "-sS", "--fail", "--connect-timeout", "12", "--max-time", "30",
           "--retry", "1", "--retry-delay", "1",
           "-A", ua] + extra + ["-o", out, url]
    last_err = ""
    for attempt in range(retries):
        if not wait_gate():
            return (idx, "circuit_open")
        r = subprocess.run(cmd, capture_output=True)
        if r.returncode == 0 and os.path.exists(out) and os.path.getsize(out) > 0:
            note_ok()
            return None
        last_err = r.stderr.decode("utf-8", "ignore")
        is_rl = (" 403" in last_err or " 502" in last_err or " 429" in last_err)
        note_failure(is_rl)
        if circuit_open[0]:
            return (idx, f"circuit_open ({last_err[:80]})")
        time.sleep((2.5 if is_rl else 1.5) + random.random())
    return (idx, f"seg {idx} failed: {last_err[:120]}")

def refresh_playlist_urls():
    if not playlist_url:
        return {}
    if movy_warm:
        subprocess.run(["curl", "-sS", "--max-time", "20", "-A", ua, movy_warm],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1.5)
    r = subprocess.run(["curl", "-sS", "--fail", "--max-time", "20", "-A", ua] + extra + [playlist_url],
                       capture_output=True)
    if r.returncode != 0:
        return {}
    doc = r.stdout.decode("utf-8", "ignore")
    base = playlist_url.rsplit("/", 1)[0] + "/"
    origin = "/".join(playlist_url.split("/")[:3])
    def absu(u):
        if u.startswith("http"):
            return u
        if u.startswith("/"):
            return origin + u
        return base + u
    segs = []
    m_map = re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc)
    if m_map:
        segs.append(absu(m_map.group(1)))
    for ln in doc.splitlines():
        ln = ln.strip()
        if not ln or ln.startswith("#"):
            continue
        segs.append(absu(ln))
    return {f"{i:08d}": u for i, u in enumerate(segs)}

workers = 4 if is_kkphim else (6 if is_movy else 18)

def run_pass(todo, w):
    with state_lock:
        consec_fail[0] = 0
        last_ok_ts[0] = time.time()
        circuit_open[0] = False
        rate_limit_until[0] = 0.0
    failed = {}
    done = 0
    with ThreadPoolExecutor(max_workers=w) as ex:
        for res in ex.map(lambda e: dl(e, retries=3), todo):
            done += 1
            if res:
                failed[res[0]] = res[1]
            if done % 100 == 0 or done == len(todo):
                print(f"[hls] {done}/{len(todo)}", flush=True)
    return failed

failed = run_pass(entries, workers)

for rnd in range(1, 3):
    if not failed:
        break
    print(f"[hls] recovery round {rnd}/2 for {len(failed)} failed segment(s) — refreshing playlist...", flush=True)
    time.sleep(3 * rnd)
    fresh_map = refresh_playlist_urls()
    url_map = dict(entries)
    retry_list = [(idx, fresh_map.get(idx, url_map[idx])) for idx in sorted(failed.keys())]
    before = len(failed)
    failed = run_pass(retry_list, 3)
    if len(failed) == before:
        print(f"[hls] aborting early: 0 progress after playlist refresh ({len(failed)} failed)", flush=True)
        break

if failed:
    max_skip = min(3, max(1, len(entries) // 100))
    if len(failed) <= max_skip and len(entries) >= 50:
        print(f"[hls] WARNING: skipping {len(failed)}/{len(entries)} permanently 403 upstream segment(s): {list(failed.keys())}", flush=True)
        for idx in failed:
            p = f"{segdir}/seg_{idx}"
            if os.path.exists(p):
                os.remove(p)
    else:
        print("\n".join(list(failed.values())[:5]))
        print(f"[hls] {len(failed)} segments failed — aborting cleanly to free slot")
        sys.exit(1)

print(f"[hls] downloaded {len(entries) - len(failed)}/{len(entries)} segments")
PYD

  # decrypt AES-128 HLS segments if playlist uses #EXT-X-KEY:METHOD=AES-128
  if grep -q "METHOD=AES-128" "$WORK/playlist.m3u8"; then
    echo "[leech] AES-128 HLS detected: decrypting segments"
    python3 - "$WORK/playlist.m3u8" "$URL" "$SEGDIR" "$BROWSER_UA" "$HEADERS_JSON" <<'PYDEC' || { echo "[leech] AES-128 decrypt failed"; exit 9; }
import sys, re, json, subprocess, os
from urllib.parse import urljoin

pl_path, base_url, segdir, ua, headers_json = sys.argv[1:6]
doc = open(pl_path).read()

extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() == "user-agent":
            continue
        extra += ["-H", f"{k}: {v}"]
except Exception:
    pass

def absu(u):
    return urljoin(base_url, u)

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
map_decrypted = False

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
    # RFC 8216 §4.3.2.5: if #EXT-X-KEY appears BEFORE #EXT-X-MAP, the init segment (seg_00000000) is ALSO encrypted!
    if line.startswith("#EXT-X-MAP:") and has_map and not map_decrypted:
        if cur_key_uri:
            key_hex = fetch_key_hex(cur_key_uri)
            iv_hex = cur_iv_hex if cur_iv_hex else f"{media_seq:032x}"
            init_path = os.path.join(segdir, "seg_00000000")
            if os.path.exists(init_path):
                tmp_path = init_path + ".dec"
                subprocess.check_call([
                    "openssl", "enc", "-d", "-aes-128-cbc",
                    "-K", key_hex, "-iv", iv_hex,
                    "-in", init_path, "-out", tmp_path,
                ])
                os.replace(tmp_path, init_path)
                decrypted += 1
        map_decrypted = True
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

  # concatenate in order (strip disguised image headers like WebP/PNG/JPEG/GIF before MPEG-TS 0x47 sync)
  INIT=""
  grep -q "EXT-X-MAP" "$WORK/playlist.m3u8" && INIT="fmp4"
  if [[ "$INIT" != "fmp4" ]]; then
    python3 - "$SEGDIR" "$WORK/combined.bin" <<'PYCAT'
import sys, os, glob

segdir, out_path = sys.argv[1], sys.argv[2]
files = sorted(glob.glob(os.path.join(segdir, "seg_*")))
stripped_count = 0
stripped_bytes = 0

def find_ts_offset(buf):
    n = len(buf)
    if n >= 377 and buf[0] == 0x47 and buf[188] == 0x47 and buf[376] == 0x47:
        return 0
    if n >= 189 and buf[0] == 0x47 and buf[188] == 0x47:
        return 0
    limit = min(n - 377, 65536)
    pos = 0
    while pos <= limit:
        idx = buf.find(b"\x47", pos, limit + 1)
        if idx < 0:
            break
        if buf[idx + 188] == 0x47 and buf[idx + 376] == 0x47:
            return idx
        pos = idx + 1
    limit2 = min(n - 189, 65536)
    pos = 0
    while pos <= limit2:
        idx = buf.find(b"\x47", pos, limit2 + 1)
        if idx < 0:
            break
        if buf[idx + 188] == 0x47:
            return idx
        pos = idx + 1
    return 0

with open(out_path, "wb") as out:
    for fp in files:
        with open(fp, "rb") as f:
            data = f.read()
        if not data:
            continue
        off = find_ts_offset(data)
        if off > 0:
            stripped_count += 1
            stripped_bytes += off
            out.write(data[off:])
        else:
            out.write(data)

if stripped_count > 0:
    print(f"[leech] stripped disguised non-TS header (e.g. WebP/PNG/JPEG) from {stripped_count}/{len(files)} segments ({stripped_bytes} bytes)", flush=True)
PYCAT
  else
    : > "$WORK/combined.bin"
    for f in "$SEGDIR"/seg_*; do cat "$f" >> "$WORK/combined.bin"; done
  fi
  # Download separate HLS audio track(s): Track #1 (Original/Default) + optional Track #2 (English)
  dl_hls_audio() {
    local track_url="$1"
    local track_label="$2"
    local out_bin="$3"
    local pl_file="$WORK/audio_${track_label}.m3u8"
    local list_file="$WORK/aseglist_${track_label}.txt"
    local segdir="$WORK/asegs_${track_label}"
    mkdir -p "$segdir"
    curl "${curl_flags[@]}" -o "$pl_file" "$track_url"
    python3 - "$pl_file" "$track_url" "$list_file" <<'PYAS'
import sys, re
from urllib.parse import urljoin
doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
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
        absu = urljoin(base_url, u)
        f.write(f"{i:08d}\t{absu}\n")
PYAS
    local nseg
    nseg=$(wc -l < "$list_file" | tr -d " ")
    echo "[leech] downloading $nseg audio segments ($track_label)"
    python3 - "$list_file" "$segdir" "$BROWSER_UA" "$HEADERS_JSON" <<'PYAD'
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
errs = [e for e in ThreadPoolExecutor(max_workers=16).map(dl, entries) if e]
if errs:
    print(f"[hls-audio] {len(errs)} segments failed", flush=True)
    sys.exit(1)
print(f"[hls-audio] all {len(entries)} audio segments downloaded", flush=True)
PYAD
    if [[ $? -ne 0 ]]; then
      rm -rf "$segdir"
      return 1
    fi
    if grep -q "METHOD=AES-128" "$pl_file"; then
      echo "[leech] AES-128 separate audio HLS detected ($track_label): decrypting"
      python3 - "$pl_file" "$track_url" "$segdir" "$BROWSER_UA" "$HEADERS_JSON" <<'PYADEC' || { rm -rf "$segdir"; return 1; }
import sys, os, re, json, subprocess
from urllib.parse import urljoin
pl_path, base_url, segdir, ua, headers_json = sys.argv[1:6]
doc = open(pl_path).read()
extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() != "user-agent":
            extra += ["-H", f"{k}: {v}"]
except Exception:
    pass
key_cache = {}
def fetch_key_hex(uri):
    u = urljoin(base_url, uri)
    if u not in key_cache:
        cmd = ["curl", "-sS", "--fail", "--connect-timeout", "15", "--max-time", "30", "--retry", "3", "-A", ua] + extra + [u]
        kb = subprocess.check_output(cmd)
        if len(kb) != 16:
            raise RuntimeError(f"invalid AES-128 audio key length {len(kb)} from {u}")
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
map_decrypted = False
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
    if line.startswith("#EXT-X-MAP:") and has_map and not map_decrypted:
        if cur_key_uri:
            key_hex = fetch_key_hex(cur_key_uri)
            iv_hex = cur_iv_hex if cur_iv_hex else f"{media_seq:032x}"
            init_path = os.path.join(segdir, "seg_00000000")
            if os.path.exists(init_path):
                tmp_path = init_path + ".dec"
                subprocess.check_call(["openssl", "enc", "-d", "-aes-128-cbc", "-K", key_hex, "-iv", iv_hex, "-in", init_path, "-out", tmp_path])
                os.replace(tmp_path, init_path)
                decrypted += 1
        map_decrypted = True
        continue
    if line.startswith("#"):
        continue
    if cur_key_uri:
        key_hex = fetch_key_hex(cur_key_uri)
        iv_hex = cur_iv_hex if cur_iv_hex else f"{seq_num:032x}"
        seg_path = os.path.join(segdir, f"seg_{seg_idx:08d}")
        tmp_path = seg_path + ".dec"
        subprocess.check_call(["openssl", "enc", "-d", "-aes-128-cbc", "-K", key_hex, "-iv", iv_hex, "-in", seg_path, "-out", tmp_path])
        os.replace(tmp_path, seg_path)
        decrypted += 1
    seg_idx += 1
    seq_num += 1
print(f"[hls-audio] decrypted {decrypted} AES-128 audio segments", flush=True)
PYADEC
    fi
    : > "$out_bin"
    for f in "$segdir"/seg_*; do cat "$f" >> "$out_bin"; done
    rm -rf "$segdir"
    echo "[leech] audio ($track_label) concatenated $(du -h "$out_bin" | cut -f1)"
    return 0
  }

  HAS_SEP_AUDIO=0
  HAS_SEP_AUDIO2=0
  if [[ -n "${AURL:-}" ]]; then
    echo "[leech] downloading separate audio track #1 ($ALANG / $ANAME)"
    if dl_hls_audio "$AURL" "t1" "$WORK/audio.bin"; then
      HAS_SEP_AUDIO=1
    else
      echo "[leech] primary audio track download failed"; exit 9
    fi
  fi
  if [[ "$HAS_SEP_AUDIO" == "1" && -n "${AURL2:-}" ]]; then
    echo "[leech] downloading separate audio track #2 ($ALANG2 / $ANAME2)"
    if dl_hls_audio "$AURL2" "t2" "$WORK/audio2.bin"; then
      HAS_SEP_AUDIO2=1
    else
      echo "[leech] secondary English audio track failed (non-fatal, keeping Original track)"
      rm -f "$WORK/audio2.bin"
    fi
  fi

  if [[ "$INIT" == "fmp4" ]]; then
    echo "[leech] fMP4 HLS: remuxing to standard seekable faststart MP4"
    if [[ "$HAS_SEP_AUDIO" == "1" && "$HAS_SEP_AUDIO2" == "1" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.bin" -i "$WORK/audio.bin" -i "$WORK/audio2.bin" -map 0:v:0 -map 1:a:0 -map 2:a:0 -c copy -movflags +faststart -disposition:a:0 default -disposition:a:1 0 -metadata:s:a:0 language="${ALANG:-und}" -metadata:s:a:0 "title=Original (${ANAME:-$ALANG})" -metadata:s:a:1 language="${ALANG2:-eng}" -metadata:s:a:1 "title=English (${ANAME2:-ENG})" "$WORK/video.mp4" && rm -f "$WORK/combined.bin" "$WORK/audio.bin" "$WORK/audio2.bin"
    elif [[ "$HAS_SEP_AUDIO" == "1" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.bin" -i "$WORK/audio.bin" -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart -disposition:a:0 default -metadata:s:a:0 language="${ALANG:-eng}" -metadata:s:a:0 "title=${ANAME:-Original}" "$WORK/video.mp4" && rm -f "$WORK/combined.bin" "$WORK/audio.bin"
    else
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.bin" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" && rm -f "$WORK/combined.bin"
    fi
    if [[ ! -s "$WORK/video.mp4" ]]; then
      echo "[leech] ERROR: fMP4 remux failed (refusing to upload raw unplayable combined.bin)"
      exit 11
    fi
    if ! ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$WORK/video.mp4" | grep -q .; then
      echo "[leech] ERROR: ffprobe found no valid video stream in remuxed fMP4"
      exit 11
    fi
    echo "[leech] fMP4 HLS: verified & ready $(du -h "$WORK/video.mp4" | cut -f1)"
  else
    mv "$WORK/combined.bin" "$WORK/combined.ts"
    echo "[leech] TS HLS: remuxing locally"
    if [[ "$HAS_SEP_AUDIO" == "1" && "$HAS_SEP_AUDIO2" == "1" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -analyzeduration 100M -probesize 100M -i "$WORK/combined.ts" -i "$WORK/audio.bin" -i "$WORK/audio2.bin" -map 0:v:0 -map 1:a:0 -map 2:a:0 -c copy -bsf:a aac_adtstoasc -movflags +faststart -disposition:a:0 default -disposition:a:1 0 -metadata:s:a:0 language="${ALANG:-und}" -metadata:s:a:0 "title=Original (${ANAME:-$ALANG})" -metadata:s:a:1 language="${ALANG2:-eng}" -metadata:s:a:1 "title=English (${ANAME2:-ENG})" "$WORK/video.mp4" || ffmpeg -hide_banner -loglevel warning -y -analyzeduration 100M -probesize 100M -i "$WORK/combined.ts" -i "$WORK/audio.bin" -i "$WORK/audio2.bin" -map 0:v:0 -map 1:a:0 -map 2:a:0 -c copy -movflags +faststart -disposition:a:0 default -disposition:a:1 0 -metadata:s:a:0 language="${ALANG:-und}" -metadata:s:a:1 language="${ALANG2:-eng}" "$WORK/video.mp4"
      rm -f "$WORK/audio.bin" "$WORK/audio2.bin"
    elif [[ "$HAS_SEP_AUDIO" == "1" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -analyzeduration 100M -probesize 100M -i "$WORK/combined.ts" -i "$WORK/audio.bin" -map 0:v:0 -map 1:a:0 -c copy -bsf:a aac_adtstoasc -movflags +faststart -disposition:a:0 default -metadata:s:a:0 language="${ALANG:-eng}" -metadata:s:a:0 "title=${ANAME:-Original}" "$WORK/video.mp4" || ffmpeg -hide_banner -loglevel warning -y -analyzeduration 100M -probesize 100M -i "$WORK/combined.ts" -i "$WORK/audio.bin" -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "$WORK/video.mp4"
      rm -f "$WORK/audio.bin"
    else
      ffmpeg -hide_banner -loglevel warning -y -analyzeduration 100M -probesize 100M -i "$WORK/combined.ts" -map 0:v:0 -map 0:a? -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4" || ffmpeg -hide_banner -loglevel warning -y -analyzeduration 100M -probesize 100M -i "$WORK/combined.ts" -map 0:v:0 -map 0:a? -c copy -movflags +faststart "$WORK/video.mp4"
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
  if ! command -v aria2c >/dev/null 2>&1; then
    echo "[leech] direct download detected — installing aria2 on demand..."
    sudo apt-get install -y -qq --no-install-recommends aria2 >/dev/null 2>&1 || \
      { sudo apt-get update -qq && sudo apt-get install -y -qq --no-install-recommends aria2 >/dev/null 2>&1; } || true
  fi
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

# Optional Dual-Audio mux (e.g. Original video + Thuyet Minh / Long Tieng audio track)
if [[ -n "${EXTRA_AUDIO_URL:-}" ]]; then
  echo "[leech] Dual-Audio enabled (${EXTRA_AUDIO_LABEL:-Thuyet Minh}): downloading secondary audio..."
  EXTRA_RAW="$WORK/extra_audio_raw"
  rm -rf "$WORK/extra_segs" "$EXTRA_RAW" "$WORK/extra_playlist.m3u8" "$WORK/video_dual."* 2>/dev/null || true
  if curl -sSL --connect-timeout 15 --max-time 30 -A "$BROWSER_UA" "${header_args[@]}" "$EXTRA_AUDIO_URL" -o "$WORK/extra_playlist.m3u8" 2>/dev/null && head -n 5 "$WORK/extra_playlist.m3u8" | grep -q "#EXTM3U"; then
    python3 - "$WORK/extra_playlist.m3u8" "$EXTRA_AUDIO_URL" "$WORK/extra_segs" "$EXTRA_RAW" "$BROWSER_UA" <<'DUALPY' || true
import os, sys, urllib.parse, urllib.request, concurrent.futures

pl_path, pl_url, seg_dir, out_file, ua = sys.argv[1:6]
os.makedirs(seg_dir, exist_ok=True)
txt = open(pl_path, "r", errors="ignore").read()
lines = [l.strip() for l in txt.splitlines() if l.strip()]
if any("#EXT-X-STREAM-INF" in l for l in lines):
    for l in lines:
        if not l.startswith("#"):
            sub_url = urllib.parse.urljoin(pl_url, l)
            req = urllib.request.Request(sub_url, headers={"User-Agent": ua})
            txt = urllib.request.urlopen(req, timeout=20).read().decode("utf-8", "ignore")
            pl_url = sub_url
            lines = [x.strip() for x in txt.splitlines() if x.strip()]
            break

segs = [urllib.parse.urljoin(pl_url, l) for l in lines if not l.startswith("#")]
if not segs:
    sys.exit(1)
print(f"[leech] dual-audio: downloading {len(segs)} segments", flush=True)
def dl(idx_url):
    idx, u = idx_url
    dst = os.path.join(seg_dir, f"{idx:06d}.ts")
    for _ in range(3):
        try:
            req = urllib.request.Request(u, headers={"User-Agent": ua})
            data = urllib.request.urlopen(req, timeout=20).read()
            if data:
                open(dst, "wb").write(data)
                return True
        except Exception:
            pass
    return False

with concurrent.futures.ThreadPoolExecutor(max_workers=16) as ex:
    ok = sum(1 for r in ex.map(dl, enumerate(segs)) if r)
if ok < max(1, int(len(segs) * 0.9)):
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

  if [[ -f "$EXTRA_RAW" && $(stat -c %s "$EXTRA_RAW" 2>/dev/null || echo 0) -gt 65536 ]]; then
    DUR1=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$VIDEO" 2>/dev/null || echo 0)
    DUR2=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$EXTRA_RAW" 2>/dev/null || echo 0)
    FORCE_MUX="${EXTRA_AUDIO_FORCE:-false}"
    if [[ "$FORCE_MUX" == "true" || "$FORCE_MUX" == "1" ]]; then
      SYNC_OK="yes"
    else
      SYNC_OK=$(python3 -c "
d1, d2 = float('${DUR1:-0}' or 0), float('${DUR2:-0}' or 0)
diff = abs(d1 - d2)
print('yes' if (d1 > 30 and d2 > 30 and diff <= 4.0) else f'no:{d1:.1f}:{d2:.1f}:{diff:.1f}')
")
    fi
    if [[ "$SYNC_OK" == "yes" ]]; then
      EXTRA_LABEL="${EXTRA_AUDIO_LABEL:-Thuyết Minh Việt}"
      DELAY_MS="${EXTRA_AUDIO_DELAY_MS:-0}"
      DEFAULT_PREF="${EXTRA_AUDIO_DEFAULT:-original}"
      DELAY_SEC=$(python3 -c "
try:
    ms = int(float('${DELAY_MS:-0}' or 0))
    print(f'{ms/1000.0:.3f}' if ms != 0 else '')
except Exception:
    print('')
")
      ORIG_ACOUNT=$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$VIDEO" 2>/dev/null | wc -l | tr -d ' ')
      ORIG_ACOUNT="${ORIG_ACOUNT:-1}"
      VEXT="${VIDEO##*.}"
      VEXT_LC="$(echo "$VEXT" | tr '[:upper:]' '[:lower:]')"
      [[ "$VEXT_LC" != "mkv" ]] && VEXT_LC="mp4"
      DUAL_OUT="$WORK/video_dual.$VEXT_LC"
      MOV_FLAGS=()
      [[ "$VEXT_LC" == "mp4" ]] && MOV_FLAGS=(-movflags +faststart)
      OFFSET_ARGS=()
      [[ -n "$DELAY_SEC" ]] && OFFSET_ARGS=(-itsoffset "$DELAY_SEC")

      # Build track mapping + disposition so user can choose Original OR Extra as default while keeping ALL original tracks
      MAP_ARGS=(-map 0:v:0)
      META_ARGS=()
      DISP_ARGS=()
      if [[ "$DEFAULT_PREF" == "extra" ]]; then
        MAP_ARGS+=(-map 1:a:0 -map 0:a -map 0:s?)
        META_ARGS+=(-metadata:s:a:0 language=vie -metadata:s:a:0 "title=$EXTRA_LABEL")
        DISP_ARGS+=(-disposition:a:0 default)
        for ((ai=1; ai<=ORIG_ACOUNT; ai++)); do
          DISP_ARGS+=("-disposition:a:$ai" 0)
        done
        NEW_AIDX=0
      else
        MAP_ARGS+=(-map 0:a -map 1:a:0 -map 0:s?)
        META_ARGS+=("-metadata:s:a:$ORIG_ACOUNT" language=vie "-metadata:s:a:$ORIG_ACOUNT" "title=$EXTRA_LABEL")
        DISP_ARGS+=(-disposition:a:0 default)
        for ((ai=1; ai<=ORIG_ACOUNT; ai++)); do
          DISP_ARGS+=("-disposition:a:$ai" 0)
        done
        NEW_AIDX="$ORIG_ACOUNT"
      fi

      echo "[leech] Dual-Audio muxing (${DUR1}s + ${DUR2}s, delay=${DELAY_SEC:-0}s, default=$DEFAULT_PREF, label=$EXTRA_LABEL, container=$VEXT_LC)"
      MUX_OK=0
      # Try lossless stream copy first (0% quality loss, fastest)
      if ffmpeg -hide_banner -loglevel warning -y -i "$VIDEO" "${OFFSET_ARGS[@]}" -i "$EXTRA_RAW"         "${MAP_ARGS[@]}" -c copy "${META_ARGS[@]}" "${DISP_ARGS[@]}" "${MOV_FLAGS[@]}" "$DUAL_OUT"; then
        MUX_OK=1
      else
        echo "[leech] Dual-Audio copy failed (incompatible audio codec for $VEXT_LC) — encoding new track to AAC 192k while keeping video & original audio 100% copy..."
        if ffmpeg -hide_banner -loglevel warning -y -i "$VIDEO" "${OFFSET_ARGS[@]}" -i "$EXTRA_RAW"           "${MAP_ARGS[@]}" -c:v copy -c:s copy -c:a copy "-c:a:$NEW_AIDX" aac "-b:a:$NEW_AIDX" 192k           "${META_ARGS[@]}" "${DISP_ARGS[@]}" "${MOV_FLAGS[@]}" "$DUAL_OUT"; then
          MUX_OK=1
        fi
      fi

      if [[ "$MUX_OK" == "1" && -f "$DUAL_OUT" && $(stat -c %s "$DUAL_OUT" 2>/dev/null || echo 0) -gt 1048576 ]]; then
        mv "$DUAL_OUT" "$VIDEO"
        echo "[leech] Dual-Audio $VEXT_LC ready!"
      else
        echo "[leech] Dual-Audio ffmpeg mux failed, keeping original video"
        if [[ "$FORCE_MUX" == "true" || "$FORCE_MUX" == "1" ]]; then
          echo "dual_audio_mux_failed" > failure_reason.txt
          exit 1
        fi
      fi
    else
      echo "[leech] Dual-Audio skipped (duration mismatch: $SYNC_OK)"
    fi
  else
    echo "[leech] Dual-Audio skipped (secondary audio unavailable or too small)"
    if [[ "${EXTRA_AUDIO_FORCE:-false}" == "true" || "${EXTRA_AUDIO_FORCE:-false}" == "1" ]]; then
      echo "extra_audio_download_failed" > failure_reason.txt
      exit 1
    fi
  fi
  rm -rf "$WORK/extra_segs" "$EXTRA_RAW" "$WORK/extra_playlist.m3u8" "$WORK/video_dual."* 2>/dev/null || true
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
