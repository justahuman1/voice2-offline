# Speak2

macOS menu-bar speech-to-text app. Record via global hotkey, transcribe on-device with Parakeet (FluidAudio), paste at cursor.

## Build & Run

```bash
./run.sh
```

`run.sh` reuses the executable when the build inputs are current. It uses Xcode with its Metal toolchain when available. With Command Line Tools alone, it builds with SwiftPM and installs a checksum-verified MLX Metal library beside the executable. Keep the wheel and library pins in sync with the pinned MLX source. `./run.sh setup` prepares the build without launching.

**Do not use `swift run`** — it runs the binary as a child process, which prevents `NSStatusItem` from rendering in the menu bar.

Requires Terminal to have Accessibility permission (System Settings > Privacy > Accessibility) for global hotkeys and paste simulation.

`build.sh` wraps the binary in a `.app` bundle; avoid it for development. The ad-hoc code signature changes on every rebuild, breaking Accessibility permission grants.

## Design Principles

- **Keep it simple.** Prefer the dumbest thing that works. Avoid layered abstractions, fallback chains, and "clever" solutions. Three lines of obvious code beats a two-path strategy.
- **No fragile timing.** Avoid `sleep`, `usleep`, `DispatchQueue.asyncAfter` as load-bearing correctness mechanisms. If something only works with a delay, the approach is wrong.
- **Dependencies.** KeyboardShortcuts, FluidAudio, and Kokoro/MLX for local text-to-speech. No SwiftUI app lifecycle — raw NSApplication + AppDelegate.
- **No .app bundle required.** `run.sh` launches the built executable directly. Menu bar icon works with `.accessory` activation policy.

## Architecture

AppDelegate-driven, no SwiftUI app lifecycle. State machine in AppDelegate orchestrates recording flow:

```
Idle → Recording → Processing → Done/Error → Idle
                 ↘ Cancelled → Idle
```

Key components:
- `AppDelegate` — owns status item, state machine, wires everything
- `AppState` — `@Observable` shared state
- `AudioRecorder` — Swift actor in `Speak2Kit`, AUHAL input capture + `AVAudioConverter` resample to 16kHz
- `EngineManager` / `ParakeetEngine` — FluidAudio transcription
- `PasteService` — clipboard + CGEvent Cmd+V
- `GlowOverlay` — borderless window, bottom-edge color bar
- `HotkeyManager` — KeyboardShortcuts wrapper

## Learnings & Gotchas

### macOS App Lifecycle (SPM executable)
- `NSApplication.shared` + `MainActor.assumeIsolated { app.run() }` is the bootstrap pattern.
- `.accessory` activation policy = no dock icon, menu bar only. Works fine from a bare binary.
- Previous sessions wrongly concluded menu bar icon doesn't render via `swift run` — it does. The testing methodology (using `timeout` command, buffered stdout) gave false negatives.

### Paste Simulation
- CGEvent Cmd+V is the industry standard (Maccy, Alfred, etc.). There is no better macOS API for cross-app text insertion.
- `kAXSelectedTextAttribute` (Accessibility API) looks promising but many apps (terminals, Electron) report it as settable without actually supporting it. Don't use it.
- `keyUp` event should NOT have `.maskCommand` flag — only `keyDown` needs it.
- The current `usleep(20_000)` between keyDown/keyUp is unfortunate but seems necessary. Would like to eliminate it.

### Permissions
- Accessibility permission is keyed to code signature hash. Ad-hoc signatures change on every rebuild, so `.app` bundles lose their grant after each `swift build`.
- For development: grant Accessibility to Terminal.app, run via `swift run`.
- `AXIsProcessTrustedWithOptions` with prompt option triggers the system dialog.

### Audio Recording (AUHAL)
- On AUHAL (`kAudioUnitSubType_HALOutput`), bus `1` `kAudioUnitScope_Input` holds the hardware device stream format (e.g. 48 kHz), while `kAudioUnitScope_Output` is the client format (defaults to 44.1 kHz before init). Always read the hardware sample rate from `kAudioUnitScope_Input` on element `1` and match `kAudioUnitScope_Output` to that sample rate — mismatched rates cause `AudioUnitRender` to fail on every callback with `-10863` (`kAudioUnitErr_CannotDoInCurrentContext`).
- Ensure `kAudioUnitProperty_MaximumFramesPerSlice` is at least `kAudioDevicePropertyBufferFrameSize` before initializing AUHAL to avoid `-10874` (`kAudioUnitErr_TooManyFramesToProcess`) on large-buffer devices.
- Convert from hardware sample rate to 16 kHz via `AVAudioConverter` (Parakeet requirement).

### Storage
- Uses `~/Library/Application Support/Speak2/` — not `~/Documents/` (avoids macOS Documents permission prompt).

## Tests

```bash
swift test
```

17 tests in Speak2KitTests covering TextReplacements and TranscriptionHistory.
