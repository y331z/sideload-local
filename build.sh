#!/bin/sh
# Compile le cœur Rust pour iOS, puis l'app, et produit build/SideloadLocal.ipa (non signée).
# Prérequis : Xcode, Rust (rustup target add aarch64-apple-ios), Go et CMake (brew install go cmake).
set -e
cd "$(dirname "$0")"
ROOT=$(pwd)
TARGET_DIR=${CARGO_TARGET_DIR:-$ROOT/core/target}
(cd core && CARGO_TARGET_DIR=$TARGET_DIR IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --target aarch64-apple-ios --lib)
cp "$TARGET_DIR/aarch64-apple-ios/release/libsideload_core.a" Vendor/
# Moteur App Store (« Restaurer ») : quelques minutes la première fois, puis gardé dans Vendor/pancakerestore/.build.
bash Vendor/pancakerestore/Scripts/build-core.sh iphoneos
cp Vendor/pancakerestore/.build/core/iphoneos/libipacore.a Vendor/pancakerestore/.build/core/iphoneos/libunicorn.a Vendor/
D=$ROOT/build/xcode
xcodebuild -project SideloadLocal.xcodeproj -target SideloadLocal -configuration Release -sdk iphoneos \
  SYMROOT="$D/sym" OBJROOT="$D/obj" CODE_SIGNING_ALLOWED=NO DEBUG_INFORMATION_FORMAT=dwarf build
rm -rf "$D/ipa" && mkdir -p "$D/ipa/Payload"
cp -R "$D/sym/Release-iphoneos/SideloadLocal.app" "$D/ipa/Payload/"
rm -f build/SideloadLocal.ipa
(cd "$D/ipa" && zip -qry "$ROOT/build/SideloadLocal.ipa" Payload)
echo "IPA : $ROOT/build/SideloadLocal.ipa"
