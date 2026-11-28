# Threat model

## Scope and assumptions

This model covers ZoomIt's capture, settings, media, and input-synthesis
boundaries, with the new DemoType Clear operation assessed explicitly.
The user controls their own session and chooses scripts and destinations.
macOS and framework consent enforcement are trusted. An attacker may supply
files, media, pasteboard content, or another application's visible content.
Local same-user compromise is not prevented by a preferences button.

## Threats and mitigations

| Boundary / threat | Existing control and Clear impact |
| --- | --- |
| Capture or audio without consent / information disclosure | macOS privacy authorization remains required. Clear does not capture, request permissions or enable recording/dictation. |
| Untrusted script / tampering or unintended input | DemoType reads only a selected file and retains its size, decoding and control validation. Clear removes that source; no clipboard-source fallback is introduced. |
| Cached script replay after deselection / spoofed intent | The empty-path guard precedes cache reuse. A regression warms the cache, clicks Clear and requires the existing no-source error. |
| Accidental script deletion / denial of service | Clear changes only the stored path; no filesystem operation is performed. The regression compares the original file bytes after clearing. |
| Settings clobber / tampering | The existing complete-settings save is retained; the regression compares all settings before and after changing only the file selection. Concurrent external same-user preference edits retain existing semantics. |
| Unexpected interruption of active typing / availability | Clear does not call the mode coordinator or cancel a task. Active typing continues with its existing loaded script; the cleared setting applies to the next activation. |
| Canceled picker / unintended source replacement | Selection is committed only after `.OK` and a returned URL; cancellation returns without mutation. Browse remains enabled after Clear. |
| UI indicates a source that no longer exists / spoofing | Path text and Clear enabled state are updated together, including when settings reopen. File deletion outside ZoomIt retains existing load-error behavior. |
| Untrusted image/video / denial of service or corruption | Existing capture, decoder, export and resource-access boundaries are unchanged; Clear does not route data to these components. |
| Clipboard or saved output / information disclosure | Existing explicit copy/save and script paste operations remain user-driven. Clear does not read, publish or overwrite the pasteboard. |
| Sandbox escape / elevation of privilege | DemoType and Clear compile out of the App Store product. No entitlements, privileged processes or process-identity handling are added. |
| External speech recognition / information disclosure | Optional Apple Speech behavior and permission prompts are unchanged; Clear has no network or speech operation. |

## Residual risks and non-goals

Scripts can intentionally type sensitive text into the focused application.
Clearing a path is not a secure erase operation: it does not erase file bytes,
in-flight text, historical preferences, backups or another application's data.
It deliberately does not stop active typing; the existing hotkey/Escape flow
remains responsible for cancellation. Clearing does not revoke OS permissions
or change the security of a selected file that the user later reselects.

## Assurance and performance

The functional regression uses a temporary file and isolated preferences,
checks real control behavior and persistence, preserves all unrelated settings,
and rejects stale source reuse. Existing DemoType decoding and input-boundary
self-tests remain in place; the App Store surface test confirms DemoType is
excluded. Clear adds no file-size-dependent work, timers or per-frame overhead.
Future optimizations should retain the pre-cache empty-source guard.
