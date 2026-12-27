# Bekhoon

Bekhoon is a native macOS read-aloud utility written in Blood 0.0.25. Select text in Safari, Chrome, Arc, Firefox, TextEdit, Notes, Mail, or another Accessibility-enabled app, then press **Option-Command-R**. The app can also auto-read when a pointer selection gesture changes the highlighted text, and has explicit Read/Stop controls.

Selected text is synthesized with OpenRouter's `POST /api/v1/audio/speech`. A best-effort Accessibility tree walk extracts text after the selection for continuation. Automatic continuation can skip tables, footers/headers, code blocks, and navigation/sidebar chrome. Explicitly selected text is never filtered.

## Build and launch

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood pkg update
blood check
blood test
blood lint
scripts/build-app.sh
open Bekhoon.app
```

`scripts/build-app.sh` builds `bekhoon.main`, assembles `Bekhoon.app/Contents`, installs `resources/Info.plist` with bundle identifier `com.banihas.bekhoon`, and ad-hoc signs it. The app targets macOS 15+ on Apple Silicon.

Grant **System Settings → Privacy & Security → Accessibility → Bekhoon**. The app's Accessibility button opens the corresponding settings pane. A signed `.app` is required: running a bare Blood binary causes macOS to attribute Accessibility permission to the terminal instead.

## Updates

The **Updates** area shows the installed version, an **Automatically check for updates** preference (on by default), and the current check state. Automatic checks run at launch and no more than once every 24 hours while Bekhoon is running. **Check for Updates** always performs a check, regardless of that preference.

Checks use the latest GitHub Release endpoint for this repository. A missing release (HTTP 404) is reported as **No published release yet**, not as an error. Network failures, API rate limits, malformed release JSON, missing assets, and invalid URLs remain readable errors. When a newer semantic version is found, Bekhoon names it and offers **Release notes** and an explicit **Update & Relaunch** action. It never replaces the running app without that click.

A release must publish both assets:

- `Bekhoon.zip`: a zip whose root contains `Bekhoon.app`.
- `Bekhoon.zip.sha256`: lowercase hexadecimal SHA-256 for the zip.

Only HTTPS asset URLs from this repository's release download path are accepted. Before installation Bekhoon downloads to a temporary directory, verifies the checksum, extracts with `ditto`, and verifies the bundle identifier and version. A detached helper waits for Bekhoon to exit, atomically swaps the bundle with rollback on failure, and relaunches it. Keychain and `NSUserDefaults` data live outside the bundle and are preserved. Updates are intentionally rejected when the app is not running from a writable `.app` bundle.

Because releases are ad-hoc signed, macOS may require granting **Accessibility** to Bekhoon again after an update.

## Publishing a release

1. Bump the version in both `package.blood` and `resources/Info.plist` (`CFBundleShortVersionString` and `CFBundleVersion`).
2. Run `blood check`, `blood test`, `blood lint`, `blood build`, and `scripts/build-app.sh`.
3. Commit the version bump and release changes.
4. Tag the commit as `vX.Y.Z` and push that tag. Do not upload assets manually: `.github/workflows/release.yml` verifies the tag, builds the app, creates `Bekhoon.zip` and `Bekhoon.zip.sha256`, and creates the GitHub Release.

The release workflow runs on macOS 15 arm64 and fails if the tag, `package.blood`, and built `Info.plist` versions differ. Pull requests and pushes run the same Blood checks through `.github/workflows/ci.yml`.

## Settings and privacy

- OpenRouter API keys are stored in the macOS Keychain under service `com.banihas.bekhoon.openrouter`; they are not logged, passed on a command line, or committed.
- Auto-read, continuation, skip filters, selected model, and selected voice use `NSUserDefaults`. Selected/page text is not persisted.
- The API key is optional for browsing the public catalog. Preview and synthesis require a configured key.
- Selected text and any continuation sent for synthesis are sent to OpenRouter. Bekhoon does not store that text locally.

The first window reports `Accessibility permission needed`, `No OpenRouter API key configured`, `Reading`, `Finished reading`, or a concise network/model error instead of crashing on missing data.

## OpenRouter model picker

Refresh calls both public endpoints:

- `GET https://openrouter.ai/api/v1/audio/speech/models`
- `GET https://openrouter.ai/api/v1/models?output_modalities=speech`

The picker shows model id/name, provider, catalog voices, pricing, and `benchmarks.design_arena` quality when available, and marks models without a playable mp3/wav format as preview unavailable. It prefers the `text-to-speech` benchmark category and falls back to `audiorealism`; missing benchmarks display **Not benchmarked**. Pricing derives units from the published rate shape: prompt and completion rates together are shown per million tokens, a prompt-only rate per million characters, and a completion-only rate per second. The displayed value is an estimate when the endpoint does not publish an explicit unit. Character limits (falling back to 1800 when unpublished) and output formats determine chunking and preview availability.

Voice previews use the same synthesis/playback path as reading. `mp3` and `wav` are playable. PCM-only entries, and pricing-only entries without published output formats, are listed but marked preview unavailable rather than sent an unsupported format.

## Accessibility extraction limits

The Objective-C shim uses `AXUIElementCreateSystemWide`, the focused element, `AXSelectedText`, `AXSelectedTextRange`, `AXChildren`, `AXRole`, `AXSubrole`, `AXValue`, `AXHidden`, and optional DOM/font hints. Password/secure text fields and their subtrees are rejected, and ancestors containing a secure field do not contribute aggregate values. Editable form controls below the focused root (text fields, text areas, combo boxes) are excluded from continuation; a focused editor's own text still contributes. Duplicate parent/child `AXValue` records are suppressed while distinct descendants and legitimate repeated sibling text are kept. The recursive walk ignores menu/menubar/toolbar nodes, transports AX roles and flags in child order, and reports a clear continuation failure when an app exposes no text tree.

Safari/WebKit generally exposes an `AXWebArea` subtree; Chromium-family browsers expose `AXWebArea` or `AXScrollArea`/groups depending on version and page content. Firefox and desktop editors are best-effort and depend on their Accessibility implementation. The current native walk does not inject JavaScript or use a browser extension.

Pure Blood continuation classification consumes those structured AX records and handles table/grid/row/cell, landmark footer/header/navigation/sidebar/menu/toolbar roles, hidden flags, and code hints. Code is skipped only with a direct `Code`/DOM hint, monospaced signal, or conservative combinations of braces, `=>`, `function`/`def`/`const`, and semicolon/parenthesis patterns. Ordinary prose containing one symbol is not skipped. Chromium and Safari may not expose DOM class lists or font metadata consistently, so code detection is explicitly best-effort.

The Option-Command-R hotkey is registered as a routed UI hotkey. The native shim registers global selection monitors, a global pointer tap, and a local window hook that forward in-app mouse events to the UI host; selection gestures trigger auto-read only when the app, range, or text changes. Periodic audio/request polling runs from one explicit tick timer. When the in-app controls bring Bekhoon forward, selection queries target the last active external app. Bekhoon never reads from its own window. Continuation starts from the AX selection range when the focused root exposes a string value; otherwise it uses a unique whitespace-normalized selection match across structured node boundaries, and ambiguous matches produce no continuation. If the host does not expose a matching document, only the selection is read and the status says `Couldn't read the rest of the page`.

## Tests and fixtures

`logic_tests.blood` covers saved endpoint fixtures, live catalog fixture parsing, voice/format extraction, pricing units, benchmark fallback, sentence-boundary chunking, continuation point/filtering, AX skip categories, and omission of unsupported `voice` request fields. `fixtures/audio_speech_models.json` and `fixtures/speech_models.json` are captured public OpenRouter responses; tests do not make network requests.

The Objective-C bridge uses Foundation `NSURLSession` with the system trust store and runs requests asynchronously, plus ApplicationServices Accessibility, AppKit monitors, Security Keychain, and AVFoundation playback; the UI host registers the Carbon hotkey. No API key is passed to a subprocess. There is no local-TTS, browser-extension, OCR, PDF/EPUB, or non-macOS implementation.
