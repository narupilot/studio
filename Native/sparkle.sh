#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
dir=.build/sparkle
if [[ ! -x "$dir/bin/sign_update" ]]; then
  mkdir -p "$dir"
  curl -fLsS --retry 3 https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-2.11.0.tar.xz -o "$dir/sdk.tar.xz"
  echo "34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e  $dir/sdk.tar.xz" | shasum -a 256 -c -
  tar -xf "$dir/sdk.tar.xz" -C "$dir"
fi
codesign --verify --deep --strict "$dir/Sparkle.framework"
