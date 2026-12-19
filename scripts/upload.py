#!/usr/bin/env python3
"""Upload video parts to a Telegram channel using pyrofork, multi-bot rotation.

Usage:
  python3 upload.py --channel CHANNEL_ID --caption-file caption.txt part1 part2 ...

Env:
  TG_API_ID, TG_API_HASH
  TG_BOT_TOKEN (bot 1) + optional TG_BOT_TOKEN_2..TG_BOT_TOKEN_4, or TG_BOT_TOKENS comma-separated.
  TG_SESSION_STRING fallback when no bot token at all.
"""
import argparse
import asyncio
import hashlib
import json
import math
import os
import random
import re
import sys
import time
import urllib.parse
import urllib.request

from pyrogram import Client, raw
from pyrogram.errors import FloodWait
from pyrogram.session import Session

# Parallel upload of one file: CONNECTIONS media sessions x INFLIGHT requests each, 512 KB parts
# (pyrofork's save_file uses a single connection with 4 requests, ~2.5-3 MB/s per file from GitHub runners).
PART = 512 * 1024
CONNECTIONS = int(os.environ.get("UPLOAD_CONNECTIONS", "4"))
INFLIGHT = int(os.environ.get("UPLOAD_INFLIGHT", "8"))
PART_RETRIES = 6


def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.1f}{unit}"
        n /= 1024
    return f"{n:.1f}GB"


def collect_tokens() -> list:
    tokens = []
    blob = os.environ.get("TG_BOT_TOKENS", "").strip()
    if blob:
        tokens.extend(t.strip() for t in blob.split(",") if t.strip())
    first = os.environ.get("TG_BOT_TOKEN", "").strip()
    if first and first not in tokens:
        tokens.insert(0, first)
    numbered = []
    for key, val in os.environ.items():
        m = re.fullmatch(r"TG_BOT_TOKEN_(\d+)", key)
        if m and val.strip():
            numbered.append((int(m.group(1)), val.strip()))
    for _i, t in sorted(numbered):
        if t not in tokens:
            tokens.append(t)
    return tokens


def _session_api_info():
    base = (os.environ.get("WEBHOOK_URL") or os.environ.get("PROGRESS_URL") or "").strip()
    key = (os.environ.get("VPS_API_KEY") or "").strip()
    if not base or not key:
        return None, None
    p = urllib.parse.urlparse(base)
    if not p.scheme or not p.netloc:
        return None, None
    return f"{p.scheme}://{p.netloc}/api/pipeline/bot-session", key


def _tok_hash(tok: str) -> str:
    return hashlib.sha256(tok.encode("utf-8")).hexdigest()[:24]


def _load_cached_session(tok: str) -> str:
    ep, key = _session_api_info()
    if not ep:
        return ""
    try:
        req = urllib.request.Request(f"{ep}?h={_tok_hash(tok)}", headers={"X-API-Key": key, "User-Agent": "telehub-upload/1.0"})
        with urllib.request.urlopen(req, timeout=6) as r:
            data = json.loads(r.read().decode("utf-8"))
            return (data.get("session") or "").strip()
    except Exception:
        return ""


def _save_cached_session(tok: str, sess: str) -> None:
    ep, key = _session_api_info()
    if not ep or not sess:
        return
    try:
        body = json.dumps({"h": _tok_hash(tok), "session": sess}).encode("utf-8")
        req = urllib.request.Request(
            ep,
            data=body,
            method="POST",
            headers={"X-API-Key": key, "Content-Type": "application/json", "User-Agent": "telehub-upload/1.0"},
        )
        with urllib.request.urlopen(req, timeout=6) as r:
            r.read()
    except Exception:
        pass


UPLOAD_TOTAL = {"bytes": 0, "done_bytes": 0, "base": 0}


def report_upload_progress(cur_extra: int = 0) -> None:
    if not os.environ.get("PROGRESS_URL") or not os.environ.get("JOB_ID"):
        return
    total = UPLOAD_TOTAL["bytes"]
    if total <= 0:
        return
    frac = min(0.99, (UPLOAD_TOTAL["done_bytes"] + cur_extra) / total)
    pct = 70 + int(28 * frac)
    os.system(f"python3 scripts/progress.py {pct} uploading >/dev/null 2>&1 &")


async def fast_save_file(app: Client, path: str, progress) -> "raw.types.InputFileBig":
    """Uploads every 512 KB part of `path` over several connections; each part is retried, so a part that
    keeps failing fails the whole file (pyrofork only logs it and returns a broken file).
    Telegram answers too many parallel SaveBigFilePart calls with FLOOD_WAIT: then every worker pauses for the
    requested time and the number of parallel requests shrinks (x3/4), growing back by one after 32 clean parts."""
    size = os.path.getsize(path)
    name = os.path.basename(path)
    total_parts = math.ceil(size / PART)
    file_id = app.rnd_id()
    dc_id, auth_key, test_mode = await app.storage.dc_id(), await app.storage.auth_key(), await app.storage.test_mode()
    conns = max(1, min(CONNECTIONS, math.ceil(total_parts / 32)))  # small files: fewer connections to open
    sessions = [Session(app, dc_id, auth_key, test_mode, is_media=True) for _ in range(conns)]
    await asyncio.gather(*(s.start() for s in sessions))
    fd = os.open(path, os.O_RDONLY)
    queue: asyncio.Queue = asyncio.Queue()
    for i in range(total_parts):
        queue.put_nowait(i)
    slots = conns * max(1, INFLIGHT)
    st = {"limit": slots, "pause_until": 0.0, "shrunk_at": 0.0, "clean": 0, "floods": 0, "logged": 0.0}
    done = [0]
    failure: list = []

    def on_flood(seconds: int):
        now = time.monotonic()
        st["floods"] += 1
        st["clean"] = 0
        st["pause_until"] = max(st["pause_until"], now + seconds)
        if now - st["shrunk_at"] > seconds + 1:  # one shrink per flood burst
            st["shrunk_at"] = now
            st["limit"] = max(2, st["limit"] * 3 // 4)
        if now - st["logged"] > 30:
            st["logged"] = now
            print(f"[upload] {name}: Telegram FLOOD_WAIT {seconds}s, parallel requests -> {st['limit']}", flush=True)

    async def worker(slot: int):
        session = sessions[slot % conns]
        while not failure:
            if slot >= st["limit"]:
                if queue.empty():
                    return
                await asyncio.sleep(0.5)
                continue
            try:
                i = queue.get_nowait()
            except asyncio.QueueEmpty:
                return
            data = os.pread(fd, PART, i * PART)
            rpc = raw.functions.upload.SaveBigFilePart(file_id=file_id, file_part=i, file_total_parts=total_parts, bytes=data)
            errors = 0
            while True:
                wait = st["pause_until"] - time.monotonic()
                if wait > 0:
                    await asyncio.sleep(wait)
                try:
                    if await session.invoke(rpc, timeout=60, sleep_threshold=0):
                        break
                    raise RuntimeError("not acknowledged")
                except FloodWait as e:
                    on_flood(int(e.value or 1))
                except Exception as e:
                    errors += 1
                    if errors >= PART_RETRIES:
                        failure.append(f"part {i}: {str(e)[:100]}")
                        return
                    await asyncio.sleep(1 + errors * 2)
            done[0] += len(data)
            progress(done[0], size)
            st["clean"] += 1
            if st["clean"] >= 32 and st["limit"] < slots:
                st["clean"] = 0
                st["limit"] += 1

    try:
        await asyncio.gather(*(worker(k) for k in range(slots)))
    finally:
        os.close(fd)
        await asyncio.gather(*(s.stop() for s in sessions), return_exceptions=True)
    if st["floods"]:
        print(f"[upload] {name}: {st['floods']} FLOOD_WAIT(s), ended at {st['limit']} parallel requests", flush=True)
    if failure:
        raise RuntimeError(f"upload failed: {failure[0]}")
    return raw.types.InputFileBig(id=file_id, parts=total_parts, name=name)


async def send_uploaded(app: Client, channel: int, file, name: str, caption: str) -> int:
    random_id = app.rnd_id()
    r = await app.invoke(raw.functions.messages.SendMedia(
        peer=await app.resolve_peer(channel),
        media=raw.types.InputMediaUploadedDocument(
            file=file, mime_type="application/octet-stream", force_file=True,
            attributes=[raw.types.DocumentAttributeFilename(file_name=name)]),
        message=caption, random_id=random_id))
    for u in getattr(r, "updates", []):
        if isinstance(u, raw.types.UpdateMessageID) and u.random_id == random_id:
            return u.id
    for u in getattr(r, "updates", []):
        if isinstance(u, (raw.types.UpdateNewChannelMessage, raw.types.UpdateNewMessage)):
            return u.message.id
    raise RuntimeError("sent, but no message id in the response")


async def upload_part(app: Client, channel: int, path: str, caption: str, bot_idx: int) -> dict:
    size = os.path.getsize(path)
    name = os.path.basename(path)
    print(f"[upload] start {name} ({human(size)}) bot{bot_idx + 1}", flush=True)
    t0 = time.time()
    last_log = [0.0]
    part_base = [0]

    def progress(cur: int, total: int) -> None:
        now = time.time()
        if now - last_log[0] >= 20:
            last_log[0] = now
            print(f"[upload] {name}: {human(cur)}/{human(total)}", flush=True)
            report_upload_progress(cur)
        if cur >= total:
            UPLOAD_TOTAL["done_bytes"] += total - part_base[0]
            part_base[0] = total
            report_upload_progress(0)

    if size > 10 * 1024 * 1024:
        msg_id = await send_uploaded(app, channel, await fast_save_file(app, path, progress), name, caption)
    else:
        msg_id = (await app.send_document(channel, path, caption=caption, file_name=name, force_document=True,
                                          parse_mode=None, progress=progress)).id
    took = max(time.time() - t0, 0.001)
    print(f"[upload] done {name} -> message_id={msg_id} (bot{bot_idx + 1}) {human(size / took)}/s", flush=True)
    return {"part": name, "message_id": msg_id, "size": size}


async def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--channel", required=True)
    ap.add_argument("--caption-file", required=True)
    ap.add_argument("parts", nargs="+")
    args = ap.parse_args()

    api_id = int(os.environ["TG_API_ID"])
    api_hash = os.environ["TG_API_HASH"]
    tokens = collect_tokens()
    session = os.environ.get("TG_SESSION_STRING", "").strip()
    caption = open(args.caption_file, encoding="utf-8").read().strip()
    channel = int(args.channel)

    if not tokens and not session:
        print("[upload] FATAL: no bot token or session string", flush=True)
        return 2

    # Authorize up to min(len(tokens), len(args.parts)) bots, shuffling the full pool
    # so concurrent runner jobs spread across all bots and automatically fall back to
    # other bots (or wait out FloodWait) instead of failing on a single rate-limited bot.
    clients = []
    if tokens:
        need = min(len(tokens), max(1, len(args.parts)))
        pool = list(tokens)
        random.shuffle(pool)
        print(f"[upload] need {need} uploader(s) for {len(args.parts)} part(s) (pool={len(pool)} bots)", flush=True)
        bad_tokens = set()
        for attempt in range(3):
            min_wait = None
            for idx, tok in enumerate(pool):
                if len(clients) >= need:
                    break
                if tok in bad_tokens:
                    continue
                c = None
                used_cache = False
                saved_sess = _load_cached_session(tok)
                if saved_sess:
                    c_cached = Client(f"leech-botc{attempt}_{idx + 1}", api_id=api_id, api_hash=api_hash,
                                      session_string=saved_sess, in_memory=True, no_updates=True, sleep_threshold=5)
                    try:
                        await c_cached.start()
                        c_cached.sleep_threshold = 60
                        c = c_cached
                        used_cache = True
                        print(f"[upload] bot #{idx + 1} authorized via cached session (0 auth calls)", flush=True)
                    except Exception as ce:
                        print(f"[upload] bot #{idx + 1} cached session invalid ({str(ce)[:80]}) — falling back to bot_token", flush=True)
                        try:
                            await c_cached.stop()
                        except Exception:
                            pass
                try:
                    if c is None:
                        c = Client(f"leech-bot{attempt}_{idx + 1}", api_id=api_id, api_hash=api_hash, bot_token=tok,
                                   in_memory=True, no_updates=True, sleep_threshold=5)
                        await c.start()
                        c.sleep_threshold = 60
                        try:
                            exported = await c.export_session_string()
                            if exported:
                                _save_cached_session(tok, exported)
                        except Exception:
                            pass
                    # Pre-flight: verify channel access & warm peer cache BEFORE uploading GBs of data
                    try:
                        await c.resolve_peer(channel)
                    except Exception as pe:
                        bot_label = f"bot #{idx + 1}"
                        try:
                            me = await c.get_me()
                            if getattr(me, "username", None):
                                bot_label = f"@{me.username}"
                        except Exception:
                            pass
                        print(f"[upload] {bot_label} cannot access channel ({str(pe)[:100]}) — add it as channel Admin; skipping", flush=True)
                        bad_tokens.add(tok)
                        try:
                            await c.stop()
                        except Exception:
                            pass
                        continue
                    clients.append(c)
                except FloodWait as fw:
                    w = int(getattr(fw, "value", 30) or 30)
                    if min_wait is None or w < min_wait:
                        min_wait = w
                    print(f"[upload] bot #{idx + 1} hit FloodWait({w}s) on auth — trying next bot", flush=True)
                    try:
                        await c.stop()
                    except Exception:
                        pass
                except Exception as e:
                    print(f"[upload] bot #{idx + 1} failed to authorize: {str(e)[:120]} — trying next bot", flush=True)
                    try:
                        await c.stop()
                    except Exception:
                        pass
            if clients:
                break
            if min_wait is not None and attempt < 2:
                wait_s = min(min_wait + random.randint(2, 6), 300)
                print(f"[upload] all {len(pool)} bots rate-limited on auth; sleeping {wait_s}s before retry {attempt + 2}/3", flush=True)
                await asyncio.sleep(wait_s)
    else:
        c = Client("leech-runner", api_id=api_id, api_hash=api_hash, session_string=session,
                   in_memory=True, no_updates=True, sleep_threshold=900)
        await c.start()
        clients.append(c)

    if not clients:
        print("[upload] FATAL: no bot could authorize", flush=True)
        return 3

    print(f"[upload] {len(clients)} uploader(s) ready for {len(args.parts)} part(s)", flush=True)
    results = [None] * len(args.parts)
    UPLOAD_TOTAL["bytes"] = sum(os.path.getsize(p) for p in args.parts)
    report_upload_progress(0)

    async def worker(idx: int, path: str):
        # primary bot round-robin; on failure try each other bot once
        order = [clients[(idx + off) % len(clients)] for off in range(len(clients))]
        last_err = None
        for app in order:
            bot_idx = clients.index(app)
            try:
                results[idx] = await upload_part(app, channel, path, caption, bot_idx)
                return
            except Exception as e:
                last_err = e
                print(f"[upload] {os.path.basename(path)} failed on bot{bot_idx + 1}: {str(e)[:120]} — trying next", flush=True)
                await asyncio.sleep(5)
        raise last_err or RuntimeError("upload failed on all bots")
    try:
        # one part per bot at a time: each part already uses CONNECTIONS x INFLIGHT parallel requests
        sem = asyncio.Semaphore(max(1, len(clients)))

        async def bounded(idx, path):
            async with sem:
                await worker(idx, path)

        await asyncio.gather(*(bounded(i, p) for i, p in enumerate(args.parts)))
    finally:
        for c in clients:
            try:
                await c.stop()
            except Exception:
                pass

    import json
    with open(os.environ.get("PARTS_JSON", "parts.json"), "w", encoding="utf-8") as f:
        json.dump(results, f)
    print("[upload] all parts uploaded", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
