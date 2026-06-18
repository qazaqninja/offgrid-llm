# Off-Grid Engine Spike

A throwaway iOS app that answers one question: **does a GGUF model stream tokens
on your iPhone with the network off?** If yes, the whole off-grid runner is real
and everything after is polish. This is not the app, it is the probe.

It loads a small bundled model (`Qwen2.5-1.5B-Instruct`, Q4) through
[`LocalLLMClient`](https://github.com/tattn/LocalLLMClient) (a Swift wrapper over
llama.cpp), streams the reply, and shows a live tokens/sec readout. There is **no
network code at all**, so airplane mode is just the visible proof that inference
is fully on-device.

## What you need

- macOS with **Xcode 26+** (the Liquid Glass UI requires the iOS 26 SDK)
- A **real iPhone on iOS 26**, model 12 or newer (A14+). The llama.cpp Metal
  backend does **not** run in the Simulator, so a physical device is required.
- A free Apple ID is enough for signing (7-day provisioning, fine for a spike).
- Deployment target is **iOS 26.0** (set in project.yml). Liquid Glass is iOS
  26-only; for older-OS support you'd guard glass calls with `if #available(iOS 26, *)`.

## Step 1 — get the model (~1.1 GB, one time)

From this `engine-spike/` folder:

```sh
curl -L -o LocalLLMSpike/qwen2.5-1.5b-instruct-q4_k_m.gguf \
  "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf?download=true"
```

The file must land at `LocalLLMSpike/qwen2.5-1.5b-instruct-q4_k_m.gguf`. The app
loads it by that exact name (`ContentView.swift`, `modelResourceName`).

Smaller/alternative models if you want to swap (rename the file or update
`modelResourceName` to match):
- `bartowski/Llama-3.2-1B-Instruct-GGUF` → `Llama-3.2-1B-Instruct-Q4_K_M.gguf` (~0.8 GB, lightest)
- `bartowski/Qwen2.5-1.5B-Instruct-GGUF` → `Qwen2.5-1.5B-Instruct-Q4_K_M.gguf` (~1.0 GB)
- `bartowski/gemma-2-2b-it-GGUF` → `gemma-2-2b-it-Q4_K_M.gguf` (~1.7 GB, 6 GB-RAM devices only)

## Step 2 — make the project

### Fast path (XcodeGen)

```sh
brew install xcodegen   # if you don't have it
xcodegen generate
open LocalLLMSpike.xcodeproj
```

`project.yml` wires the package, the iOS 17 target, and bundles the `.gguf`
automatically (it sits in the `LocalLLMSpike/` sources folder).

### Manual path (no XcodeGen)

1. Xcode → File → New → Project → iOS → **App**. Name `LocalLLMSpike`,
   Interface **SwiftUI**, Language **Swift**. Uncheck tests/Core Data.
2. Target → General → Minimum Deployments → iOS **17.0**.
3. File → **Add Package Dependencies…** → paste
   `https://github.com/tattn/LocalLLMClient` → Dependency Rule **Branch: `main`**
   → Add Package. Link products **`LocalLLMClient`** and **`LocalLLMClientLlama`**
   to the app target. (Skip MLX / FoundationModels — not needed for GGUF.)
4. Delete the generated `ContentView.swift` / app file and drag in the two files
   from `LocalLLMSpike/` here (`LocalLLMSpikeApp.swift`, `ContentView.swift`).
5. Drag `qwen2.5-1.5b-instruct-q4_k_m.gguf` into the project. Check **Copy items
   if needed** and confirm it appears under Target → Build Phases → **Copy Bundle
   Resources**.

## Step 3 — run it

1. Pick your **real iPhone** as the destination (not a Simulator).
2. Target → Signing & Capabilities → set your **Team**.
3. Run. First build is slow and the app is large (it compiles llama.cpp + Metal).
4. Wait for **Ready**, type a prompt, hit send. Tokens should stream in with a
   tok/s number ticking.

## The actual test (go / no-go)

1. With the app on **Ready**, ask something. Confirm it streams a coherent reply.
2. **Turn on Airplane Mode.** Ask again. It still answers, same speed.
3. Note the **tok/s**. On an A17 Pro expect ~15-30; on A14-A16 expect roughly
   ~5-15 with this 1.5B model.

If step 2 works, the engine bet is validated: real on-device inference, fully
offline, on a phone. That is the green light for the design doc's build plan.
If it crashes on load, see Memory below.

## Gotchas (the ones that actually bite)

- **Simulator won't work.** Metal in the Simulator can't run llama.cpp's
  shaders. Real device only.
- **Memory.** A 1.5B Q4 model is ~1.2-1.6 GB resident and fits the default
  per-app limit on iPhone 12+, so this spike needs **no special entitlement**.
  Only if you later load bigger models and see silent app kills (jetsam) do you
  add `com.apple.developer.kernel.increased-memory-limit` via Signing &
  Capabilities (best-effort, and a paid account makes it reliable).
- **Free-account signing** expires after 7 days; just re-run to re-sign.
- **tok/s is approximate** — it counts streamed chunks (~one token each), good
  enough for a go/no-go, not a benchmark.
- **First build** pulls and compiles llama.cpp; be patient, then it caches.

## Troubleshooting (real issues hit setting this up)

- **Clone fails: `curl 92 HTTP/2 stream ... CANCEL` / `early EOF` / `invalid
  index-pack output`.** `LocalLLMClient` vendors llama.cpp as a git submodule and
  pulls a big graph (MLX, swift-syntax, NIO). HTTP/2 cancels these large clones on
  flaky networks. Fix once, globally:
  ```sh
  git config --global http.version HTTP/1.1
  git config --global http.postBuffer 524288000
  ```
  Then in Xcode: File > Packages > Reset Package Caches. (Revert later with
  `git config --global --unset http.version` if you want HTTP/2 back.)
- **`Macro "LocalLLMClientMacrosPlugin" must be enabled`.** The package uses Swift
  macros. In Xcode, click **Trust & Enable** on the prompt (one time). Headless
  `xcodebuild` needs `-skipMacroValidation`, and even then builds the macro plugin
  for the host poorly — just build in Xcode, which handles macros natively.
- **`already exists unexpectedly` during resolve.** Two resolvers hit the same
  DerivedData. Never run `xcodebuild -resolvePackageDependencies` on the CLI while
  Xcode has the project open. Pick one. To recover: quit Xcode, then
  `rm -rf ~/Library/Developer/Xcode/DerivedData/LocalLLMSpike-*` and reopen.
- **`utils.h: 'memory' file not found` / `could not build module
  'LocalLLMClientLlamaC'`.** `<memory>` is a C++ stdlib header; the package's C++
  module isn't being compiled as C++ because its module map lacks `requires
  cplusplus`, so the app target must opt into C++ interop. Set
  `SWIFT_OBJC_INTEROP_MODE = objcxx` on the **app target** (project.yml already
  has it). In the Xcode UI: app target > Build Settings > search
  "interoperability" > **C++ and Objective-C Interoperability** > set to
  **C++ / Objective-C++**. (This is exactly what the repo's Example app does.)
- **`'glassEffect' is only available in iOS 26.0 or newer`** (or similar for
  `GlassEffectContainer` / `.glassProminent`). The deployment target is still
  below 26. Set the **app target > General > Minimum Deployments > iOS = 26.0**
  (project.yml already specifies it; a fresh `xcodegen generate` applies it).
- **`Could not establish a secure connection to the device`.** Unlock the iPhone
  and tap **Trust This Computer**.

## After the spike succeeds

This bundles the model. The real app (per the design doc) downloads it instead,
so it ships small and users pick models. That path uses
`LocalLLMClientUtility`'s `FileDownloader(source: .huggingFace(id:globs:))` to
fetch into Application Support on first launch, then loads the resulting file URL
the same way this spike loads the bundled one. Verify that downloader API against
the repo before building on it; this spike deliberately avoids it to stay on
fully-verified ground.

Then: model picker, RAM-fit check (`os_proc_available_memory()`), the off-grid
UI, TestFlight. See the design doc in `~/.gstack/projects/local-ai/`.

---

API verified against `tattn/LocalLLMClient` `main` on 2026-06-17 (factory
`LocalLLMClient.llama(url:parameter:)` → `LlamaClient`; `client.textStream(from:)`
is `async throws`, yields `String` chunks). Pinned to branch `main`, so if a
later commit changes the API, re-check before assuming this still compiles.
If you `git init` here, gitignore the `.gguf` (it's 1.1 GB).
