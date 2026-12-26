# Bekhoon

Bekhoon is a native macOS read-aloud utility written in Blood 0.0.23. Select text in Safari, Chrome, Arc, Firefox, TextEdit, Notes, Mail, or another Accessibility-enabled app, then press **Option-Command-R**. The app can also react to mouse-up selection events and has explicit Read/Stop controls.

Selected text is synthesized with OpenRouter's `POST /api/v1/audio/speech`. A best-effort Accessibility tree walk extracts text after the selection for continuation. Automatic continuation can skip tables, footers/headers, code blocks, and navigation/sidebar chrome. Explicitly selected text is never filtered.

## Build and launch

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood pkg lock
blood check
blood test
blood lint
scripts/build-app.sh
open Bekhoon.app
```

`scripts/build-app.sh` builds `bekhoon.main`, assembles `Bekhoon.app/Contents`, installs `resources/Info.plist` with bundle identifier `com.banihas.bekhoon`, and ad-hoc signs it. The app targets macOS 15+ on Apple Silicon.

Grant **System Settings → Privacy & Security → Accessibility → Bekhoon**. The app's Accessibility button opens the corresponding settings pane. A signed `.app` is required: running a bare Blood binary causes macOS to attribute Accessibility permission to the terminal instead.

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

The picker shows model id/name, provider, catalog voices, playable output formats, published character limits, pricing, and `benchmarks.design_arena` quality when available. It prefers the `text-to-speech` benchmark category and falls back to `audiorealism`; missing benchmarks display **Not benchmarked**. Pricing keeps units visible: character rates, token rates for Gemini/GPT-like models, and second-based Seed rates are not conflated. The displayed value is an estimate when the endpoint does not publish an explicit unit.

Voice previews use the same synthesis/playback path as reading. `mp3` and `wav` are playable. PCM-only entries are listed but are not previewed because their sample format/rate is not guaranteed by the public catalog response.

## Accessibility extraction limits

The Objective-C shim uses `AXUIElementCreateSystemWide`, the focused element, `AXSelectedText`, `AXChildren`, `AXRole`, `AXSubrole`, and `AXValue`. Password/secure text fields are rejected. The recursive walk ignores menu/menubar/toolbar nodes, preserves AX child order, and reports a clear continuation failure when an app exposes no text tree.

Safari/WebKit generally exposes an `AXWebArea` subtree; Chromium-family browsers expose `AXWebArea` or `AXScrollArea`/groups depending on version and page content. Firefox and desktop editors are best-effort and depend on their Accessibility implementation. The current native walk does not inject JavaScript or use a browser extension.

Pure Blood continuation classification handles AX table/grid/row/cell, landmark footer/header/navigation/sidebar/menu/toolbar roles, hidden/offscreen flags, and duplicate text. Code is skipped only with a direct `Code`/DOM hint, monospaced signal, or conservative combinations of braces, `=>`, `function`/`def`/`const`, and semicolon/parenthesis patterns. Ordinary prose containing one symbol is not skipped. Chromium and Safari may not expose DOM class lists or font metadata consistently, so code detection is explicitly best-effort.

The Carbon hotkey and global mouse-up monitor are registered by the native shim. Bekhoon never reads from its own window. Continuation uses the selected-text match in the extracted document as a fallback point; if the host does not expose a matching document, only the selection is read and the status says `Couldn't read the rest of the page`.

## Tests and fixtures

`logic_tests.blood` covers saved endpoint fixtures, live catalog fixture parsing, voice/format extraction, pricing units, benchmark fallback, sentence-boundary chunking, continuation point/filtering, AX skip categories, and omission of unsupported `voice` request fields. `fixtures/audio_speech_models.json` and `fixtures/speech_models.json` are captured public OpenRouter responses; tests do not make network requests.

The Objective-C bridge uses Foundation `NSURLSession` with the system trust store, ApplicationServices Accessibility, AppKit monitors, Security Keychain, Carbon hotkeys, and AVFoundation playback. No API key is passed to a subprocess. There is no local-TTS, browser-extension, OCR, PDF/EPUB, or non-macOS implementation.
