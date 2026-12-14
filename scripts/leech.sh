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
if [[ "$lower_url" == *.m3u8 || "$lower_url" == *.m3u ]]; then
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
