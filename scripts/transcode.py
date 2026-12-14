#!/usr/bin/env python3
"""Plan the versions of one downloaded film before it is split and uploaded.

Policy (TeleHub): one version only, the original exactly as downloaded (no re-encode, no remux, no track
changes, whatever the resolution). The quality label comes from --quality, else from the video size.

Writes <out-dir>/plan.json: [{"file", "kind", "quality", "size", "duration", "audio", "subs"}]
(audio / subs = track languages in file order, e.g. "eng,vie"; read here because the whole file is still in one piece).

Usage:
  transcode.py --input leech_work/video.mkv --out-dir variants [--quality 2160p]
  (--mode / --orig-lang / --deadline are accepted for compatibility and ignored)
"""
import argparse
import json
import os
import re
import subprocess


def log(*a):
    print("[transcode]", *a, flush=True)


def probe(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                          "stream=codec_type,width,height,disposition:stream_tags=language:format=duration",
                          "-of", "json", path], capture_output=True, text=True).stdout
    d = json.loads(out or "{}")
    streams = d.get("streams") or []
    v = next((s for s in streams if s.get("codec_type") == "video" and not (s.get("disposition") or {}).get("attached_pic")), {})

    def langs(kind):
        seen = []
        for s in streams:
            lang = ((s.get("tags") or {}).get("language") or "").strip().lower()
            if s.get("codec_type") == kind and re.fullmatch(r"[a-z]{2,3}", lang) and lang not in ("und", "zxx") and lang not in seen:
                seen.append(lang)
        return ",".join(seen)

    return {"width": int(v.get("width") or 0), "height": int(v.get("height") or 0),
            "duration": float((d.get("format") or {}).get("duration") or 0), "audio": langs("audio"), "subs": langs("subtitle")}


def quality_label(w, h):
    # Cropped widescreen counts by width: 3840x1600 -> 2160p, 1920x800 -> 1080p.
    if w >= 2600 or h >= 1500:
        return "2160p"
    if w >= 1700 or h >= 760:
        return "1080p"
    if w >= 1200 or h >= 500:
        return "720p"
    return f"{h}p" if h else ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--out-dir", default="variants")
    ap.add_argument("--quality", default="")
    ap.add_argument("--mode", default="auto")
    ap.add_argument("--orig-lang", default="")
    ap.add_argument("--deadline", type=float, default=0)
    args = ap.parse_args()
    os.makedirs(args.out_dir, exist_ok=True)

    info = probe(args.input)
    w, h = info["width"], info["height"]
    label = args.quality or quality_label(w, h)
    out = os.path.join(args.out_dir, "original" + (os.path.splitext(args.input)[1].lower() or ".mp4"))
    os.replace(args.input, out)
    plan = [{"file": out, "kind": "original", "quality": label, "size": os.path.getsize(out),
             "duration": info["duration"], "audio": info["audio"], "subs": info["subs"]}]
    log(f"source {w}x{h}, uploading the original as is ({plan[0]['size'] / 1024 ** 3:.2f} GB, {label}), "
        f"audio [{info['audio'] or '?'}] subs [{info['subs'] or '-'}]")
    with open(os.path.join(args.out_dir, "plan.json"), "w") as f:
        json.dump(plan, f)
    log("plan:", json.dumps(plan))


if __name__ == "__main__":
    main()
