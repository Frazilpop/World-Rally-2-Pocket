#!/bin/sh
# Build and run tb_video.sv (Verilator --binary). Build tree under build/.
# tb_video compares pocket_video, with underscan off, with the one released
# in 1.0.0 (git show v1.0.0:…, renamed pocket_video_ref).
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
fpga=$repo/pocket/src/fpga
out=$repo/build/pocket_tb
mkdir -p "$out/video"
git -C "$repo" show v1.0.0:pocket/src/fpga/core/pocket_video.sv \
  | sed 's/^module pocket_video (/module pocket_video_ref (/' > "$out/pocket_video_ref.sv"
grep -q '^module pocket_video_ref (' "$out/pocket_video_ref.sv"
verilator --binary --timing -j 0 -Wno-fatal -Wno-lint -Wno-style \
  --top-module tb_video -Mdir "$out/video" \
  "$here/tb_video.sv" "$fpga/core/pocket_video.sv" "$out/pocket_video_ref.sv" \
  > "$out/build_video.log" 2>&1 || { tail -40 "$out/build_video.log"; exit 1; }
"$out/video/Vtb_video"
