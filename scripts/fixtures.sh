#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$ROOT/.scratch/fixtures"
mkdir -p "$FIX"

if [ ! -f "$FIX/sample_1080p_h264.mp4" ]; then
  ffmpeg -n -v warning \
    -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=12" \
    -f lavfi -i "aevalsrc='0.35*sin(2*PI*440*t)*(1-between(t,2.5,4.5))*(1-between(t,7.5,9.0))':s=48000:d=12" \
    -c:v libx264 -preset fast -crf 23 -pix_fmt yuv420p \
    -g 60 -keyint_min 60 -sc_threshold 0 \
    -c:a aac_at -b:a 128k -movflags +faststart \
    "$FIX/sample_1080p_h264.mp4"
fi
if [ ! -e "$FIX/corrupt_truncated.mp4" ]; then
  head -c 64 "$FIX/sample_1080p_h264.mp4" > "$FIX/corrupt_truncated.mp4"
fi
if [ ! -e "$FIX/unsupported_sample.mkv" ]; then
  ffmpeg -n -v error -i "$FIX/sample_1080p_h264.mp4" -t 0.2 -c copy "$FIX/unsupported_sample.mkv"
fi
if [ "${1:-}" = "--full" ] && [ ! -f "$FIX/sample_4k_hevc.mov" ]; then
  ffmpeg -n -v warning \
    -f lavfi -i "testsrc2=size=3840x2160:rate=30:duration=10" \
    -f lavfi -i "aevalsrc='0.35*sin(2*PI*523.25*t)*(1-between(t,3.0,5.0))':s=48000:d=10" \
    -c:v hevc_videotoolbox -b:v 8M -tag:v hvc1 -pix_fmt yuv420p \
    -g 60 -keyint_min 60 -c:a aac_at -b:a 128k -f mov \
    "$FIX/sample_4k_hevc.mov"
fi
