# Security architecture

## Scope and assets

ZoomIt for Mac is a per-user macOS 14+ menu-bar application. Assets include
captured display pixels, saved images and video, speech transcripts, microphone
and camera streams, user-selected DemoType scripts, and persisted preferences.
The application has no privileged helper or service and does not elevate.

## Components and data flows

- Settings uses AppKit controls and `SettingsStore` to persist preferences in
  per-user `UserDefaults`. Hotkey registration and mode coordination consume
  those settings on the main actor.
- Capture, snipping, recording and mirroring consume ScreenCaptureKit display
  frames. Outputs remain in memory, go to the pasteboard, or are saved through
  the existing destination-selection flow.
- OCR uses Vision. Optional snip dictation uses AVFoundation and Apple Speech,
  preferring on-device recognition when supported. Apple's normal recognizer
  can require its service; there is no new network path in this port.
- Annotation, zoom and timer overlays render captured content using AppKit and
  CoreGraphics. Recording exports through the existing media pipeline.
- Homebrew DemoType loads only its configured file, validates size and encoding,
  parses the script, and emits keyboard events or explicit script paste blocks.
  It does not discover scripts from the general pasteboard.
- The App Store compiler condition excludes DemoType. User-selected break and
  snip resources use security-scoped bookmarks in the sandboxed product.

## Trust and consent boundaries

macOS controls Screen Recording, Microphone, Speech Recognition, Camera, and
the event-access permissions required by interactive features. Settings and
activation must not bypass those controls. External files, pasteboard content
and media are untrusted inputs. Per-user preferences are configuration, not
authorization. The destination application receiving DemoType output is
outside ZoomIt's trust boundary.

## DemoType Clear

Clear writes an empty `demoTypeFile` through the existing settings store and
updates the displayed path and button enabled state on the main actor. It
neither opens nor removes the script file, changes other settings, invokes a
mode command, nor cancels active typing. On the next inactive activation,
the existing empty-path guard runs before the source-cache lookup and reports
the no-file error. A canceled file picker never calls the selection setter.
There are no new entitlements, dependencies, telemetry, network requests,
clipboard-source fallbacks, or settings schema changes.

## Error handling, lifetime and performance

File decoding and no-source errors retain the existing user-visible alert.
The settings persistence interface is unchanged. Clear performs one existing
settings save and constant-size control updates; it does not read the file,
add polling or schedule asynchronous work. Button references are weak and
owned by the view hierarchy. No PID-based identity or process action is added.

## Verification

Self-tests click the real Clear button, verify persistence and unchanged
settings/file contents, reject a previously cached source, and reselect the
file. Both standard and App Store build surfaces are validated by the
branch-scoped macOS workflow. Vulnerability reporting remains governed by
the repository's root `SECURITY.md`.
