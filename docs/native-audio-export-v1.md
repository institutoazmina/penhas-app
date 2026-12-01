# Evidence export v1

## Request

`POST /me/audio-capture/v1/sessions/{uuid}/export` uses the current authenticated
account and audio permission gate. Sessions containing audio also require the
existing download-access grant. A session belonging to another account returns
404. Incomplete receipts must be reconciled before export.

The response is an attachment (`application/zip`, `Cache-Control: private,
no-store`), not an object URL. `X-Evidence-Export-ID` identifies the committed
server audit row. That row records the requesting account, session, record
count, chain tail, archive SHA-256 and server creation time. This records package
creation, not proof that the client received or saved it.

## Package

- `bundle.json`: `schema: penhas-evidence-export-v1`, `scope: accepted_prefix`,
  owner, session UUID, record count, tail SHA-256, public keys indexed by key ID,
  and ordered records.
- Each record retains the exact canonical `payload` string, DER signature in
  hexadecimal and server receipt including original byte count/object version.
- `audio/{journal-sequence}.wav`: unmodified original for each segment.

The exporter fetches the exact receipt-pinned S3 version, checks the original
size/hash and verifies the completed package before committing its audit row.
Newer versions at the same key cannot replace the exported original. Events
have no audio entry and no object version.

The initial implementation builds a bounded, uncompressed ZIP in memory and
rejects packages whose uncompressed contents exceed 256 MiB. Larger sessions
need a streaming/paginated export contract rather than silent truncation.

## Offline verification

Copy `tools/verify_evidence.py` from the backend repository to an independent
machine with Python 3.12+ and `cryptography` installed:

```sh
python tools/verify_evidence.py evidence-SESSION.zip
```

No Django, application database, credentials, S3 access or network is needed.
Exit 0 emits a JSON verification report. Exit 1 emits a JSON error on stderr.
ZIP contents are read in place, never extracted.

Checks include canonical manifest format, schema, key identifiers, P-256
signatures, account/session bindings, contiguous sequence/previous hashes,
snapshot count/tail, original WAV size/hash/format, receipt identifiers/bindings/
byte counts, required segment object versions, duplicate entries and unexpected
files. The report lists signed events with source, declared timestamp, audio
end observation and estimated/not-applicable gap classification.

## Interpretation

- An accepted prefix is not proof of a complete recording. Unsynchronized
  records, local quarantine markers and original-device state are outside this
  package contract.
- Included keys and snapshot bounds need a separately trusted reference.
  Replacing a whole package and its key or shortening its declared prefix cannot
  be detected without that reference.
- Receipt structure and bindings are checked. Receipts are not server-signed;
  an offline verifier cannot authenticate arbitrary replacement version IDs,
  establish current S3 availability or prove storage retention.
- Signed times and gaps are device observations/estimates, not independent proof
  of wall-clock accuracy, continuous recording or legal evidentiary status.

In builds with `PENHAS_NATIVE_AUDIO=true`, **Minhas gravações → Mais opções →
Exportar evidências** provides an explicit authenticated download action followed
by the platform destination chooser. Choose a supported save/share destination.
The UI distinguishes errors, cancellation and destination selection; selection
does not prove successful saving. Download staging is cleaned after the operation.
Native chooser/device save lifecycle and Maestro acceptance still require
qualification, including plugin/OS cache behavior and abrupt termination.

## Fixed compatibility vector

The backend includes `audio/tests/fixtures/evidence-export-v1.json`, authored
using stdlib/OpenSSL independently of the exporter and verifier implementation.
It contains frozen original bytes, three signed records, keys and synthetic
receipts. Its full-file SHA-256 and provenance are in the fixture README.

`python -m unittest audio.tests.test_export_fixture -v` checks the fixed vector
offline, plus audio/signature/time/gap/receipt/chain alterations and CLI exits.
Tests never regenerate signatures. The fixture's public test key and unsigned
synthetic receipts confer no real-world identity or storage assurance.
