#!/usr/bin/env python3
"""Auto-Subtitle Waterfall for Emily Hub Runner:
  1. Extract embedded vie/eng subtitle tracks directly from video via ffmpeg (100% synced, official)
  2. External human-translated waterfall (AI/machine filtered out):
     SubDL -> Subsource -> OpenSubtitles v1 (ai_translated=exclude & machine_translated=exclude)
  3. Auto-sync external subtitles against real video audio via ffsubsync
"""
import argparse
import io
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import zipfile

AI_BLOCK_RE = re.compile(
    r"\b(ai[-_ ]?trans|machine[-_ ]?trans|auto[-_ ]?trans|google[-_ ]?trans|deepl|chatgpt|gpt[-_ ]?4|bing[-_ ]?trans|mt[-_ ]?sub)\b",
    re.I,
)
OFFICIAL_BOOST_RE = re.compile(
    r"\b(nf|netflix|amzn|amazon|dsnp|disney|atvp|apple|hmax|official|web[-_.]?dl)\b",
    re.I,
)
UA = "TeleHub-SubFetcher/1.0"


def http_json(url, method="GET", headers=None, body=None, timeout=20):
    hdrs = {"User-Agent": UA, "Accept": "application/json"}
    if headers:
        hdrs.update(headers)
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8", errors="replace"))


def http_bytes(url, headers=None, timeout=25):
    hdrs = {"User-Agent": UA}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, headers=hdrs)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def decode_sub_bytes(raw: bytes) -> str:
    for enc in ("utf-8-sig", "utf-8", "cp1258", "cp1252", "latin-1"):
        try:
            text = raw.decode(enc)
            if "-->" in text:
                return text
        except Exception:
            continue
    return raw.decode("utf-8", errors="replace")


def extract_srt_from_blob(blob: bytes) -> str:
    if blob[:2] == b"PK":
        try:
            with zipfile.ZipFile(io.BytesIO(blob)) as zf:
                srts = [n for n in zf.namelist() if n.lower().endswith((".srt", ".vtt")) and not n.startswith("__MACOSX")]
                if not srts:
                    return ""
                srts.sort(key=lambda n: zf.getinfo(n).file_size, reverse=True)
                return decode_sub_bytes(zf.read(srts[0]))
        except Exception:
            return ""
    return decode_sub_bytes(blob)


def is_ai_release(text: str) -> bool:
    return bool(AI_BLOCK_RE.search(text or ""))


def score_candidate(name: str, is_official: bool = False) -> int:
    s = 0
    if is_ai_release(name):
        return -1000
    if is_official or OFFICIAL_BOOST_RE.search(name or ""):
        s += 50
    return s


def compute_osdb_hash(video_path: str) -> str:
    try:
        longlongformat = "<q"
        bytesize = struct.calcsize(longlongformat)
        filesize = os.path.getsize(video_path)
        if filesize < 65536 * 2:
            return ""
        h = filesize
        with open(video_path, "rb") as f:
            for _ in range(65536 // bytesize):
                (val,) = struct.unpack(longlongformat, f.read(bytesize))
                h = (h + val) & 0xFFFFFFFFFFFFFFFF
            f.seek(max(0, filesize - 65536), 0)
            for _ in range(65536 // bytesize):
                (val,) = struct.unpack(longlongformat, f.read(bytesize))
                h = (h + val) & 0xFFFFFFFFFFFFFFFF
        return f"{h:016x}"
    except Exception:
        return ""


def fetch_sub_config():
    webhook = os.environ.get("WEBHOOK_URL", "").strip()
    api_key = os.environ.get("VPS_API_KEY", "").strip()
    if not webhook or not api_key:
        return {"enabled": True, "subdl_api_key": "", "subsource_api_key": "", "opensubtitles_api_key": ""}
    cfg_url = webhook.replace("/external-complete", "/sub-config")
    try:
        data = http_json(cfg_url, headers={"X-API-Key": api_key}, timeout=12)
        if data.get("ok"):
            return data
    except Exception as e:
        print(f"[subs] sub-config fetch warning: {e}")
    return {"enabled": True, "subdl_api_key": "", "subsource_api_key": "", "opensubtitles_api_key": ""}


def extract_embedded_subs(video_path: str):
    """Step 1: Extract embedded vie/eng text subtitle tracks via ffprobe + ffmpeg."""
    found = {}
    try:
        out = subprocess.check_output(
            ["ffprobe", "-v", "quiet", "-print_format", "json", "-show_streams", "-select_streams", "s", video_path],
            timeout=25,
        )
        streams = json.loads(out.decode("utf-8", errors="replace")).get("streams", [])
    except Exception as e:
        print(f"[subs] ffprobe embedded check skipped: {e}")
        return found

    text_codecs = {"subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text"}
    for st in streams:
        codec = str(st.get("codec_name", "")).lower()
        if codec not in text_codecs:
            continue
        tags = st.get("tags") or {}
        lang_raw = str(tags.get("language") or "").lower().strip()
        title_raw = str(tags.get("title") or "").lower().strip()
        norm = None
        if lang_raw in ("vie", "vi") or "viet" in title_raw:
            norm = "vie"
        elif lang_raw in ("eng", "en") or "english" in title_raw:
            norm = "eng"
        if not norm or norm in found:
            continue
        idx = st.get("index")
        if idx is None:
            continue
        with tempfile.NamedTemporaryFile(suffix=".srt", delete=False) as tf:
            tmp_srt = tf.name
        try:
            subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-i", video_path, "-map", f"0:{idx}", "-f", "srt", tmp_srt],
                check=True,
                timeout=45,
            )
            content = open(tmp_srt, "r", encoding="utf-8", errors="replace").read().strip()
            if "-->" in content and len(content) > 60:
                found[norm] = {
                    "lang": norm,
                    "label": "Tiếng Việt (Gốc)" if norm == "vie" else "English (Original)",
                    "format": "srt",
                    "filename": f"embedded.{norm}.srt",
                    "content": content,
                    "source": "embedded",
                }
                print(f"[subs] extracted embedded {norm} track (stream 0:{idx}, {len(content)} chars)")
        except Exception as e:
            print(f"[subs] ffmpeg extract track 0:{idx} failed: {e}")
        finally:
            try:
                os.unlink(tmp_srt)
            except Exception:
                pass
    return found


def fetch_from_subdl(api_key: str, args, lang_code: str):
    if not api_key:
        return None
    subdl_lang = {"vie": "VI", "eng": "EN", "chi": "ZH", "kor": "KO", "jpn": "JA"}.get(lang_code, lang_code[:2].upper())
    params = {"api_key": api_key, "languages": subdl_lang, "subs_per_page": "15"}
    if args.imdb_id:
        params["imdb_id"] = args.imdb_id
    elif args.tmdb_id:
        params["tmdb_id"] = args.tmdb_id
    else:
        params["film_name"] = args.title
    if args.media_type == "series":
        params["type"] = "tv"
        if args.season:
            params["season_number"] = str(args.season)
        if args.episode:
            params["episode_number"] = str(args.episode)
    else:
        params["type"] = "movie"
    url = "https://api.subdl.com/api/v1/subtitles?" + urllib.parse.urlencode(params)
    try:
        data = http_json(url, timeout=20)
        subs = data.get("subtitles") or []
        cands = []
        for s in subs:
            rel = str(s.get("release_name") or s.get("name") or "")
            sc = score_candidate(rel)
            if sc < 0 or not s.get("url"):
                continue
            cands.append((sc, rel, s["url"]))
        cands.sort(key=lambda x: x[0], reverse=True)
        for _, rel, dl_path in cands[:3]:
            dl_url = dl_path if dl_path.startswith("http") else f"https://dl.subdl.com{dl_path}"
            blob = http_bytes(dl_url, timeout=25)
            text = extract_srt_from_blob(blob).strip()
            if "-->" in text and len(text) > 60:
                print(f"[subs] SubDL hit ({lang_code}): {rel[:60]}")
                return ("SubDL", rel, text)
    except Exception as e:
        print(f"[subs] SubDL ({lang_code}) skipped: {e}")
    return None


def fetch_from_subsource(api_key: str, args, lang_code: str):
    lang_name = {"vie": "vietnamese", "eng": "english", "chi": "chinese_bg_code", "kor": "korean", "jpn": "japanese"}.get(lang_code, lang_code)
    hdrs = {}
    if api_key:
        hdrs["X-API-Key"] = api_key
    try:
        search_q = args.imdb_id or args.title
        sdata = http_json(
            "https://api.subsource.net/api/searchMovie",
            method="POST",
            headers=hdrs,
            body={"query": search_q},
            timeout=18,
        )
        found = sdata.get("found") or []
        if not found and args.imdb_id and args.title:
            sdata = http_json(
                "https://api.subsource.net/api/searchMovie",
                method="POST",
                headers=hdrs,
                body={"query": args.title},
                timeout=18,
            )
            found = sdata.get("found") or []
        if not found:
            return None
        movie_link = found[0].get("linkName")
        if not movie_link:
            return None
        body = {"movieName": movie_link, "langs": [lang_name]}
        if args.media_type == "series" and args.season:
            body["season"] = f"season-{int(args.season)}"
        mdata = http_json("https://api.subsource.net/api/getMovie", method="POST", headers=hdrs, body=body, timeout=18)
        subs = mdata.get("subs") or []
        ep_pat = None
        if args.media_type == "series" and args.season and args.episode:
            ep_pat = re.compile(rf"S0?{int(args.season)}E0?{int(args.episode)}\b", re.I)
        cands = []
        for s in subs:
            rel = str(s.get("releaseName") or "")
            if ep_pat and not ep_pat.search(rel):
                continue
            sc = score_candidate(rel)
            if sc < 0 or not s.get("linkName"):
                continue
            cands.append((sc, rel, s["linkName"]))
        cands.sort(key=lambda x: x[0], reverse=True)
        for _, rel, link_name in cands[:2]:
            dinfo = http_json(
                "https://api.subsource.net/api/getSub",
                method="POST",
                headers=hdrs,
                body={"movie": movie_link, "lang": lang_name, "id": link_name},
                timeout=18,
            )
            tok = (dinfo.get("sub") or {}).get("downloadToken")
            if not tok:
                continue
            blob = http_bytes(f"https://api.subsource.net/api/downloadSub/{tok}", headers=hdrs, timeout=25)
            text = extract_srt_from_blob(blob).strip()
            if "-->" in text and len(text) > 60:
                print(f"[subs] Subsource hit ({lang_code}): {rel[:60]}")
                return ("Subsource", rel, text)
    except Exception as e:
        print(f"[subs] Subsource ({lang_code}) skipped: {e}")
    return None


def fetch_from_opensubtitles(api_key: str, args, lang_code: str, moviehash: str):
    if not api_key:
        return None
    os_lang = {"vie": "vi", "eng": "en", "chi": "zh-cn", "kor": "ko", "jpn": "ja"}.get(lang_code, lang_code[:2].lower())
    params = {
        "languages": os_lang,
        "ai_translated": "exclude",
        "machine_translated": "exclude",
        "order_by": "download_count",
        "order_direction": "desc",
    }
    if moviehash:
        params["moviehash"] = moviehash
    if args.imdb_id:
        params["imdb_id"] = args.imdb_id.replace("tt", "")
    elif args.tmdb_id:
        params["tmdb_id"] = args.tmdb_id
    else:
        params["query"] = args.title
    if args.media_type == "series":
        if args.season:
            params["season_number"] = str(args.season)
        if args.episode:
            params["episode_number"] = str(args.episode)
    hdrs = {"Api-Key": api_key, "User-Agent": "EmilyHub v1.0"}
    url = "https://api.opensubtitles.com/api/v1/subtitles?" + urllib.parse.urlencode(params)
    try:
        data = http_json(url, headers=hdrs, timeout=20)
        items = data.get("data") or []
        for it in items[:3]:
            attrs = it.get("attributes") or {}
            rel = str(attrs.get("release") or "")
            if is_ai_release(rel) or attrs.get("ai_translated") or attrs.get("machine_translated"):
                continue
            files = attrs.get("files") or []
            if not files:
                continue
            fid = files[0].get("file_id")
            if not fid:
                continue
            dl = http_json(
                "https://api.opensubtitles.com/api/v1/download",
                method="POST",
                headers=hdrs,
                body={"file_id": fid},
                timeout=20,
            )
            link = dl.get("link")
            if not link:
                continue
            blob = http_bytes(link, timeout=25)
            text = extract_srt_from_blob(blob).strip()
            if "-->" in text and len(text) > 60:
                print(f"[subs] OpenSubtitles hit ({lang_code}, human-only): {rel[:60]}")
                return ("OpenSubtitles", rel, text)
    except Exception as e:
        print(f"[subs] OpenSubtitles ({lang_code}) skipped: {e}")
    return None


def fetch_from_opensubtitles_v3_public(args, lang_code: str):
    if not args.imdb_id:
        return None
    imdb = args.imdb_id if args.imdb_id.startswith("tt") else f"tt{args.imdb_id}"
    is_series = args.media_type == "series" and args.season and args.episode
    stype = "series" if is_series else "movie"
    sid = f"{imdb}:{args.season}:{args.episode}" if is_series else imdb
    want = {lang_code.lower()}
    if lang_code == "vie": want.add("vi")
    if lang_code == "eng": want.add("en")
    if lang_code == "chi": want.update({"zh", "zho", "zht"})
    if lang_code == "kor": want.add("ko")
    if lang_code == "jpn": want.add("ja")
    url = f"https://opensubtitles-v3.strem.io/subtitles/{stype}/{urllib.parse.quote(sid)}.json"
    data = http_json(url, headers={"User-Agent": "EmilyHub/1.0"}, timeout=15)
    if not isinstance(data, dict):
        return None
    cands = []
    for s in (data.get("subtitles") or []):
        if not s.get("url") or str(s.get("lang") or "").lower() not in want:
            continue
        meta = f"{s.get('subtitleFileName','')} {s.get('movieReleaseName','')} {s.get('releaseGroup','')}"
        if is_ai_release(meta):
            continue
        cands.append((score_candidate(meta), s["url"]))
    cands.sort(key=lambda x: x[0], reverse=True)
    for _, dl_url in cands[:3]:
        blob = http_bytes(dl_url, headers={"User-Agent": "EmilyHub/1.0"}, timeout=20)
        if not blob:
            continue
        srt = extract_srt_from_blob(blob)
        if srt:
            return ("OpenSubtitles", srt)
    return None

def ensure_ffsubsync() -> str:
    for cand in (os.path.expanduser("~/.venv-leech/bin/ffsubsync"), "ffsubsync"):
        try:
            subprocess.run([cand, "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=True)
            return cand
        except Exception:
            pass
    pip_bin = os.path.expanduser("~/.venv-leech/bin/pip")
    if not os.path.exists(pip_bin):
        pip_bin = "pip3"
    try:
        print("[subs] installing ffsubsync for audio-based subtitle alignment...")
        subprocess.run([pip_bin, "install", "-q", "ffsubsync"], timeout=120, check=True)
        cand = os.path.expanduser("~/.venv-leech/bin/ffsubsync")
        return cand if os.path.exists(cand) else "ffsubsync"
    except Exception as e:
        print(f"[subs] ffsubsync install skipped: {e}")
        return ""


def sync_srt_with_video(ffsubsync_bin: str, video_path: str, srt_text: str):
    if not ffsubsync_bin:
        return srt_text, False
    with tempfile.NamedTemporaryFile(mode="w", suffix=".srt", encoding="utf-8", delete=False) as fin:
        fin.write(srt_text)
        in_path = fin.name
    out_path = in_path + ".synced.srt"
    try:
        subprocess.run(
            [ffsubsync_bin, video_path, "-i", in_path, "-o", out_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=95,
            check=True,
        )
        synced = open(out_path, "r", encoding="utf-8", errors="replace").read().strip()
        if "-->" in synced and len(synced) > 60:
            print("[subs] ffsubsync alignment succeeded!")
            return synced, True
    except Exception as e:
        print(f"[subs] ffsubsync skipped (keeping raw): {e}")
    finally:
        for p in (in_path, out_path):
            try:
                os.unlink(p)
            except Exception:
                pass
    return srt_text, False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--video", required=True)
    ap.add_argument("--title", default="")
    ap.add_argument("--year", default="")
    ap.add_argument("--imdb-id", default="")
    ap.add_argument("--tmdb-id", default="")
    ap.add_argument("--media-type", default="movie")
    ap.add_argument("--season", default="")
    ap.add_argument("--episode", default="")
    ap.add_argument("--out", default="subtitles.json")
    args = ap.parse_args()

    cfg = fetch_sub_config()
    if not cfg.get("enabled", True):
        print("[subs] auto-subtitles disabled in /admin settings")
        json.dump([], open(args.out, "w", encoding="utf-8"))
        return 0

    target_langs = cfg.get("languages") or ["vie", "eng"]
    all_emb = extract_embedded_subs(args.video)
    results = {k: v for k, v in all_emb.items() if k in target_langs}
    need_langs = [l for l in target_langs if l not in results]

    if need_langs and (cfg.get("subdl_api_key") or cfg.get("opensubtitles_api_key") or True):
        moviehash = compute_osdb_hash(args.video)
        ffsub_bin = None
        for lang in need_langs:
            hit = (
                fetch_from_subdl(cfg.get("subdl_api_key", ""), args, lang)
                or fetch_from_subsource(cfg.get("subsource_api_key", ""), args, lang)
                or fetch_from_opensubtitles(cfg.get("opensubtitles_api_key", ""), args, lang, moviehash)
                or fetch_from_opensubtitles_v3_public(args, lang)
            )
            if not hit:
                continue
            src_name, rel_name, raw_text = hit
            if ffsub_bin is None:
                ffsub_bin = ensure_ffsubsync()
            final_text, was_synced = sync_srt_with_video(ffsub_bin, args.video, raw_text)
            lang_label = {"vie": "Tiếng Việt", "eng": "English", "chi": "Chinese", "kor": "Korean", "jpn": "Japanese"}.get(lang, lang.upper())
            sync_tag = " · Synced" if was_synced else ""
            results[lang] = {
                "lang": lang,
                "label": f"{lang_label} ({src_name}{sync_tag})",
                "format": "srt",
                "filename": f"{lang}.{src_name.lower()}.srt",
                "content": final_text,
            }

    out_list = [
        {
            "lang": v["lang"],
            "label": v["label"],
            "format": v["format"],
            "filename": v["filename"],
            "content": v["content"],
        }
        for v in results.values()
    ]
    json.dump(out_list, open(args.out, "w", encoding="utf-8"))
    print(f"[subs] saved {len(out_list)} subtitle(s) to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
