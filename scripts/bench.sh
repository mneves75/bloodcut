#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.blood/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/out/BloodCut.app/Contents/MacOS/BloodCut"
FIX="$ROOT/.scratch/fixtures"
OUT="$ROOT/.scratch/bench"
mkdir -p "$FIX" "$OUT"

if [ ! -x "$APP" ]; then
  "$ROOT/scripts/build-app.sh"
fi

if [ ! -f "$FIX/sample_1080p_h264.mp4" ]; then
  ffmpeg -y -v warning \
    -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=12" \
    -f lavfi -i "aevalsrc='0.35*sin(2*PI*440*t)*(1-between(t,2.5,4.5))*(1-between(t,7.5,9.0))':s=48000:d=12" \
    -c:v libx264 -preset fast -crf 23 -pix_fmt yuv420p \
    -g 60 -keyint_min 60 -sc_threshold 0 \
    -c:a aac_at -b:a 128k -movflags +faststart \
    "$FIX/sample_1080p_h264.mp4"
fi
if [ ! -f "$FIX/sample_4k_hevc.mov" ]; then
  ffmpeg -y -v warning \
    -f lavfi -i "testsrc2=size=3840x2160:rate=30:duration=10" \
    -f lavfi -i "aevalsrc='0.35*sin(2*PI*523.25*t)*(1-between(t,3.0,5.0))':s=48000:d=10" \
    -c:v hevc_videotoolbox -b:v 8M -tag:v hvc1 -pix_fmt yuv420p \
    -g 60 -keyint_min 60 -c:a aac_at -b:a 128k -f mov \
    "$FIX/sample_4k_hevc.mov"
fi

echo "=== PROBE ==="
"$APP" --probe "$FIX/sample_1080p_h264.mp4"
"$APP" --probe "$FIX/sample_4k_hevc.mov"

echo "=== VISIBLE RETINA BENCHMARKS ==="
"$APP" --benchmark "$FIX/sample_4k_hevc.mov" --width 1280 --height 800 --cuts 4 --frames 48 --screenshot "$ROOT/.scratch/verify-desktop.png"
"$APP" --benchmark "$FIX/sample_4k_hevc.mov" --width 1280 --height 800 --cuts 9 --frames 48
"$APP" --benchmark "$FIX/sample_1080p_h264.mp4" --width 900 --height 680 --cuts 4 --frames 24 --screenshot "$ROOT/.scratch/verify-compact.png"

echo "=== DUAL EXPORTS & PACKET PROOF ==="
rm -f "$OUT"/*.mp4 "$OUT"/*.mov
"$APP" --export-fast "$FIX/sample_1080p_h264.mp4" "$OUT/h264_fast_mid.mp4" 700-3300
"$APP" --export-precise "$FIX/sample_1080p_h264.mp4" "$OUT/h264_precise_mid.mp4" 700-3300
"$APP" --export-fast "$FIX/sample_1080p_h264.mp4" "$OUT/h264_fast_multi.mp4" 0-2500,4500-12000
"$APP" --export-precise "$FIX/sample_1080p_h264.mp4" "$OUT/h264_precise_multi.mp4" 0-2500,4500-12000
"$APP" --export-fast "$FIX/sample_4k_hevc.mov" "$OUT/hevc_fast_multi.mov" 0-3000,5000-10000
"$APP" --export-precise "$FIX/sample_4k_hevc.mov" "$OUT/hevc_precise_mid.mov" 700-3300

for f in "$OUT"/*.mp4 "$OUT"/*.mov; do
  echo "--- ffprobe: $(basename "$f") ---"
  ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,codec_tag_string,width,height,nb_read_packets -show_entries format=duration,size -count_packets -of default=noprint_wrappers=1 "$f"
  ffmpeg_err="$(ffmpeg -v error -i "$f" -f null - 2>&1)"
  if [ -n "$ffmpeg_err" ]; then
    echo "ERROR: ffmpeg decode stderr for $f: $ffmpeg_err" >&2
    exit 1
  fi
  echo "decode_ok=yes"
done

echo "--- FIFO non-blocking refusal smoke ---"
FIFO="$OUT/test_fifo.mp4"
rm -f "$FIFO"
mkfifo "$FIFO"
fifo_rc=0
python3 - "$APP" "$FIFO" <<'PY'
import subprocess, sys
app, fifo = sys.argv[1], sys.argv[2]
p = subprocess.run([app, "--probe", fifo], capture_output=True, text=True, timeout=3)
assert p.returncode == 2, f"expected rc=2 for FIFO, got {p.returncode}: {p.stderr}"
print(f"fifo_refused_rc={p.returncode}")
PY
rm -f "$FIFO"

echo "--- Strict probe, duration, keyframe-start, and packet MD5 verification ---"
python3 - "$APP" "$FIX" "$OUT" <<'PY'
import json, subprocess, sys

app, fix, out = sys.argv[1], sys.argv[2], sys.argv[3]

probe_h264 = subprocess.check_output([app, "--probe", f"{fix}/sample_1080p_h264.mp4"], text=True)
assert "KF_MS: 0 2000 4000 6000 8000 10000\n" in probe_h264, f"bad H.264 KF_MS: {probe_h264}"

def probe_info(path):
    raw = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-count_packets",
        "-show_entries", "stream=codec_name,codec_tag_string,nb_read_packets",
        "-show_entries", "format=duration",
        "-of", "json", path
    ], text=True)
    d = json.loads(raw)
    st = d["streams"][0]
    return float(d["format"]["duration"]), int(st["nb_read_packets"]), st.get("codec_tag_string", "")

def packets_md5(path, start_s=None, end_s=None):
    raw = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_packets",
        "-show_entries", "packet=pts_time,size,flags,data_hash",
        "-show_data_hash", "MD5", "-of", "json", path
    ], text=True)
    pkts = json.loads(raw)["packets"]
    res = []
    for p in pkts:
        pts = float(p["pts_time"])
        if start_s is not None and pts < start_s - 1e-4:
            continue
        if end_s is not None and pts >= end_s - 1e-4:
            continue
        res.append((p["size"], p["flags"], p["data_hash"], pts))
    return res

expected = {
    "h264_fast_mid.mp4": (3.300, 99),
    "h264_precise_mid.mp4": (2.600, 78),
    "h264_fast_multi.mp4": (10.500, None),
    "h264_precise_multi.mp4": (10.000, 300),
    "hevc_fast_multi.mov": (9.000, 270),
    "hevc_precise_mid.mov": (2.600, 78),
}
for name, (exp_dur, exp_pkts) in expected.items():
    dur, n_pkts, tag = probe_info(f"{out}/{name}")
    assert abs(dur - exp_dur) < 0.04, f"{name}: dur {dur} != {exp_dur}"
    if exp_pkts is not None:
        assert n_pkts == exp_pkts, f"{name}: pkts {n_pkts} != {exp_pkts}"
    print(f"verified {name}: dur={dur:.3f}s pkts={n_pkts} tag={tag}")

# Verify H.264 Fast Copy mid-GOP starts at PTS 0 on a non-discarded IDR keyframe with matching packet MD5 hashes.
src_h264_mid = packets_md5(f"{fix}/sample_1080p_h264.mp4", 0.0, 3.3)
dst_h264_mid = packets_md5(f"{out}/h264_fast_mid.mp4")
assert dst_h264_mid[0][1].startswith("K") and "D" not in dst_h264_mid[0][1], f"bad first H.264 pkt: {dst_h264_mid[0]}"
assert abs(dst_h264_mid[0][3] - 0.0) < 1e-4, f"bad first H.264 PTS: {dst_h264_mid[0]}"
assert [(s, f, h) for s, f, h, _ in src_h264_mid] == [(s, f, h) for s, f, h, _ in dst_h264_mid], "H.264 mid packet MD5 mismatch"
print(f"packet_md5_exact h264_fast_mid.mp4: {len(dst_h264_mid)} packets matched")

# Verify HEVC Fast Copy multi-segment packet MD5 hashes across both kept spans including splice boundary.
src_hevc_a = packets_md5(f"{fix}/sample_4k_hevc.mov", 0.0, 3.0)
src_hevc_b = packets_md5(f"{fix}/sample_4k_hevc.mov", 4.0, 10.0)
dst_hevc = packets_md5(f"{out}/hevc_fast_multi.mov")
src_hevc_joined = [(s, f, h) for s, f, h, _ in (src_hevc_a + src_hevc_b)]
dst_hevc_cmp = [(s, f, h) for s, f, h, _ in dst_hevc]
assert src_hevc_joined == dst_hevc_cmp, f"HEVC multi packet MD5 mismatch: src={len(src_hevc_joined)} dst={len(dst_hevc_cmp)}"
print(f"packet_md5_exact hevc_fast_multi.mov: {len(dst_hevc)} packets matched")
PY
echo "ok: benchmark & verification complete"
