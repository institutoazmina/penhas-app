# Native recording app checks

Build with `--dart-define=PENHAS_NATIVE_AUDIO=true`. Install the build on an
Android device/emulator or iOS simulator, authenticate with a disposable test
account, grant microphone permission, and open the Help Center.

Run from the repository root:

```sh
maestro --device "$DEVICE_ID" test -e APP_ID="$APP_ID" e2e/maestro/native-audio.yaml
```

The flow records at least five seconds, backgrounds and foregrounds the app
without stopping its process, manually pauses, checks that captured duration
remains unchanged through another background/foreground cycle, resumes, checks
the estimated gap details, then stops recording. It asserts visible native state
and duration. It does not clear application data or credentials.

Use the installed build's application/bundle identifier for `APP_ID`.
Record device model, OS, build revision, Maestro version and the command outcome
alongside each run. Run only with a test recording environment.

## Evidence status

2026-11-30: flow authored; device execution pending. No Android device was
connected and no iOS simulator was booted when checked. Native persistence and
Flutter presentation tests have run separately.

Maestro's documented local iOS support is simulator-only; physical-iPhone
microphone/background qualification follows `docs/native-audio-device-automation.md`.
This UI flow cannot establish retained-byte integrity or interruption coverage;
those require the native/backend checks and acoustic device protocol.

References:
- https://docs.maestro.dev/api-reference/commands/launchapp
- https://github.com/mobile-dev-inc/maestro-docs/blob/main/introduction/get-started/supported-platform/ios/uikit.md
# Evidence export

Build with `--dart-define=PENHAS_NATIVE_AUDIO=true`. Start on **Minhas gravações**
with a signed, synchronized test session first in the list.

- `evidence-export-denied.yaml`: use an authenticated account whose first
  recording lacks download permission. Checks the visible denial and retry action.
- `evidence-export-share.yaml`: grant download access to the first recording.
  Set `SHARE_SHEET_TEXT` to a stable system chooser label for the OS/locale.
  Checks that an explicit action opens the native chooser.

```sh
maestro test -e APP_ID=YOUR_APP_ID e2e/maestro/evidence-export-denied.yaml
maestro test -e APP_ID=YOUR_APP_ID -e SHARE_SHEET_TEXT=YOUR_SYSTEM_LABEL e2e/maestro/evidence-export-share.yaml
```

Device acceptance additionally requires selecting a Files/share destination,
reopening the saved ZIP, cancelling the chooser, testing iPad anchoring, and
running the standalone verifier on the saved package. Chooser selection alone
does not establish successful persistence or cryptographic verification.

These new flows have not been executed: the latest probe found no attached
Android device and no booted iOS simulator.
