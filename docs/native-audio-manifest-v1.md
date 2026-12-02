# Native signed manifest v1

## Encoding

The signed payload is a flat JSON object, UTF-8 without BOM or trailing newline.
Keys match `[a-z][a-z0-9_]*`, sorted by ASCII bytes. No whitespace outside
strings. Values are nonnegative integers up to 9007199254740991 or strings
matching `[A-Za-z0-9_.:/+@ -]*`. No escapes, Unicode, arrays, nested objects,
null, booleans, negative numbers, floating point, duplicate keys, or exponents.
Identifiers and provenance are machine codes, never free-form user text.
This restricted profile is not a general-purpose JSON canonicalizer.

ECDSA P-256/SHA-256 signs the canonical payload bytes (hash exactly once).
Signatures use ASN.1 DER; public keys use 65-byte uncompressed X9.63 encoding.
`previous_sha256` is lowercase SHA-256 of the preceding canonical payload,
not its signature. The first record uses the empty string. Sequences begin at
1 and include both segments and events. All records share owner, session and
registered key. Ownership is checked against authenticated server identity,
not merely against a client-supplied owner field.

## Complete ingestion schema

All records require: `schema` (1), `owner` (opaque stable account ID),
`session_id` (UUID), `sequence`, `type`, `key_id` (SHA-256 of X9.63 key),
`previous_sha256`, `declared_at` (UTC RFC3339), `clock_identity`,
`monotonic_ns`, `app_version`, `os_version`, `source`, `reason`.
An unknown clock uses `clock_identity: "unknown"` and `monotonic_ns: 0`;
zero must not be interpreted as a measured clock value in that case.
New monotonic values are relative to a process-local origin, capped at the
integer range above. `clock_identity` identifies that process epoch; never
subtract values across identities. A process restart conservatively changes
identity even without a device reboot. These observations do not prove UTC.
For events the value is the persisted transition observation; for segments it
is the finalization observation, not a reconstructed capture-start timestamp.
Recovered segments describe recovery/finalization in the new epoch.

Segments (`type: "segment"`) additionally require `audio_sha256`,
`audio_bytes`, `container: "wav"`, `codec: "pcm_s16le"`, `sample_rate`,
`channels`, `frames`, `started_at`, `ended_at`. Duration derives from
frames/sample_rate, not UTC subtraction.

Events use the existing native audit type codes and additionally require
`captured_frames`, `audio_end_at` (UTC or `"unknown"`), `gap_bounds`
(`"estimated"` or `"not_applicable"`). Sources distinguish user actions,
native observations, OS callbacks, and recovery inference; reasons never
invent interruption causes. Device protection metadata belongs to registered
keys and must not assert verified hardware attestation without verification.

Unknown fields/types are rejected by ingestion. Keys and schema evolution
require explicit version handling. `validateManifest` enforces these field sets
and types, provenance source codes, hash formats, UUIDs, whole-second UTC
timestamps, and mono PCM16 WAV size/frame consistency. Timestamp order is not a
duration check: clocks may jump. Audio hashes must additionally be checked
against actual uploaded bytes.
The envelope verifier accepts minimal fixtures; `SignedJournal` requires
complete manifests and binds `key_id` to the supplied public key.

## Scope of verification

The shared `native_tests/fixtures/signed-envelope-v1.json` fixture was generated
independently with Python cryptography/OpenSSL using test-only P-256 scalar 1.
Its fixed DER signature and payload hash are consumed by both native suites.
The scalar is public test material, never a production key. This fixture tests
the cryptographic envelope, not the complete ingestion schema.

`verifyChain` validates canonical bytes, signatures, owner, schema version,
session continuity, sequence and previous hashes from genesis. It does not
establish completeness of a supplied prefix without an independently trusted
head/receipt, physical authenticity, or authorization to register a key.
Backend registration/ingestion enforcement and cross-file crash reconciliation
remain required before using these manifests in production.

## Local journal and signing keys

`SignedJournal` stores segments and events in one verified sequence. It syncs a
temporary complete journal, verifies all records, and renames it over the old
file. Callers serialize all access per session directory. Reopening validates
every record; corrupt committed state fails closed rather than starting over.
The current whole-journal implementation targets bounded recording sessions.
It has process-failure tests, not physical power-loss/directory-sync qualification.

Platform signing providers are connected to native capture store factories:
Android Keystore P-256 and iOS Secure Enclave where available, otherwise
device-only Keychain. Public-key identifiers are pinned locally; missing or
changed keys are not accepted for an existing journal. Hardware descriptions
are local observations, never verified attestation. New owner arguments use
the stable authenticated app-session bridge.

Before capture starts, `start` records the user's capture request locally.
It is signed without HTTP and does not assert that microphone samples exist.
Signing failure prevents capture; uncertain commits remain quarantined.
Segment finalization and audit transitions commit manifests into this journal.
Signing errors propagate to failed capture states; failed segment finalization
keeps its uncertainty marker and originals. Builders sign the observed clock
identity and monotonic value; old unknown/zero manifests remain unchanged.
Journal and session metadata are separate commits: recovery of a
crash between those commits is reconciled conservatively through a synced
transition-intent marker: surviving markers quarantine the session in
`needs_user_action`, preserve signed history/intent, and prevent transition
replay or further finalization. Recovery never assumes the transition completed,
even if both files may have committed before marker removal. Automatic repair
and server/export handling of these intents remain pending.

## Backend transport increment

`POST /me/audio-capture/v1/keys` accepts `{"public_key": "<X9.63 hex>"}`.
It returns `key_id` and `owner` from the authenticated account. A key cannot
be rebound to another account. Hardware attestation is not claimed.

`POST /me/audio-capture/v1/sessions/{uuid}/records/upload` accepts multipart
form fields `payload` (canonical JSON text), `signature` (DER hex), and a single
`audio` WAV file for segments. Events omit the file. Native clients use this
route; each request contains one record. Django spools audio to a temporary
file, and validation, hashing, S3 upload and exact-version readback use bounded
reads. See [upload budgets](native-audio-upload.md).
The earlier `/records` JSON route remains for compatibility, with a 2 MiB
request cap; new clients never fall back to base64 automatically.
It validates the complete manifest and signature before storing. Records must
arrive contiguously under one key; retries with identical canonical payloads
return the original receipt after signature/audio validation.
Receipts contain UUID, session, chain sequence, manifest hash, server time,
`bytes`, and `objectVersion`. Segment bytes measure the original WAV; event bytes
measure canonical UTF-8 payload, with a null object version.
Authenticated `GET .../sessions/{uuid}/records?after=N` returns up to 1000
owner-scoped receipts in sequence order.

Segments require pre-enabled S3 versioning. A deterministic owner/session/
manifest-hash key identifies the signed original, separate from legacy playback
artifacts. Conditional creation and exact-version streamed readback verify size
and SHA-256 before the database receipt commits. A lost PUT response or database
rollback can reuse the verified object version on retry. The backend stores the
bucket/key/version, not just the current object's URL. This is version pinning,
not Object Lock or protection against authorized permanent version deletion.

Native background uploaders use the signed routes for new sessions. New recording ownership
is obtained from `/me/audio-capture/v1/identity` using the authenticated session.
The backend requires `NATIVE_AUDIO_IDENTITY_ISSUER`; owner is SHA-256 of that
authority, newline, and the account subject. The returned authentication mode
is `legacy_session`; no separate identity provider is required.
Existing token-scoped files are not silently reassigned.

## Native ordered delivery

Each session also persists a `sync-state.json` sidecar containing status, reason,
attempt count and a wall-clock retry deadline. It holds no credentials.
Transient failures back off from 60 seconds to a 6-hour cap. For 429/503,
integer `Retry-After` seconds can extend that deadline, capped at 24 hours.
Rejected credentials,
permanent HTTP errors and malformed acknowledgements require explicit retry or
reauthentication. This state survives relaunch and is projected to Flutter.
It is operational state, not part of the signed evidence chain.

Swift and Kotlin `SignedDelivery` register the owner-scoped public key, then
send each journal record in sequence. Android uses a session-scoped WorkManager
job; iOS uses one file-backed background URLSession request per session at a time.
Original encrypted audio is retained after confirmation. Multipart staging
writes the existing signed text and raw WAV to a private file. AES-GCM decryption
still materializes one short segment in native memory; the HTTP send reads the
staging file. There is no base64 expansion in the new transport.

Local receipt files are validated against the owner/key or session/sequence/
manifest hash/byte count before advancing; segment versions must be nonempty.
Receipt files are synchronized; incomplete local
commit can resend the current record and receive the same backend receipt.
Audio status becomes confirmed only after receipt persistence. If the process
stops after the receipt commits but before the audio-status checkpoint, reopening
delivery validates the receipt and repairs the pending status before advancing.
Malformed persisted receipts fail closed. These checks bind responses to requests;
they do not provide cryptographic server receipt signatures. Older receipts
without size/version fields are reconciled through the backend; missing fields
are never filled with assumed values.

### Legacy signed-receipt reconciliation

`POST .../sessions/{uuid}/records/{sequence}/reconcile` revalidates the stored
canonical manifest, signature, account/key/session/sequence and manifest hash.
For incomplete segment receipts it reads the linked, account-owned retained
original and checks its byte count and SHA-256 against that manifest. Only then
does it retain and verify a version-pinned signed original and update receipt
storage metadata. An identical signed upload retry uses the same reconciliation.

Receipt ID, accepted manifest/signature/hash and original `receivedAt` remain
unchanged. `reconciledAt` separately records when receipt metadata was enriched.
The version may be created at reconciliation time; it is not claimed to have
existed at original acceptance. Events obtain verified canonical byte counts,
with no object version. Missing/altered originals and invalid signatures fail
closed, leaving the old receipt untouched.

Swift/Kotlin recognize legacy local receipts lacking both size and version fields
only after checking their original identity/hash bindings. They resend exact
signed records and persist only fully validated new responses. Corrupt or
partially malformed receipts remain blocked. This repairs signed receipts under
the same authenticated owner; it does not reassign old token-scoped recordings
or invent signed history for unsigned legacy audio.

### Conflicting signed records

A verified payload that differs from an already accepted owner/session/sequence
returns HTTP 409 only after a `SignedCaptureConflict` security event commits.
The rejected ingestion transaction rolls back first; the audit is a separate
durable transaction containing account, signing key, accepted record,
accepted/attempted hashes and server timestamp. Accepted payloads, signatures
and receipts are preserved. Identical retries are not conflicts.

Invalid signatures and owner mismatches fail before this conflict path. Audit
storage errors propagate as server errors. The service requires an outermost
transaction boundary (production callers must not wrap it in another atomic
transaction). This guarantees a committed audit before a completed 409 response,
not logging across abrupt termination before that commit.

Integration tests on both platforms resolve the authenticated identity, register
a fresh key, send a segment and pause event, repeat each accepted request before
local receipt persistence, reopen delivery, and verify retained original bytes.
They also reject a corrupted persisted receipt. Platform background execution,
power-loss durability, signed staging cleanup after logout/relaunch, and complete
action-required presentation still need device/fault qualification.
