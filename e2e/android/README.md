# Process-death / reboot acceptance

`recovery_acceptance.py` runs on the host so killing the app does not kill the
test controller. It uses ADB `run-as` on a **debuggable test build**, examines the
actual WorkManager database, compares retained encrypted originals by SHA-256,
and checks local receipt bindings and stability through repeated launch.
It does not read credential preferences or key files.

## Prepare a disposable fixture

1. Install a build with `--dart-define=PENHAS_NATIVE_AUDIO=true`, sign into a
   disposable backend account, and grant microphone access.
2. Create and **stop** a recording with at least one finalized segment while the
   test backend is temporarily unavailable. Keep it pending with one queued
   WorkManager job. A live foreground recording is not a killable background
   process for this scenario.
3. Select the device explicitly. Run preflight and choose `--session UUID` if
   multiple signed sessions exist. Make the backend reachable during the recovery
   run, before its timeout. For USB/localhost, `--reverse-port 18000` restores the
   tunnel after reboot. Removing the tunnel does not reliably close existing
   connections. For a deterministic outage, pause only the isolated stack's
   `web` service after recording starts; use
   `--restore-compose packages/penhas_native_audio/integration/compose.yml` to
   unpause it after interruption. If preflight fails, unpause that service manually.

```sh
python3 e2e/android/recovery_acceptance.py --serial emulator-5554 \
  --mode preflight --output /path/to/acceptance/preflight
python3 e2e/android/recovery_acceptance.py --serial emulator-5554 \
  --mode process-death --reverse-port 18000 --output /path/to/acceptance/kill
# Prepare another pending session before testing reboot:
python3 e2e/android/recovery_acceptance.py --serial emulator-5554 \
  --mode reboot --reverse-port 18000 --output /path/to/acceptance/reboot
python3 -m unittest discover -s e2e/android -p 'test_*.py'
```

Pass `--adb /absolute/path/to/adb` if it is not on PATH. Outputs are private
JSON snapshots and `result.json`; they contain evidence metadata. Use separate
output directories for runs. The tool does not uninstall, clear data, or delete
originals. A reboot is performed only with `--mode reboot`.

## Assertions and limits

- Require a pending signed chain, retained original and one live scheduled job
  before interruption.
- `process-death` uses `am kill`, verifies the previous PID disappeared, and
  explicitly relaunches. It does not substitute force-stop if the process cannot
  be killed. For an app kept alive by its legacy foreground service, explicitly
  select `--kill-method signal` to inject SIGKILL using the debug app UID.
  The result records this method; it is not ordinary OS background eviction.
- `reboot` verifies the boot ID changed, waits for boot, and explicitly relaunches.
  Unlock a physical device when required. This is not unattended boot acceptance.
- Require the same signed chain, unchanged ciphertext hashes, the original work
  ID in restored history, no duplicate live unique work, complete ordered local
  receipts, uploaded audio status and stable receipts after repeated launch.
- Database copying fails closed if two consecutive DB/WAL reads differ or SQLite
  integrity validation fails. It is a diagnostic snapshot, not a backup API.
- Receipt binding checks do not independently verify signatures, backend storage,
  decryption or audio quality. Run the independent export verifier and backend
  storage checks separately. Emulator results do not qualify OEM battery policy,
  real microphone behavior or physical-device durability.

## Observed emulator acceptance (2026-11-30)

Built and installed the debug APK with native audio enabled and
`PENHAS_BASE_URL=http://127.0.0.1:18000`. Provisioned a disposable account in the
isolated backend and signed in through Maestro. The fixture start/stop flows in
`e2e/maestro/` drove the actual app; identity authentication occurred before
pausing the backend. Start/stop assertions use the exposed pause/stop controls
because the nested recording-state semantics were merged on this emulator.

- **SIGKILL + explicit relaunch: passed**, session
  `dbc9c695-5034-4f21-87be-139756fab2fd`, 16 receipts, 15 retained segments.
- **Reboot + explicit relaunch: passed**, session
  `2510bf7d-654b-4766-bdca-1d373524867b`, 9 receipts, 8 retained segments.
- Backend inspection matched all 25 receipt IDs, hashes, byte counts and object
  versions, and read all 23 exact S3 versions to verify audio size/SHA-256.
- Five host-verifier regression tests pass, including missing optional files:
  ADB `exec-out` may return error text without a failing host exit status, so
  file existence is checked separately.

The Pixel_7 emulator used Android API 36.1. Its network lacked the VALIDATED
capability despite reaching the local backend. Captive-portal checking was
temporarily disabled for this controlled run. This is not evidence of successful
upload through an unvalidated network under default settings. `am kill` could
not kill the legacy foreground service, so the process test explicitly used
`--kill-method signal`. Emulator audio logs reported input errors/silence; this
run validates persistence/synchronization, not microphone quality.
The original absent `captive_portal_mode` setting was restored with
`settings delete global captive_portal_mode` (`Deleted 1 rows`); the subsequent
read returned `null`, confirming restoration.

Private before/after/repeated snapshots and results were saved under the session
temporary directory as `android-process-signal/` and `android-reboot-pending/`.
Physical devices, unattended reboot, iOS and the full Maestro acceptance suite
still need qualification.
