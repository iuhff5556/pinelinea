#!/usr/bin/env python3
"""Build caption + final part filenames matching the TeleHub channel format.

Usage: prepare.py --title ... --year ... --quality ... [--imdb-id ...] [--tmdb-id ...]
         [--media-type movie|series] [--season N] [--episode N] [--episode-title ...]

Reads parts/count + parts/part_* and renames them to final names in parts/final/.
Writes caption.txt and meta.json in cwd.
"""
import argparse
import json
import os
import re
import shutil
import sys


def safe_name(title, year, quality, ext, season=None, episode=None):
    base = re.sub(r"[^\w\s.-]+", " ", title or "video", flags=re.UNICODE)
    base = re.sub(r"[\s_.-]+", ".", base).strip(".") or "video"
    parts = [base]
    if year:
        parts.append(str(year))
    if season is not None and episode is not None:
        parts.append(f"S{int(season):02d}E{int(episode):02d}")
    if quality:
        parts.append(re.sub(r"[^\w.-]+", "", quality))
    return ".".join(parts) + ext


def probe_media(path):
    """ffprobe codec/audio/hdr/duration/bitrate tu file video. Tra ve token cho ten file + caption."""
    import subprocess
    out = {"codec_token": "", "audio_token": "", "hdr_token": "", "bitrate_mbps": 0.0, "duration_sec": 0.0, "height": 0, "audio_langs": "", "sub_langs": ""}
    try:
        raw = subprocess.run(
            ["ffprobe", "-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", path],
            capture_output=True, text=True, timeout=60,
        ).stdout
        data = json.loads(raw or "{}")
    except Exception:
        return out
    streams = data.get("streams") or []
    fmt = data.get("format") or {}
    v = next((st for st in streams if st.get("codec_type") == "video"), {})
    a = next((st for st in streams if st.get("codec_type") == "audio"), {})
    vcodec = (v.get("codec_name") or "").lower()
    if vcodec in ("hevc", "h265"):
        out["codec_token"] = "HEVC"
    elif vcodec in ("h264", "avc"):
        out["codec_token"] = "x264"
    elif vcodec:
        out["codec_token"] = vcodec.upper()[:8]
    acodec = (a.get("codec_name") or "").lower()
    channels = a.get("channels") or 0
    ch_label = {8: "7.1", 6: "5.1", 2: "2.0", 1: "1.0"}.get(channels, "")
    a_map = {"eac3": "DDP", "ac3": "DD", "aac": "AAC", "dts": "DTS", "truehd": "TrueHD", "opus": "Opus", "flac": "FLAC"}
    atok = a_map.get(acodec, acodec.upper()[:6] if acodec else "")
    if atok and ch_label:
        atok = f"{atok}{ch_label}"
    out["audio_token"] = atok
    pix = (v.get("pix_fmt") or "").lower()
    side = str(v.get("side_data_list") or "").lower()
    if "dovi" in side or "dolby" in side:
        out["hdr_token"] = "DV"
    elif "hdr10" in side or "smpte2084" in (v.get("color_transfer") or ""):
        out["hdr_token"] = "HDR10"
    elif "10" in pix:
        out["hdr_token"] = "10bit"
    try:
        dur = float(fmt.get("duration") or 0)
        size = float(fmt.get("size") or 0)
        out["duration_sec"] = dur
        if dur > 0 and size > 0:
            out["bitrate_mbps"] = round(size * 8 / dur / 1e6, 1)
    except Exception:
        pass
    try:
        out["height"] = int(v.get("height") or 0)
        def _langs(kind):
            seen = []
            for st in streams:
                lg = ((st.get("tags") or {}).get("language") or "").strip().lower()
                if st.get("codec_type") == kind and re.fullmatch(r"[a-z]{2,3}", lg) and lg not in ("und", "zxx") and lg not in seen:
                    seen.append(lg)
            return ",".join(seen)
        out["audio_langs"] = _langs("audio")
        out["sub_langs"] = _langs("subtitle")
    except Exception:
        pass
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--title", required=True)
    ap.add_argument("--year", default="")
    ap.add_argument("--quality", default="")
    ap.add_argument("--audio-tag", default="")
    ap.add_argument("--imdb-id", default="")
    ap.add_argument("--tmdb-id", default="")
    ap.add_argument("--media-type", default="movie")
    ap.add_argument("--season", default="")
    ap.add_argument("--episode", default="")
    ap.add_argument("--episode-title", default="")
    ap.add_argument("--ext", default=".mp4")
    ap.add_argument("--audio-langs", default="", help="audio track languages, e.g. eng,vie (caption audio=...)")
    ap.add_argument("--sub-langs", default="", help="subtitle languages, e.g. vie,eng (caption subs=...)")
    ap.add_argument("--duration", type=float, default=0, help="duration of the whole file in seconds")
    args = ap.parse_args()

    season = int(args.season) if args.season.strip().isdigit() else None
    episode = int(args.episode) if args.episode.strip().isdigit() else None

    # probe media metadata tu file remux de nhung codec/audio/hdr vao ten file
    probe = probe_media("parts/part_000")
    codec_tok = probe.get("codec_token", "")
    audio_tok = probe.get("audio_token", "")
    hdr_tok = probe.get("hdr_token", "")
    extra_tokens = ".".join(t for t in (codec_tok, audio_tok, hdr_tok) if t)

    eff_quality = (args.quality or "").strip()
    if not eff_quality:
        h = probe.get("height") or 0
        eff_quality = "2160p" if h >= 2000 else "1080p" if h >= 1000 else "720p" if h >= 680 else "SD"
    atag = re.sub(r"[^\w.-]+", "", (args.audio_tag or "").strip())
    if atag and atag.lower() not in eff_quality.lower():
        extra_tokens = ".".join(t for t in (atag, extra_tokens) if t)
    filename = safe_name(args.title, args.year or None, eff_quality, args.ext, season, episode)
    if extra_tokens:
        stem, dot, ext = filename.rpartition(".")
        # chen token vao truoc extension (sau quality)
        filename = f"{stem}.{extra_tokens}.{ext}" if dot else filename

    lines = [filename]
    if args.media_type == "series" and season and episode:
        ep = f"S{season:02d}E{episode:02d}"
        if args.episode_title:
            ep += f" · {args.episode_title}"
        lines.append(ep)
    ids = []
    if args.imdb_id:
        ids.append(f"imdb={args.imdb_id}")
    if args.tmdb_id:
        ids.append(f"tmdb={args.tmdb_id}")
    if ids:
        lines.append(" ".join(ids))
    a_langs = args.audio_langs.strip() or probe.get("audio_langs", "")
    s_langs = args.sub_langs.strip() or probe.get("sub_langs", "")
    langs = " ".join(f"{k}={v}" for k, v in (("audio", a_langs), ("subs", s_langs))
                     if re.fullmatch(r"[a-z]{2,3}(,[a-z]{2,3})*", v))
    if langs:
        lines.append(langs)
    # bitrate of the whole file (all parts), not of part_000 alone
    total = sum(os.path.getsize(os.path.join("parts", f)) for f in os.listdir("parts") if re.fullmatch(r"part_\d+", f))
    duration = args.duration or probe.get("duration_sec") or 0
    if duration > 0 and total > 0:
        lines.append(f"bitrate={round(total * 8 / duration / 1e6, 1)}Mbps")
    caption = "\n".join(lines)

    with open("caption.txt", "w", encoding="utf-8") as f:
        f.write(caption)

    count = int(open("parts/count").read().strip())
    os.makedirs("parts/final", exist_ok=True)
    final_parts = []
    if count == 1:
        dst = os.path.join("parts/final", filename)
        shutil.move("parts/part_000", dst)
        final_parts.append(dst)
    else:
        for i in range(1, count + 1):
            src = f"parts/part_{i-1:03d}"
            dst = os.path.join("parts/final", f"{filename}.{i:03d}")
            shutil.move(src, dst)
            final_parts.append(dst)

    meta = {
        "filename": filename,
        "parts": [os.path.basename(p) for p in final_parts],
        "total_size": sum(os.path.getsize(p) for p in final_parts),
    }
    with open("meta.json", "w", encoding="utf-8") as f:
        json.dump(meta, f)
    print(json.dumps(meta))
    return 0


if __name__ == "__main__":
    sys.exit(main())
