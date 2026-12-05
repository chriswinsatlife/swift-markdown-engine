#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --release --target aarch64-apple-darwin
cargo build --release --target x86_64-apple-darwin
mkdir -p target/universal
lipo -create target/aarch64-apple-darwin/release/libmarkdown_syntax_parser.a target/x86_64-apple-darwin/release/libmarkdown_syntax_parser.a -output target/universal/libmarkdown_syntax_parser.a
strip -S -x target/universal/libmarkdown_syntax_parser.a
output=../Frameworks/MarkdownSyntaxParserFFI.xcframework
if [ -d "$output" ]; then trash "$output"; fi
xcodebuild -create-xcframework -library target/universal/libmarkdown_syntax_parser.a -headers include -output "$output"
