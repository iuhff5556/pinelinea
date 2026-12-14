#!/usr/bin/env bash
# Split one video file into <=1900MiB parts (frees disk as it goes).
# Usage: split.sh <video_file> [parts_dir]
# Produces: <parts_dir>/part_000 ... + count + ext
set -euo pipefail
VIDEO="$1"
PARTS="${2:-$(pwd)/parts}"
mkdir -p "$PARTS"
find "$PARTS" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

case "${VIDEO,,}" in
  *.mkv) echo ".mkv" > "$PARTS/ext" ;;
  *) echo ".mp4" > "$PARTS/ext" ;;
esac

SIZE=$(stat -c%s "$VIDEO")
echo "[split] $(basename "$VIDEO"): $SIZE bytes"
LIMIT=$((1900 * 1024 * 1024))
if (( SIZE > LIMIT )); then
  total=$SIZE; off=0; i=0
  while (( off < total )); do
    chunk=$(( total - off < LIMIT ? total - off : LIMIT ))
    printf -v pname "%s/part_%03d" "$PARTS" "$i"
    dd if="$VIDEO" of="$pname" bs=32M iflag=skip_bytes,count_bytes skip=$off count=$chunk status=none
    fallocate --punch-hole --keep-size --offset 0 --length $((off + chunk)) "$VIDEO" 2>/dev/null || true
    off=$((off + chunk)); i=$((i+1))
  done
  rm -f "$VIDEO"
else
  mv "$VIDEO" "$PARTS/part_000"
fi

COUNT=$(ls "$PARTS"/part_[0-9]* 2>/dev/null | wc -l)
echo "$COUNT" > "$PARTS/count"
echo "[split] parts: $COUNT, container: $(cat "$PARTS/ext")"
