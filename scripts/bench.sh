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
  ffmpeg -v error -i "$f" -f null - && echo "decode_ok=yes"
done

echo "--- Fast Copy bitstream packet check (first 0.2s video packets: pts_time,size,flags) ---"
echo "SRC 4K:"
ffprobe -v error -read_intervals %+0.2 -select_streams v:0 -show_entries packet=pts_time,size,flags -of csv=p=0 "$FIX/sample_4k_hevc.mov"
echo "FAST COPY 4K:"
ffprobe -v error -read_intervals %+0.2 -select_streams v:0 -show_entries packet=pts_time,size,flags -of csv=p=0 "$OUT/hevc_fast_multi.mov"
echo "ok: benchmark & verification complete"
