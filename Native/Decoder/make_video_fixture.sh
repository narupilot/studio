#!/bin/bash
# Regenerate the small synthetic test raster. No recording is used. The
# application and CI read the checked-in output and do not depend on ffmpeg.
set -euo pipefail
cd "$(dirname "$0")/.."
ffmpeg -v error -filter_threads 1 -threads 1 -f lavfi \
  -i 'nullsrc=s=160x96:r=20,geq=lum=32+mod(N*11\,180):cb=128:cr=128' \
  -frames:v 401 -an -c:v libx265 -pix_fmt yuv420p -preset ultrafast \
  -x265-params 'log-level=error:info=0:pools=none:frame-threads=1:bframes=0:keyint=20:min-keyint=20:scenecut=0:repeat-headers=1' \
  -f hevc -y Tests/NaruTests/Fixtures/levels.hevc

# B pictures, nonzero media start and a different decode order. The visible
# pixel value is determined by the presentation sequence, not the packet order.
ffmpeg -v error -filter_threads 1 -threads 1 -f lavfi \
  -i 'nullsrc=s=160x96:r=20,geq=lum=32+mod(N*11\,180):cb=128:cr=128' \
  -frames:v 40 -an -c:v libx265 -pix_fmt yuv420p -preset ultrafast \
  -x265-params 'log-level=error:info=0:pools=none:frame-threads=1:bframes=3:b-adapt=0:keyint=20:min-keyint=20:scenecut=0' \
  -tag:v hvc1 -movflags +faststart -y Tests/NaruTests/Fixtures/reordered.mp4

# Variable frame rate. The picture at 150 ms stays on screen until 900 ms.
ffmpeg -v error -filter_threads 1 -f lavfi \
  -i 'nullsrc=s=160x96:r=20,geq=lum=32+N*11:cb=128:cr=128,setpts=N+14*gte(N\,4)' \
  -frames:v 12 -an -c:v libx264 -pix_fmt yuv420p -threads 1 -bf 0 \
  -bsf:v filter_units=remove_types=6 -fps_mode passthrough -movflags +faststart \
  -y Tests/NaruTests/Fixtures/hold.mp4
