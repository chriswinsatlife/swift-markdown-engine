---
review_status: runtime evidence inspected; independent review pending
approval_status: unapproved
runtime_verification: verified on macOS 26.6.2
---

# macOS Hot Reload

Run the development commands on the assigned macOS execution host from the repository root:

```bash
scripts/macos_hot_reload.sh build
scripts/macos_hot_reload.sh launch
```

Install Bun and ripgrep on the execution host before running the launch and wait commands.

The build command creates a separate InjectionLite dynamic library and an ad hoc signed Debug app under `.local/macos_hot_reload`. The command confines interposition, per-file compiler logging, disabled compilation caching, disabled sandboxing, and disabled hardened runtime to that development build. Standard build commands retain their existing settings. The app target has no InjectionLite dependency.

The launch command opens the development app in the background, supplies the library and source roots to that process, waits for watcher startup, and primes the file event stream. Run launch inside the assigned remote desktop or virtual machine. Keep the app, matching sources, compiler intermediates, and build logs on the same host.

Before saving a Swift edit, record an epoch timestamp:

```bash
written_after="$(bun -e 'console.log(Date.now() / 1000)')"
```

Save the edit, then wait for its injection result:

```bash
scripts/macos_hot_reload.sh wait --written-after "$written_after" --file SOURCE_PATH --timeout 60
```

Replace `SOURCE_PATH` with the edited Swift path. Repeat `--file` for several edits with distinct basenames. The waiter returns zero for reload, one for compilation failure, and two for timeout or invalid arguments. It rejects duplicate basenames because InjectionLite reports basenames. Read diagnostics in `.local/macos_hot_reload/application_console.log` and events in `.local/macos_hot_reload/events.jsonl`. A `compiled` event alone does not establish injection; require `reloaded` and inspect the visible result.

Use hot reload for method bodies, layout, styling, and logic executed on the next call. Rebuild after stored-property, enum-case, signature, generic, asset, manifest, macro, or target-setting changes. Perform a standard build for final delivery.

## Runtime Verification

NoMac runtime verification used a dedicated Mac running macOS 26.6.2, Xcode 27.2, and Swift 6.4.2. The development build, watcher startup, visible SwiftUI refresh, compilation-failure reporting, and source restoration completed in the running app.

- A temporary ContentView toolbar-icon edit reloaded 1.081 seconds after the source write. The compilation callback reported 525 ms, and the reload event reported 731 ms.
- A deliberate undefined symbol produced waiter exit one with the ContentView source location. The app remained running.
- Restoring ContentView reloaded 1.205 seconds after the write, with a 642 ms reload event.
- A temporary NativeTextViewWrapper method-body edit reloaded 1.128 seconds after the write. The app console recorded execution of the changed method. Restoring the engine source reloaded in 0.689 seconds.
- The process identifier remained unchanged across every reload and the compilation failure. The edited document remained visible, and "Undo" restored the preceding document after the reloads.
- Both temporary source edits were restored and compared with their original files before shutdown. Console logs, compilation events, waiter output, source hashes, and interface captures were retrieved before the Mac stopped.

The `DevelopmentHotReloadBoot` constructor removes `DYLD_INSERT_LIBRARIES` from the process environment after loading. Compiler-command discovery then launches child processes without injecting the app's development library. The initial run demonstrated that inherited injection made an arm64e child process reject the arm64 library and prevented compiler-command discovery.

## MarkdownEngine Demo Refresh

The development mode builds the MarkdownEngineDemo scheme and watches both `Demo/MarkdownEngineDemo` and `Sources`. The demo's ContentView reads a development-only SwiftUI state value and increments that value after injection. The view retains its existing identity and editor state. Verify the visible editor after a demo or engine method-body edit. The package manifest and standard demo builds have no InjectionLite dependency.
