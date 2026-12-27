#!/bin/bash
# Pin both inputs. Only static readers and generated cereal types ship with the app.
set -euo pipefail
cd "$(dirname "$0")"
schema="$(cd ../Workers/RLogWorker/resources/schema && pwd)"
out="$PWD/.build/stream"
mkdir -p "$out" .build/vendor
signature=$(
  { shasum -a 256 stream-sdk.sh "$schema"/*.capnp "$schema"/include/*.capnp
    uname -m
    xcrun clang++ --version
  } | shasum -a 256
)
if [[ -s "$out/revision" && "$(cat "$out/revision")" == "$signature" &&
      -s "$out/libcereal.a" && -s "$out/libcapnp.a" && -s "$out/libkj.a" &&
      -s "$out/libzstd.a" && -f "$out/zstd_errors.h" && -f "$out/log.capnp.h" &&
      -f "$out/capnp/dynamic.h" && -f "$out/kj/common.h" ]]; then
  exit 0
fi
cd .build/vendor
fetch() {
  local archive=$1 url=$2 hash=$3
  if [[ ! -f "$archive" ]]; then
    curl -fLsS --retry 3 "$url" -o "$archive.part"
    echo "$hash  $archive.part" | shasum -a 256 -c -
    mv "$archive.part" "$archive"
  fi
  echo "$hash  $archive" | shasum -a 256 -c -
}
fetch capnp-1.6.1.tar.gz https://capnproto.org/capnproto-c++-1.6.1.tar.gz 7df1c88ff3923b90355186751f6cbe0a4720965229c86602ab2dc24dd0e7ac50
fetch zstd-1.5.7.tar.gz https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-1.5.7.tar.gz eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3
[[ -d capnproto-c++-1.6.1 ]] || tar xzf capnp-1.6.1.tar.gz
[[ -d zstd-1.5.7 ]] || tar xzf zstd-1.5.7.tar.gz
export MACOSX_DEPLOYMENT_TARGET=26.0
cmake -S capnproto-c++-1.6.1 -B capnp-build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DWITH_OPENSSL=OFF -DWITH_ZLIB=OFF -DWITH_FIBERS=OFF
cmake --build capnp-build --target capnp_tool capnpc_cpp -j 4
make -C zstd-1.5.7/lib -j4 libzstd.a
cp capnproto-c++-1.6.1/LICENSE.txt "$out/CapnProto-LICENSE"
cp zstd-1.5.7/LICENSE "$out/Zstandard-LICENSE"
cp zstd-1.5.7/lib/zstd{,_errors}.h "$out/"
cp capnp-build/src/capnp/libcapnp.a capnp-build/src/kj/libkj.a zstd-1.5.7/lib/libzstd.a "$out/"
src="$PWD/capnproto-c++-1.6.1/src"
ln -sfn "$src/capnp" "$out/capnp"
ln -sfn "$src/kj" "$out/kj"
tools="$PWD/capnp-build/src/capnp"
cd "$schema"
"$tools/capnp" compile -I. -o"$tools/capnpc-c++":"$out" log.capnp car.capnp custom.capnp deprecated.capnp
cd "$out"
for name in log car custom deprecated; do
  clang++ -std=c++20 -DNDEBUG -O2 -I. -c "$name.capnp.c++" -o "$name.o"
done
libtool -static -o libcereal.a log.o car.o custom.o deprecated.o
printf '%s\n' "$signature" > "$out/revision"
