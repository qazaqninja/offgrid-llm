# local-ai

Off-grid, on-device LLM chat for iOS. Runs any open **GGUF** model fully offline
(no network at inference time) via llama.cpp, wrapped by the
[`LocalLLMClient`](https://github.com/tattn/LocalLLMClient) Swift package.
SwiftUI, Claude-style warm UI. Currently a working spike under `engine-spike/`.

## Layout
- `engine-spike/project.yml` — XcodeGen spec and **source of truth for the Xcode
  project. Never hand-edit `*.xcodeproj` — regenerate it.**
- `engine-spike/LocalAI/LocalAIApp.swift` — app entry (`@main struct LocalAIApp`).
- `engine-spike/LocalAI/ContentView.swift` — everything else: data models,
  `ModelManager`, `ChatStore`, `Theme`, a small Markdown renderer, and all views.
  Monolith for now; split into per-concern files if it grows.
- Gitignored (never commit): the `.gguf` model (~1 GB), `build/`, generated `*.xcodeproj`.

## Build & run
1. `cd engine-spike`
2. Fetch the model (~1 GB, once): see README Step 1 (`curl` into `LocalAI/`).
3. `xcodegen generate` (needs `brew install xcodegen`) → produces `LocalAI.xcodeproj`.
4. Open it, set your Team, **run on a real iPhone (iOS 26+)**. The iOS Simulator
   renders the UI fine on Apple-silicon Macs, but a physical device is the real target.

## Gotchas (learned the hard way — keep these)
- **C++ interop is required.** `SWIFT_OBJC_INTEROP_MODE = objcxx` on the app target
  (set in `project.yml`). Without it the build fails with `utils.h: 'memory' file
  not found` — llama's C wrapper pulls in the C++ stdlib, and the package's module
  map lacks `requires cplusplus`, so the consumer must opt in.
- **Package clones fail on HTTP/2.** `LocalLLMClient` vendors llama.cpp as a git
  submodule plus a large graph (MLX, swift-syntax, NIO). If resolution dies with
  `curl 92 ... CANCEL` / `early EOF`, run: `git config --global http.version HTTP/1.1`.
- **Build in the Xcode GUI.** Swift macros (`LocalLLMClientMacrosPlugin`) only build
  reliably there; headless `xcodebuild -target …` fails on the macro host plugin.
  Scheme-based `xcodebuild -scheme … -skipMacroValidation` does work (e.g. Simulator CI).
- **One resolver at a time.** Don't run `xcodebuild -resolvePackageDependencies` while
  Xcode has the project open — they fight over DerivedData (`already exists unexpectedly`).

## Conventions
- **No AI attribution in commits or PRs** (no `Co-Authored-By`, no "Generated with…").
- Edit `project.yml`, never the `.xcodeproj`.
- Verified `LocalLLMClient` API (see `ContentView.swift`): `LocalLLMClient.llama(url:parameter:)`
  → `LlamaClient`; `client.textStream(from:)` is `async throws` and yields `String`
  chunks; multi-turn = `LLMInput.chat([.system/.user/.assistant])` rebuilt each send
  (LLMInput types aren't `Codable`, so history is persisted as our own JSON).

## Design
Matches the Claude iOS app: warm palette (ivory `#FAF9F5` / charcoal `#262624`,
coral accent `#D97757`), flat (no glass, no shadows). Assistant replies render as
plain Markdown on the background (no bubble); the user turn gets a subtle tonal
bubble. Native `NavigationStack` push/pop: the chats list is the root, a chat is
pushed on top. Launches into the current chat; its back button pops to the list
(slides in from the left), tapping a chat pushes it (from the right). All
color/spacing tokens live in the `Theme` enum.
