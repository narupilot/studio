#!/bin/sh
set -eu
if [ "$#" -ne 1 ]; then
  echo "Usage: $0 OUTPUT_DIR" >&2
  exit 2
fi
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCHEMA=${NARU_SCHEMA_DIR:-"$HERE/../../Workers/RLogWorker/resources/schema"}
PYTHON=${NARU_DECODER_PYTHON:-python3.12}
if ! command -v "$PYTHON" >/dev/null 2>&1; then
  echo "Set NARU_DECODER_PYTHON to Python with PyInstaller, pycapnp and zstandard." >&2
  exit 1
fi
if [ ! -f "$SCHEMA/log.capnp" ] || ! command -v "$PYTHON" >/dev/null 2>&1; then
  echo "Set NARU_SCHEMA_DIR and NARU_DECODER_PYTHON to the Cereal schema and Python environment." >&2
  exit 1
fi
mkdir -p "$1"
OUT=$(CDPATH= cd -- "$1" && pwd)
if [ -d "$SCHEMA/../licenses" ]; then
  set -- --add-data "$SCHEMA/../licenses:resources/licenses"
else
  set --
fi
if [ -n "${NARU_SIGN_IDENTITY:-}" ]; then
  set -- "$@" --codesign-identity "$NARU_SIGN_IDENTITY"
fi
PYINSTALLER_CONFIG_DIR="$OUT/.pyinstaller-config" "$PYTHON" -m PyInstaller \
  --clean --noconfirm --onefile --name naru-decoder --target-architecture arm64 \
  --collect-all capnp --collect-all zstandard \
  --add-data "$SCHEMA:resources/schema" "$@" \
  --distpath "$OUT" --workpath "$OUT/.work" --specpath "$OUT/.spec" \
  "$HERE/decoder.py"
echo "$OUT/naru-decoder"
