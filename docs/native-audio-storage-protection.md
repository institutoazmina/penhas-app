# Signed-original storage protections

## Configuration contract

The backend defaults to `production` outside its test environment:

| Setting | Production requirement |
| --- | --- |
| `NATIVE_AUDIO_STORAGE_PROFILE` | `production`; `development` is accepted only when `IS_TEST` is true |
| `NATIVE_AUDIO_KMS_KEY_ARN` | Full regional KMS key ARN, not an alias; region must match `AWS_S3_REGION_NAME` |
| `NATIVE_AUDIO_RETENTION_MODE` | Empty until a policy is chosen; otherwise `GOVERNANCE` or `COMPLIANCE` |
| `NATIVE_AUDIO_RETENTION_DAYS` | 0 without a policy; otherwise 1–36500, matching the provisioned bucket default |

Provision the bucket outside the request-serving API:

- Enable versioning.
- Configure default SSE-KMS with the selected full key ARN.
- If retention is selected, enable Object Lock and configure an exactly matching
  default mode/day count. Choosing settings does not activate the bucket policy.
- Apply Block Public Access, the reviewed API identity policy and KMS key policy.
  The API must not have bucket-administration or retention-bypass authority.

`IS_TEST=true` is an explicit development bypass and must never be set in
production. Development observations do not certify encryption or retention.

## Verification

Run from the backend deployment using the API's identity:

```sh
python manage.py check_evidence_storage
```

The read-only command emits JSON and exits nonzero when required settings cannot
be observed or do not match. `ready` means only that the selected profile's
implemented checks pass. `immutable` remains false and `deletionRestrictions`
remains `not_verified`; no effective-IAM or immutability certification is inferred.

Production signed-original ingestion checks bucket versioning, SSE-KMS key and
selected retention configuration before any write. It explicitly requests KMS
and selected retention on new objects, including the required transport checksum.
It then reads the exact version, checks its encryption/key/retention metadata,
and verifies original SHA-256/size before persisting a receipt. Reused versions
must pass the same checks. Export checks exact-version protection metadata too.

An existing version with expired retention or the wrong KMS key fails closed;
these checks never silently re-encrypt it or extend its retention. An already
issued receipt is a historical observation, not a continuously renewed guarantee.

## API identity policy template

Backend `deploy/evidence-api-policy.template.json` is an unapplied IAM identity
policy template. Replace `BUCKET`, `REGION`, and `KMS_KEY_ARN` and review for the
actual AWS partition/account. It:

- allows only required bucket observations and signed-prefix write/read/retention;
- denies signed-original deletion, version deletion and governance bypass;
- denies API changes to bucket protection, lifecycle, policy and access controls;
- requires TLS and the selected explicit KMS key on signed-original PUTs;
- limits KMS use to the selected key through regional S3 for the selected bucket.

Remove the retention permissions when Object Lock is not used. Existing
application playback/original-media paths need their separately reviewed
permissions; this template does not grant access to them. Explicit denies on
signed originals should not be weakened to make legacy deletion routines succeed.
Review bucket policy, KMS policy, role/session policies, permissions boundaries,
SCPs, access points and all other identities; a template alone proves nothing
about deployed effective permissions.

## Evidence and limits

Eight mocked control tests cover missing/wrong KMS, suspended versioning,
observation errors, invalid/mismatched retention, expired retention, development
bypass rejection and exact-object enforcement. Real MiniStack integration
verifies original bytes, versioned receipts, reconciliation and exports under
the explicitly development-only profile.

The observed MiniStack report was `ready:true`, `versioning:Enabled`,
`immutable:false`, `deletionRestrictions:not_verified`. Running the same check
under production mode failed with missing KMS ARN and AES256/KMS mismatch.
These results do not establish AWS KMS custody, IAM denial, Object Lock
enforcement, regional placement, retention compliance or real power-loss durability.

## Deployment gates

Before production enablement, record the decisions and qualification evidence:

1. AWS region and bucket/account ownership.
2. KMS key ownership/custody, administrators, decrypt access, rotation and
   recovery/deletion procedures.
3. Retention duration/mode, legal-hold authority, lifecycle and deletion policy.
   Compliance mode cannot be shortened by a normal administrative request.
4. Responsible operators for API, export access, storage, key management and
   access reviews; reviewers for the final effective policies.
5. Incident response: credential compromise, KMS unavailability, failed
   protection checks, audit review and evidence-preserving recovery.
6. Real-AWS tests using disposable evidence: ingest, version-pinned read/export,
   retry, denied delete/version-delete/bypass/configuration mutation, and selected
   retention enforcement. Preserve results without deleting real evidence.

No production retention policy, region or KMS custody choice has been made by
this implementation.
