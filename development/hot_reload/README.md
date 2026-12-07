---
review_status: pending
approval_status: unapproved
runtime_verification: pending
---

# macOS Hot Reload

Run the development commands on the assigned macOS execution host from the repository root:

```bash
scripts/macos_hot_reload.sh build
scripts/macos_hot_reload.sh launch
```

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

Native compilation and injection have not been exercised for this integration. On the assigned execution host, build and launch, record the process identifier from the `started` event, make a visible method-body edit, require a `reloaded` event, and inspect the changed interface. Confirm the process identifier remains unchanged. Introduce a temporary compilation error, require waiter exit one, restore the source, and reload again. Preserve console logs, event logs, and before-and-after captures.

## MarkdownEngine Demo Refresh

The development mode builds the MarkdownEngineDemo scheme and watches both `Demo/MarkdownEngineDemo` and `Sources`. The demo's ContentView reads a development-only SwiftUI state value and increments that value after injection. The view retains its existing identity and editor state. Verify the visible editor after a demo or engine method-body edit. The package manifest and standard demo builds have no InjectionLite dependency.
