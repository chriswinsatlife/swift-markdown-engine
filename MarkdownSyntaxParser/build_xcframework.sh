#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.0
export IPHONEOS_DEPLOYMENT_TARGET=17.0
library=libmarkdown_syntax_parser.a
for target in aarch64-apple-darwin x86_64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
    cargo build --release --target "$target"
done
mkdir -p target/universal
lipo -create target/aarch64-apple-darwin/release/$library target/x86_64-apple-darwin/release/$library -output target/universal/$library
for archive in target/universal/$library target/aarch64-apple-ios/release/$library target/aarch64-apple-ios-sim/release/$library; do
    strip -S -x "$archive"
done
output=../Frameworks/MarkdownSyntaxParserFFI.xcframework
if [ -d "$output" ]; then trash "$output"; fi
xcodebuild -create-xcframework \
    -library target/universal/$library -headers include \
    -library target/aarch64-apple-ios/release/$library -headers include \
    -library target/aarch64-apple-ios-sim/release/$library -headers include \
    -output "$output"
