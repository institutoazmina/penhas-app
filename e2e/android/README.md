# Process-death / reboot acceptance

`recovery_acceptance.py` runs on the host so killing the app does not kill the
test controller. It uses ADB `run-as` on a **debuggable test build**, examines the
actual WorkManager database, compares retained encrypted originals by SHA-256,
and checks local receipt bindings and stability through repeated launch.
It does not read credential preferences or key files.

## Prepare a disposable fixture

1. Install the native-audio app build, sign into a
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
   unpause it after interruption. Only this repository's integration Compose file
   is accepted (relative from the repository root or its exact absolute path);
   other stacks, symlink aliases and option-like values are rejected. If preflight
   fails, unpause that service manually.

Before using `--restore-compose`, follow the
[integration stack setup](../../packages/penhas_native_audio/integration/README.md)
and keep `PENHAS_POC_POSTGRES_PASSWORD` and `PENHAS_BACKEND_DIR` exported in the
shell launching this harness. Compose requires the password even for `unpause`.
For a new disposable database, generate it once with
`export PENHAS_POC_POSTGRES_PASSWORD="$(openssl rand -hex 24)"`; for an existing
database, export its existing password. Do not regenerate it between commands:
changing the variable does not rotate the initialized database's password.

```sh
python3 e2e/android/recovery_acceptance.py --serial emulator-5554 \
  --mode preflight --output preflight
python3 e2e/android/recovery_acceptance.py --serial emulator-5554 \
  --mode process-death --reverse-port 18000 --output kill
# Prepare another pending session before testing reboot:
python3 e2e/android/recovery_acceptance.py --serial emulator-5554 \
  --mode reboot --reverse-port 18000 --output reboot
python3 -m unittest discover -s e2e/android -p 'test_*.py'
```

Pass `--adb /absolute/path/to/adb` if it is not on PATH. Outputs are private
JSON snapshots and `result.json`; they contain evidence metadata. `--output` is
now a **run label**, not an arbitrary destination path: 1–64 letters, digits,
underscores or hyphens, starting with a letter or digit. Each run creates a
unique mode-0700 `penhas-acceptance-LABEL-*` directory in the host's system temp
directory, with mode-0600 reports. The final JSON prints its path as `output`.
Existing directories are never reused and report symlinks are rejected.
Copy reports to your private evidence archive before system-temp cleanup;
the harness itself does not remove them. This restriction prevents CLI path
traversal and accidental overwriting of earlier evidence.
The tool does not uninstall, clear data, or delete
originals. A reboot is performed only with `--mode reboot`.

## Local upload gate security boundary

`python3 e2e/android/upload_gate.py GATE_FILE [--hold]` listens only on literal
`127.0.0.1:18001`, forwarding only to literal `127.0.0.1:18000`. Use ADB reverse
to connect the disposable debug build. The marker blocks signed-record POSTs to
both `/me/audio-capture/v1/sessions/{uuid}/records` and the multipart
`/me/audio-capture/v1/sessions/{uuid}/records/upload` route, including query
strings, with 503, while authentication remains reachable. With `--hold`, a `.held`
marker records entry and `POST /release` releases waiting requests; the wait
expires after 180 seconds.

**Intentional HTTP / Sonar python:S5332 review:** this is a host-local fault
injection harness for disposable accounts and test-only recordings, not a
production proxy. Both listener and upstream are fixed loopback addresses;
HTTP is needed for the existing local debug-backend/ADB-reverse setup. Do not
expose it through LAN bindings, remote port forwarding or public tunnels, or use
production credentials/audio. Local processes are trusted within this test
boundary. TLS is required if this boundary ever changes. This is an explicit
local-only justification, not a blanket security-rule suppression.

The gate accepts only origin-form request targets, rejecting external URLs,
authority forms, backslashes, fragments and control-character ambiguities before
opening an upstream connection. It strips the supplied Host header, does not
resolve caller-selected hosts or follow redirects, and rejects ambiguous request
framing and bodies over 64 MiB. Request logging is intentionally disabled because
even URLs can contain credentials. Importing the module never starts a listener.

The gate is an **allowlisted fixture API**, not a general backend proxy:

| Method | Allowed route | Allowed query |
| --- | --- | --- |
| POST | `/login` | Optional `app_version`, at most 200 ASCII device/version characters |
| GET | `/me` (profile/config), `/me/guardioes`, `/me/audios`, `/me/unread-notif-count`, `/me/preferences`, `/filter-tags`, `/filter-skills` | None |
| GET | `/timeline` (initial mainboard load) | Optional `rows`, 1–100 |
| GET | `/me/audio-capture/v1/identity` | None |
| POST | `/me/audio-capture/v1/keys` | None |
| POST | `/me/audio-capture/v1/sessions/{uuid}/records`, same path plus `/upload` | Optional fixture `retry`, 0–999 |
| GET | `/me/audio-capture/v1/sessions/{uuid}/records` | Optional `after`, at most 9 ASCII digits |
| GET, POST | `/me/audio-capture/v1/sessions/{uuid}/events` | None |
| POST | `/me/audio-capture/v1/sessions/{uuid}/export` | None |
| POST | `/release` (local control, never proxied; requires `--hold`) | None |

These routes match `AuthenticationRepository`, `AppStateRepository`, mainboard/
help-center read repositories, native identity preparation, `SignedDelivery`,
`AuditUpload` and evidence export, checked against the backend's `audio/api.py`.
Firebase remote configuration does not use this proxy. The fixture assumes an
already provisioned active account; signup, profile mutation, maintenance/admin
APIs and general feed browsing/pagination are deliberately outside its scope.

Upstream paths are rebuilt from known route constants and a parsed canonical
UUID, not copied from the incoming request. All percent escapes in paths and
literal dot segments are rejected, including double-encoded traversal. Query
keys are route-specific, duplicates/unknowns are rejected, and values are bounded
and re-encoded before forwarding. New fixture routes require an explicit
allowlist entry and regression coverage; do not add a catch-all fallback.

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
