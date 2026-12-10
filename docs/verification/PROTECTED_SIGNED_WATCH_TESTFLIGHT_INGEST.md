# Protected post-sign Watch evidence

The existing `.github/workflows/testflight-beta.yml` **Export IPA** step emits
exactly one `.testflight/export/*.ipa`. Its later steps publish only the
redacted host/widget reports and diagnostic artifacts, not an independently
sealed retrievable IPA. The old explicit 40588/40590 paired Watch manifests
and first-key seals are narrowly authorized internal development artifacts;
they are not this TestFlight production route. The development mobile signer
intentionally removes an unsigned Watch tree and cannot produce either proof.

The protected collector must capture the **final already-signed exact IPA**
before export cleanup, after independent source/tag/build/export observation,
then bind it to the immutable private registry record and the exact successful
CI plus TestFlight export run/attempt/workflow content. Seal
`apple_independent_signed_watch_testflight_v1` also binds the exact signed iOS
parent tree digest, development/external separation, production APNs/App
Attest, and short expiry. Workflow checksum output alone is not authority.
No collector or workflow export is added here; a trusted isolated transfer
and key policy already established by the other adapter are still required.

The read-only adapter checks archive SHA/length before native analysis,
stages a read-only private copy, verifies the iPhone companion family and
version/build, and reads the signed Watch host and separately signed WidgetKit
extension from that same parent tree. Both production APNs and production
App Attest are required; authoritative Watch native capability and App Attest
environment markers are checked on the actual signed app. No new entitlement,
marker, device visit, sign, upload or deployment occurs in verification.

A protected caller can bind the existing `emit_testflight_mobile_reference`
through the adapter to emit the existing exact canonical host/widget/Watch Smart
Stack evidence. The Watch-inclusive entry point refuses to silently degrade
to ordinary iOS-only evidence. Native Watch Moments canonical projection is
returned separately, never added to those two hosted evidence artifacts.
It is static and deliberately non-admitting. Production native Moments still
requires the separately approved Relay restricted contributor and exact
native Watch release/registration receipt, real recipient consent, App Attest
and token/OS delivery checks. If enrollment or physical delivery is missing,
neither role is represented as enabled or delivered by this adapter.
