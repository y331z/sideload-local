#!/bin/bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin:$HOME/go/bin:$PATH"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLATFORM="${1:-${PLATFORM_NAME:-iphoneos}}"
WORK="$ROOT/.build"
OUT="$WORK/core/$PLATFORM"

IPATOOL_REPO="https://github.com/majd/ipatool.git"
IPATOOL_COMMIT="c06da8805a2093484781bdcf39d9995a6362b530"
TCI_REPO="https://github.com/1rhino2/unicorn-tci.git"
TCI_COMMIT="e3f075a62742913bb734a55a474aec65c9e5745e"
DEPLOYMENT_TARGET="16.4"

fail() { echo "error: $*" >&2; exit 1; }

for tool in go cmake python3 git xcrun shasum; do
    command -v "$tool" >/dev/null 2>&1 || fail "PancakeRestore's core needs '$tool'. Install Go from go.dev and run 'brew install cmake'."
done

case "$PLATFORM" in
    iphoneos)        TARGET="arm64-apple-ios$DEPLOYMENT_TARGET" ;;
    iphonesimulator) TARGET="arm64-apple-ios$DEPLOYMENT_TARGET-simulator" ;;
    *) fail "unsupported platform '$PLATFORM' (use iphoneos or iphonesimulator)" ;;
esac

SDK="$(xcrun --sdk "$PLATFORM" --show-sdk-path)"
CLANG="$(xcrun --sdk "$PLATFORM" --find clang)"
SDK_VERSION="$(xcrun --sdk "$PLATFORM" --show-sdk-version)"

FINGERPRINT="$( {
    echo "$PLATFORM $SDK_VERSION $IPATOOL_COMMIT $TCI_COMMIT $DEPLOYMENT_TARGET"
    find "$ROOT/Core" "$ROOT/Scripts" -type f \( -name '*.go' -o -name '*.py' -o -name '*.sh' \) -print0 \
        | sort -z | xargs -0 shasum -a 256
} | shasum -a 256 | cut -d' ' -f1 )"

if [ -s "$OUT/libipacore.a" ] && [ -s "$OUT/libunicorn.a" ] && [ "$(cat "$OUT/fingerprint" 2>/dev/null)" = "$FINGERPRINT" ]; then
    echo "PancakeRestore core is up to date ($PLATFORM)."
    exit 0
fi

mkdir -p "$OUT"

IPATOOL="$WORK/ipatool"
if [ ! -d "$IPATOOL/.git" ]; then
    echo "Fetching ipatool..."
    git clone --quiet --filter=blob:none "$IPATOOL_REPO" "$IPATOOL"
fi
if [ "$(git -C "$IPATOOL" rev-parse HEAD)" != "$IPATOOL_COMMIT" ]; then
    git -C "$IPATOOL" fetch --quiet origin "$IPATOOL_COMMIT" || git -C "$IPATOOL" fetch --quiet origin
fi
git -C "$IPATOOL" checkout --quiet --force "$IPATOOL_COMMIT"
git -C "$IPATOOL" clean --quiet -fdx
python3 "$ROOT/Scripts/patch-ipatool.py" "$IPATOOL"
cp -R "$ROOT/Core/overlay/." "$IPATOOL/"
mkdir -p "$IPATOOL/pancakerestore-ipacore"
cp "$ROOT/Core/ipacore/"*.go "$IPATOOL/pancakerestore-ipacore/"

TCI_ROOT="$WORK/unicorn-tci"
TCI_SOURCE="$TCI_ROOT/unicorn-engine-sys-tci"
if [ ! -d "$TCI_ROOT/.git" ]; then
    echo "Fetching Unicorn TCI..."
    git clone --quiet --filter=blob:none --no-checkout "$TCI_REPO" "$TCI_ROOT"
fi
if [ "$(git -C "$TCI_ROOT" rev-parse HEAD 2>/dev/null)" != "$TCI_COMMIT" ]; then
    git -C "$TCI_ROOT" fetch --quiet origin "$TCI_COMMIT" || git -C "$TCI_ROOT" fetch --quiet origin
fi
git -C "$TCI_ROOT" checkout --quiet --force "$TCI_COMMIT"
git -C "$TCI_ROOT" clean --quiet -fdx
python3 "$ROOT/Scripts/prepare-unicorn.py" "$TCI_SOURCE"

CC_WRAPPER="$OUT/cc.sh"
printf '#!/bin/bash\nexec %q -target %q -isysroot %q "$@"\n' "$CLANG" "$TARGET" "$SDK" > "$CC_WRAPPER"
chmod +x "$CC_WRAPPER"

if [ -f "$OUT/unicorn/CMakeCache.txt" ] && \
   ! grep -qxF "CMAKE_CACHEFILE_DIR:INTERNAL=$OUT/unicorn" "$OUT/unicorn/CMakeCache.txt"; then
    echo "Project folder moved; rebuilding Unicorn from scratch."
    rm -rf "$OUT/unicorn"
fi

echo "Building Unicorn TCI ($PLATFORM)... this takes a few minutes the first time."
if ! cmake -S "$TCI_SOURCE" -B "$OUT/unicorn" \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DCMAKE_C_COMPILER="$CC_WRAPPER" -DCMAKE_BUILD_TYPE=Release \
        -DUNICORN_ARCH=aarch64 -DUNICORN_INTERPRETER=ON \
        -DBUILD_SHARED_LIBS=OFF -DUNICORN_BUILD_TESTS=OFF -DUNICORN_INSTALL=OFF \
        > "$OUT/unicorn.log" 2>&1 \
   || ! cmake --build "$OUT/unicorn" --parallel "$(sysctl -n hw.ncpu)" >> "$OUT/unicorn.log" 2>&1; then
    tail -60 "$OUT/unicorn.log"
    fail "Unicorn build failed; full log: $OUT/unicorn.log"
fi
cp "$OUT/unicorn/libunicorn.a" "$OUT/libunicorn.a"

echo "Building ipatool core ($PLATFORM)..."
(
    cd "$IPATOOL"
    export GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC="$CC_WRAPPER"
    export CGO_CFLAGS="-I$TCI_SOURCE/include -O2"
    export CGO_LDFLAGS="$OUT/libunicorn.a -lm -lpthread"
    export GOFLAGS="-buildvcs=false"
    go build -tags pancakerestore_static -trimpath -buildmode=c-archive \
        -o "$OUT/libipacore.a" ./pancakerestore-ipacore
) > "$OUT/go.log" 2>&1 || { tail -60 "$OUT/go.log"; fail "Go build failed; full log: $OUT/go.log"; }

echo "$FINGERPRINT" > "$OUT/fingerprint"
echo "PancakeRestore core ready ($PLATFORM)."
