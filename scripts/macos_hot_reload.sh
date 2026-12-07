#!/usr/bin/env bash
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
session="$repository_root/.local/macos_hot_reload"
derived_data="$session/application_derived_data"
package="$repository_root/development/hot_reload"
library_build="$session/library_build"
event_log="$session/events.jsonl"
console_log="$session/application_console.log"
project="$repository_root/Demo/MarkdownEngineDemo.xcodeproj"
scheme=MarkdownEngineDemo
application="$derived_data/Build/Products/Debug/MarkdownEngineDemo.app"
source_roots="$repository_root/Demo/MarkdownEngineDemo,$repository_root/Sources"
warmup_root="$repository_root/Demo/MarkdownEngineDemo"

usage() {
  echo "usage: scripts/macos_hot_reload.sh build | launch | wait --written-after EPOCH_SECONDS --file SOURCE_PATH [--timeout SECONDS]" >&2
  exit 2
}

case "${1:-}" in
  build)
    [[ $# -eq 1 ]] || usage
    mkdir -p "$session/results"
    swift build --package-path "$package" --scratch-path "$library_build" \
      --configuration debug --product DevelopmentHotReload > "$session/library_build.log" 2>&1
    library_directory="$(swift build --package-path "$package" --scratch-path "$library_build" --configuration debug --show-bin-path)"
    test -f "$library_directory/libDevelopmentHotReload.dylib"
    printf '%s\n' "$library_directory/libDevelopmentHotReload.dylib" > "$session/library_path"
    result="$session/results/$(date +%Y%m%d_%H%M%S)_$$.xcresult"
    xcodebuild -project "$project" -scheme "$scheme" -configuration Debug \
      -destination 'platform=macOS' -derivedDataPath "$derived_data" \
      'OTHER_LDFLAGS=$(inherited) -Xlinker -interposable' \
      'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG HOT_RELOAD' \
      EMIT_FRONTEND_COMMAND_LINES=YES COMPILATION_CACHE_ENABLE_CACHING=NO \
      SWIFT_COMPILATION_MODE=singlefile ENABLE_DEBUG_DYLIB=NO \
      ENABLE_HARDENED_RUNTIME=NO ENABLE_APP_SANDBOX=NO \
      CODE_SIGN_ENTITLEMENTS= CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES \
      ONLY_ACTIVE_ARCH=YES -resultBundlePath "$result" build > "$session/application_build.log" 2>&1
    test -d "$application"
    printf '%s\n' "$application"
    ;;
  launch)
    [[ $# -eq 1 ]] || usage
    test -d "$application"
    library="$(cat "$session/library_path")"
    test -f "$library"
    build_logs=("$derived_data"/Logs/Build/*.xcactivitylog)
    [[ -f "${build_logs[0]}" ]] || { echo "No app build activity log; run build first." >&2; exit 1; }
    build_log="${build_logs[0]}"
    for candidate in "${build_logs[@]}"; do
      [[ "$candidate" -nt "$build_log" ]] && build_log="$candidate"
    done
    : > "$event_log"
    : > "$console_log"
    /usr/bin/open -g -n "$application" \
      --env "DYLD_INSERT_LIBRARIES=$library" \
      --env "INJECTION_DIRECTORIES=$source_roots" \
      --env "HOT_RELOAD_EVENT_LOG=$event_log" \
      --stdout "$console_log" --stderr "$console_log" \
      --args -HotReloadingBuildLogsDir "$build_log"
    for ((attempt=0; attempt<90; attempt++)); do
      if rg -q 'Watching for source changes' "$console_log" && rg -q '"event":"started"' "$event_log"; then
        warmup="$(mktemp "$warmup_root/hot_reload_warmup.XXXXXX")"
        printf '%s\n' warmup >> "$warmup"
        sleep 2
        rm -f "$warmup"
        printf '%s\n' "Watching source edits; event log: $event_log"
        exit 0
      fi
      sleep 1
    done
    tail -30 "$console_log" >&2
    echo "InjectionLite did not start watching; inspect the application console log." >&2
    exit 1
    ;;
  wait)
    shift
    exec bun "$repository_root/scripts/wait_for_macos_hot_reload.ts" \
      --event-log "$event_log" --console-log "$console_log" "$@"
    ;;
  *) usage ;;
esac
