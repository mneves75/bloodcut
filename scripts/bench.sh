#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.blood/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/out/BloodCut.app/Contents/MacOS/BloodCut"
FIX="$ROOT/.scratch/fixtures"
cd "$ROOT"
"$ROOT/scripts/fixtures.sh" --full
"$ROOT/scripts/build-app.sh"
OUT="$(mktemp -d "$ROOT/.scratch/bench.XXXXXX")"
if [[ "${1:-}" == "--keep" ]]; then
  echo "Benchmark output: $OUT"
else
  trap '/usr/bin/trash "$OUT"' EXIT
fi

echo "=== PROBE ==="
"$APP" --probe "$FIX/sample_1080p_h264.mp4"
"$APP" --probe "$FIX/sample_4k_hevc.mov"

echo "=== VISIBLE RETINA BENCHMARKS ==="
"$APP" --benchmark "$FIX/sample_4k_hevc.mov" --width 1280 --height 800 --cuts 4 --frames 48 --screenshot "$OUT/verify-desktop.png"
"$APP" --benchmark "$FIX/sample_4k_hevc.mov" --width 1280 --height 800 --cuts 9 --frames 48
"$APP" --benchmark "$FIX/sample_1080p_h264.mp4" --width 900 --height 680 --cuts 4 --frames 24 --screenshot "$OUT/verify-compact.png"

test -s "$OUT/verify-desktop.png"
test -s "$OUT/verify-compact.png"

echo "=== DUAL EXPORTS & PACKET PROOF ==="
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
mkfifo "$FIFO"
python3 -I - "$APP" "$FIFO" <<'PY'
import subprocess, sys
app, fifo = sys.argv[1], sys.argv[2]
p = subprocess.run([app, "--probe", fifo], capture_output=True, text=True, timeout=3)
assert p.returncode == 2, f"expected rc=2 for FIFO, got {p.returncode}: {p.stderr}"
print(f"fifo_refused_rc={p.returncode}")
PY

echo "--- Strict probe, duration, keyframe-start, and packet MD5 verification ---"
python3 -I - "$APP" "$FIX" "$OUT" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

app, fix, out = sys.argv[1:]

source = Path(fix) / "sample_1080p_h264.mp4"
target = Path(out) / "invalid.mp4"
for mode in ["--export-fast", "--export-precise"]:
    for invalid in ["bad-1000", "0-1000,bad", "0-1000,", "0-0", "2000-3000,100-500",
                    "0-1500,1000-2000", "0-18446744073709551615"]:
        result = subprocess.run([app, mode, source, target, invalid], capture_output=True)
        assert result.returncode == 2 and not target.exists(), (mode, invalid, result)
    for link in ["symlink", "hardlink"]:
        alias = Path(out) / f"{mode}-{link}.mp4"
        if link == "symlink":
            alias.symlink_to(source)
        else:
            os.link(source, alias)
        result = subprocess.run([app, mode, source, alias, "0-1000", "--overwrite"], capture_output=True)
        assert result.returncode == 2 and alias.samefile(source), (mode, link, result)
        alias.unlink()

collapsed = Path(out) / "collapsed.mp4"
receipt = subprocess.check_output([app, "--export-fast", source, collapsed, "0-2500,3500-4600"], text=True)
assert "req_ms=3500..4600 snapped_ms=2000..4600 delta_ms=-1500" in receipt, receipt
assert "max_snap_ms=1500 cuts_collapsed=1 restored_ms=1000" in receipt, receipt

# A split with no gap is observationally equivalent to one continuous request.
for split in [1, 700, 1999]:
    dest = Path(out) / f"split-{split}.mp4"
    receipt = subprocess.check_output([app, "--export-fast", source, dest, f"0-{split},{split}-2000"], text=True)
    assert "max_snap_ms=0 cuts_collapsed=0 restored_ms=0" in receipt, receipt
    assert "extra_audio_dropped=0" in receipt, receipt
print("verified malformed ranges, source aliases and continuous splits")

probe_h264 = subprocess.check_output([app, "--probe", f"{fix}/sample_1080p_h264.mp4"], text=True)
keys = [int(k) for k in next(line for line in probe_h264.splitlines() if line.startswith("KF_MS:")).split()[1:]]
assert keys == list(range(0, 12000, 2000)), probe_h264
for key in keys:
    for offset in [0, 1, 700, 1800]:
        start = key + offset
        receipt = subprocess.check_output([app, "--export-fast", source, target, f"{start}-{start+100}"], text=True)
        assert f"snapped_ms={key}.." in receipt and f"restored_ms={offset} " in receipt, receipt
        target.unlink()
assert not list(Path(out).glob(".bloodcut-tmp-*")), "leaked export staging directory"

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
