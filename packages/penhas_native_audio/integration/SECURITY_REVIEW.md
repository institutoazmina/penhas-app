# Swift Sonar security review

## S6288: unattended evidence encryption key access

`ios/Classes/EvidenceKey.swift` intentionally uses
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, with synchronization disabled.
The key encrypts retained audio and must remain accessible during background
recording/finalization and delivery while the screen is locked. Adding
`userPresence`, biometric, or per-access passcode authentication would require
interactive authorization and can break that unattended workflow.

Apple explicitly recommends this accessibility class for background applications:
the key is unavailable after restart until first unlock, remains accessible until
the next restart, and does not migrate to another device. On devices without a
passcode, first-unlock accessibility does not provide a passcode barrier.

- [Apple: AfterFirstUnlockThisDeviceOnly](https://developer.apple.com/documentation/security/ksecattraccessibleafterfirstunlockthisdeviceonly)
- [Apple: Restricting keychain item accessibility](https://developer.apple.com/documentation/security/restricting-keychain-item-accessibility)

This is an intentional availability/security tradeoff, not an assertion that
per-access authentication is present. Review S6288 as safe/justified (a false
positive if interpreted as requiring interactive authentication here). The
finding remains visible for human review; no rule suppression is added.

## S1075: protocol paths and offline fixtures

`AudioCaptureRoutes` names the fixed versioned backend protocol routes. The
backend origin still comes from the configured endpoint (or
`PENHAS_POC_ENDPOINT` in integration tests). These paths must not vary
independently of the backend protocol. The recovery unit test's named
`example.test` endpoint is an offline fixture: preparing a request never
performs a network connection.
