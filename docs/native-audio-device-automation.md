# Native audio: physical-device automation from a Mac

Research date: 2026-11-19. Scope: the PenhaS Kotlin/Swift recording and upload POC.

## Conclusion

Yes: after device authorization and, on iOS, signing setup, a Mac can build, install, drive tests, and collect results from connected phones. USB alone is not the complete setup. Most repeatable recording/upload checks can be automated; real calls, audio-route changes, locked-device behavior, and battery/OEM conditions still need a small assisted qualification suite. This is a proposed harness, not an already implemented device test suite.

## Initial setup

| Android | iPhone |
| --- | --- |
| Enable Developer options and USB debugging. Unlock and accept the Mac's RSA authorization prompt. Confirm with `adb devices`. macOS does not need a Windows OEM USB driver. [1] | Pair/trust the Mac, enable Developer Mode (including restart and on-device confirmation), and use Xcode compatible with the device OS. [2][3] |
| Development APK can be installed and exercised through ADB and instrumented UI Automator tests. [1][4] | Configure development signing/provisioning for the app and test runner. Xcode supports a personal Apple Account, but available entitlements/profiles must match this app. A simulator build is not installable on the phone. [3] |

Trust prompts, account login, passcode entry, and Developer Mode confirmation are user actions. They should not be treated as steps the test runner can bypass.

Local inspection: this Mac has Xcode 26.2. `xcrun devicectl help device` exposes install, process, file-copy, reboot and diagnostic commands; its supported machine-readable interface is `--json-output`. Device control is not itself a UI-test framework. Apple's current online docs may show newer UI terminology than this installed Xcode.

## Recommended harness

Use a host-side runner to orchestrate the existing isolated Python/MiniStack stack and device tests:

1. Discover an explicitly selected device and validate setup.
2. Build/install a development app with native audio enabled and a disposable test account.
3. Use Flutter integration tests for app/plugin behavior, Android UI Automator and iOS XCTest/XCUITest for OS-facing interactions. Flutter's official `integration_test` cannot operate native permission dialogs or notifications. Flutter docs suggest Patrol as an alternative, but compatibility with this project's Flutter 3.27.3 must be checked before selecting a version. [4][5][6]
4. Have the Mac play a known audio fixture through a speaker near the phone while the app records through its real microphone.
5. Exercise foreground/background, segment rotation, stop/restart, backend outage, and recovery scenarios.
6. Collect device-side journals/WAVs through development-only access or explicit test exports, backend receipts, S3 originals, logs, and test results.
7. Assert local WAV SHA-256 equals the stored S3 original; check retained files, duration, sequence continuity, duplicate-retry receipts, and visible interruption state.

The existing host Swift/Kotlin tests generate PCM and prove storage/upload behavior; they do not open a phone microphone. A speaker-to-microphone test adds the hardware path. Do not compare its waveform byte-for-byte with the source fixture: room acoustics, gain, and microphones change the signal. Use recognizable time/frequency markers and tolerances for acoustic checks; use exact hashes only between the captured file and its uploaded original. This is a proposed measurement method, not a platform guarantee.

Keep host orchestration alive when the app is killed: an in-app test runner may die with the process under test. Capture evidence before recovery as well as afterward. A forced termination test is not proof of behavior under every OS low-memory termination.

## Backend connectivity

Android USB supports ADB reverse forwarding: for this stack, `adb -s DEVICE_SERIAL reverse tcp:18000 tcp:18000`, then configure the app endpoint as `http://127.0.0.1:18000`. The emulator alias `10.0.2.2` is not the physical phone's route to the Mac. [7]

For iPhone, use a reachable development HTTPS endpoint or deliberately configured LAN access. Do not assume the Android ADB tunnel exists on iOS; `127.0.0.1` on the phone refers to the phone. The current Compose backend binds to Mac loopback only, so LAN access needs an explicit development-only proxy/binding change. Local HTTP may also need development transport-security and local-network permission configuration. USB pairing does not, by itself, expose the backend.

## Automation coverage and limits

| Scenario | Practical approach | Qualification limit |
| --- | --- | --- |
| Start/stop, rotate, max duration, rapid restart | Device integration/UI tests | Must check actual persisted audio, not only success callbacks. |
| Permission allow/deny | Native UI automation; XCUITest interruption monitors where appropriate [4][6] | Dialog text/state varies by OS; initial device trust is separate. |
| Record while app is backgrounded | Home/background actions, then inspect files and upload receipts | Repeat with a standalone app and no debugger attached. Apple documents running without the debugger. [3] |
| Screen off / locked | Android device-control tests; assisted iPhone qualification | Apple's documented `XCUIDevice.Button` enum has no general lock/power button. Do not promise portable iPhone lock/unlock automation based on private APIs. [8] |
| Server unavailable, 5xx, delayed acknowledgement | Host-controlled test endpoint/proxy | This tests transport/application failure, not every radio/connectivity transition. |
| Original retained after upload and crash | Export journal/files, relaunch, verify exact checksums | Avoid uninstalling or clearing app data as a substitute for crash testing. |
| Doze / battery restrictions | Android documented ADB idle controls, with cleanup [9] | USB charging changes conditions; run separate unplugged sessions. Restore battery simulation/idle state after tests. |
| Phone calls / Bluetooth disconnect / competing microphone | Assisted tests, or additional controlled hardware/apps | A single USB cable cannot generate all real external interruptions. |
| OEM killing, thermal pressure, low battery, reboot unlock | Longer real-device qualification | No guarantee that a short scripted run reproduces all operating conditions. |

### Force-stop is not ordinary backgrounding

On iOS, system-managed background URLSession transfers can survive normal system termination, but swiping the app away cancels transfers and prevents automatic relaunch; the user must relaunch before transfers begin again. Recording itself cannot continue after its process is killed. Test preservation/recovery, not uninterrupted recording after termination. [10]

Android force-stop places the package in a stopped state until user interaction. Android 15 additionally cancels pending intents. Treat force-stop/relaunch recovery separately from routine background recording and WorkManager retries. [11]

## Proposed first device suite

Start with one Android phone because USB backend forwarding and system control are straightforward; add one signed iPhone next. For each:

- Record a known acoustic fixture through several segment boundaries.
- Background while recording; check duration, markers, and missing/duplicated segments.
- Stop and restart rapidly; verify independent sessions and no overwritten originals.
- Make the backend unavailable, record, restore service, and verify eventual receipt and retained local originals.
- Terminate mid-segment, relaunch, and verify recovery of persisted samples.
- Retry an already accepted upload and verify one logical backend segment.
- Run assisted screen-lock, real-call, and Bluetooth-route interruption checks.
- Repeat an unplugged/no-debugger session using a reachable backend.

Current repo inspection found no `integration_test` or Patrol dependency in `pubspec.yaml`; `e2e/` contains screenshots and an environment file. Existing native host tests and successful app builds are a foundation, not this device suite. No phone automation or device qualification was performed during this research.

## Primary sources

1. Android ADB, device authorization: https://developer.android.com/tools/adb ; hardware-device setup: https://developer.android.com/studio/run/device
2. Apple Developer Mode: https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device
3. Apple physical devices, signing, no-debugger runs: https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices
4. Android UI Automator: https://developer.android.com/training/testing/other-components/ui-automator-legacy
5. Flutter integration testing limits: https://docs.flutter.dev/testing/overview ; plugin testing: https://docs.flutter.dev/testing/testing-plugins
6. Apple UI interruption handling: https://developer.apple.com/documentation/xctest/handling-ui-interruptions
7. Android reverse forwarding: https://developer.android.com/develop/ui/views/layout/webapps/access-local-server
8. Apple public device buttons: https://developer.apple.com/documentation/xcuiautomation/xcuidevice/button
9. Android Doze testing: https://developer.android.com/training/monitoring-device-state/doze-standby
10. Apple background transfer lifecycle: https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)
11. Android stopped-state behavior: https://developer.android.com/about/versions/15/behavior-changes-all#stopped-state

Sources consulted using Context7 and Apple's official documentation JSON. Proposed harness design and acoustic validation recommendations are engineering conclusions, not claims that these tests already exist or have passed.
