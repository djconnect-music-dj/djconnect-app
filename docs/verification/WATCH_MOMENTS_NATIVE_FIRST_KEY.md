# Native Watch DJ Moments first-key: source qualification

This is one recipient transport for **Moments**, not a sixth push channel or
a new setting. Watch Smart Stack and WidgetKit use independent tokens, grants
and display paths. A mirrored iPhone banner, generic APNs registration, legacy
preference, restored Widget receipt or mock Watch is not evidence here.

## Built in the Apple client

`DJConnectWatchMomentEnrollment` implements a separate Watch-native DeviceCheck
one-shot flow. A physical foreground Watch host must be the exact
`dev.djconnect.ios.watch` bundle, have the sealed role/independent signed-realm
readbacks, return `DCAppAttestService.isSupported`, and have actual watchOS
alert permission, the current exact authenticated Watch/HA pair, a fresh
personal Watch APNs callback, and current explicitly committed Watch consent.
It observes OS permission; it never prompts. The app expects the protected Core
owner to independently supply exact installation, restored Watch incarnation,
epoch, Core issuer key fingerprint, owner Profile, Watch identity, current raw
token's canonical registry digest, registration, consent generation and release.
The timed server original matches all these values before any Apple key work.
No data from the iPhone can replace this original or the native Watch Apple
proof; there is no companion proxy implementation in this round.

The private API signing transcript is canonical UTF-8 of
`["DJC-WATCH-MOMENTS-FIRST-KEY-V1","POST","/internal/push/watch/moments/first-key",original]`.
Wall/monotonic clocks bound the unmodified challenge. Pairing/origin/permission
and explicit choice remain current at native/send boundaries. A local
backup-excluded protected journal prevents SDK/attestation/submission replay.
It can ask for exact retained status once if submit may have committed; local
retention is comparison only, not owner eligibility or notification delivery.
No raw APNs token, HA bearer, key identifier or Apple attestation is written
to it. Changing HA origin, owner, token, consent or protected release makes
the old record unusable for the new pair.

## What must remain closed

- [Apple documents App Attest on watchOS 9+](https://developer.apple.com/documentation/devicecheck/dcappattestservice/issupported);
  this does not prove `isSupported` or successful actual native key creation
  on this signed build. The current Watch entitlements request APNs and the
  App Group, not the independent App Attest realm. The normal protected iOS
  signing path normalizes an explicit App Attest environment for the iPhone
  host only, and does not stamp the Watch-specific sealed role inputs. Do not
  copy the phone entitlement or infer Watch App Attest from APNs or Mac.
- The standalone read-only release tool rejects unsigned and wrong nested
  bundles, mismatched Team/build/provisioning/readback and missing explicit
  signing evidence. A synthetic valid fixture is not a Watch profile grant;
  no ordinary distribution route invokes the tool or stamps either marker. Source of
  truth is an independently protected signed Watch catalog and then Apple's
  genuine on-device proof for the exact Watch key. Internal sandbox and
  potential TestFlight production must be qualified separately. This tool
  emits only an internal development candidate, not TestFlight evidence.
- The protected API verification also requires Apple-verified AAGUID, app
  identifier, launch category and bundle build. The documented SDK and the
  static release facts do not show whether the physical Watch proof carries
  the required Apple-signed build field. No fallback is allowed if it does not.
- Normal Core has no mounted Watch first-key bridge or retained positive
  owner receipt; the guarded Apple driver has no stock endpoint. It never
  calls a Widget route. A future Core bridge must obtain and retain the
  original from its private composed Watch owner and revalidate current pair,
  Profile, signed consent and exact APNs registration on submit/readback.
  The API private route and protected release catalog are also dormant.
- Keep device acceptance separate: actual signed Watch native proof, durable
  scoped owner readback, provider receipt and visibly correct haptic/card
  open on Watch are distinct. No Apple ID, portal, signed install, push or
  physical observation was used in this source-only validation.

## Repeatable protected qualification, without switching on stock builds

The source-only signing plan lives in
`Tools/release/protected_watch_moment_signing_plan.py`. It returns proposed
sealed plist/entitlement edits but writes nothing. It requires independently
pinned approved manifest bytes and the uniquely bound private iPhone+Watch
archive/source; an exact `-iphone-watch-moment-attest` manifest suffix is
necessary but not sufficient. The approved Core release manifest must explicitly
declare only the iPhone paired-Watch qualification, exact developer profile
digest and exact selected public signing-leaf SHA-1 in
`deployment_constraints.watch_moment_first_key_v1`,
`signing_receipt_only: ["iphone"]` and no dispatch target. The helper validates
current device membership, leaf certificate, team, app ID, version/build,
APNs grant and separate App Attest grant against the exact selected CMS bytes.
Wrong profile, disabled/phone-only paired Watch, wrong digest, already marked
bundle, actual install target or normal 40587 release remains closed.

The existing protected `.github/workflows/apple-iphone-secure-distribution-relay.yml`
has distinct **receipt-only qualification** and **protected paired install**
branches for `4.1.20/40588`. The qualification manifest cannot authorize
`deploy` or any nearby build. Its canonical Core pathname is
`docs/release/PLATFORM_4_1_APPLE_40588_IPHONE_WATCH_MOMENT_ATTEST_OPERATIONAL_MANIFEST.json`.
Qualification remains closed until the existing owner/protected process admits
the independently approved immutable paired candidate and private artifact.

1. From the protected Apple workflow on the exact candidate main commit,
   resolve the canonical Core main commit once, fetch the exact immutable
   manifest, validate that it authorizes paired iPhone **signing evidence
   only** and no install, and retain its digest in that workflow run.
   The existing private asset gate independently checks the exact repository,
   uniquely bound numeric asset and full unsigned ZIP checksum.
2. Stage the independently approved native Watch CMS under the exact
   protected runner account only in the owner-private receipt-only staging
   slot. `protected_watch_moment_relay.py prepare` closes the profile by the
   already approved manifest digest, verifies the Apple CMS chain, exact
   single enrolled Watch, developer certificate/team/app, explicit App Attest
   development permission, development APNs and existing app group, then
   prepares private sidecars. No profile filename, raw CMS, private keys or
   device ID are sent to GitHub. Legacy/global profiles cannot substitute.
3. The existing inside-out paired signer consumes those sidecars **only** for
   the exact nested Watch host. The signed App Attest and APNs entitlement
   values must both be scalar `development`. Independent readback verifies
   exact signed role markers, approved executable/profile, existing WidgetKit
   extensions/companion/shared group and the same pinned Apple Development
   leaf. Qualification uploads the redacted
   `ordinary-watch-moment-signed-distribution` receipt and redacted
   `ordinary-watch-moment-paired-seal`. It retains the exact signed archive
   only on the protected runner, never as an uploaded workflow artifact, and
   exits before any device command. The separately approved protected paired
   install manifest must bind the successful qualification run and exact
   seal. The installer checks the retained archive and paired scope and
   claims it once; it never re-signs or falls back to the stock installer.
   Independent smoke requires the matching installed build on both devices.
   Normal 40587, TestFlight, production and legacy signing remain unchanged.
4. An operator must separately qualify Apple's actual native Watch runtime
   proof on the exact signed candidate. Static receipt, Apple profile
   entitlement, existing Smart Stack APNs, or local Info cannot substitute for
   the genuine native Apple AAGUID, app ID, launch category and signed build
   evidence or the exact retained owned Moments route. No qualification
   workflow stage configures the public API or starts App Attest on a device.

### 4.1.22 / 40590 successor qualification

The protected successor recognizes strictly two new operations, not a generic
Watch build range. Its receipt-only ID ends in `40590-iphone-watch-moment-attest`;
the separate install ID ends in `40590-iphone-watch-moment-protected-install`.
The corresponding Core manifest filenames use `40590`. Neither the 40588
approval/receipt/seal nor the 40589 host-only manifest qualifies this package.
The candidate and the workflow must be the same protected Apple main commit.

Stage only the approved CMS in a private runner directory matching
`~/.djc-watch-receipt-only.40590.XXXXXXXX/watch-development.mobileprovision`
(eight alphanumeric characters; directory mode 0700, file 0600). The approved
manifest pins the exact CMS digest and signing leaf. The old 40588 staging
prefix cannot satisfy a 40590 request. Build, run/attempt, private asset digest,
manifest digest, Apple entitlements, original paired scope, and the signed
archive are verified independently. The deploy selector consumes only the
unaltered locally retained pair; both 40590 installs must be independently read
back by smoke. Neither signing nor smoke activates native Watch Moments:
the runtime and release catalog must qualify the exact signed successor.

The Apple paired Core adapter implements three inert candidate POST paths at
`/api/djconnect/v1/push/native/watch-moments/{challenge,register,status}`. It
uses only the native Watch pair's exact HTTPS origin and bearer, denies
redirects, carries no phone registration/proxy substitute, and checks current
pair/consent before and after the network boundary. Core must resolve all
authority independently, retain the original server challenge, revalidate
its Watch pairing/Profile/recovery/consent and send the exact native proof to
the private embedded API owner, not to a public relay. Status never accepts
the raw proof. A successful ACK must be the closed eight-field shape
`{version,scope,state,operation_id,consent_generation,first_key_transcript_sha256,apple_key_sha256,expires_at_ms}`
with the same operation/digests, `scope=watch_moment_alert` and
`state=retained`. It cannot mean banner/haptic or authenticated dispatcher
readiness. No public route, approved release manifest, operator trust or
stock Watch caller is introduced by this source-only overlay.

### Signed user preference before first-key admission

The Watch's existing Ask DJ/Moments permission flow remains the only Apple
permission prompt. A deliberate Moments ON after that existing consent flow,
or a deliberate OFF immediately, calls a separate paired Watch Core
`GET/POST /api/djconnect/v1/push/native/watch-moments/preference` client.
GET has no payload/query. POST is a single compare-and-swap containing only
version, role, opaque operation identifier, expected revision and enabled
choice. Only an authenticated exact current Watch HTTPS pair may make the
request; no receiver, Apple token, Profile identifier or credential is put in
its payload. There is no WatchConnectivity/phone fallback or secondary prompt.

Closed 200 readback acknowledges signed consent only. The client can resolve
a lost POST by reading back that exact operation at expected revision +1;
it never replays the POST or interprets a bare successful/legacy APNs
registration as consent. An explicit OFF is stored locally before waiting and
may submit the previously authenticated exact-pair revision if the initial read
is unavailable. A cached intent is never a reason to automatically POST on
launch, receipt delivery or pairing. An old ON receipt cannot override a
pending OFF. A missing authorized Core owner stays pending, and no preference
result creates a retained first key, eligibility, or a displayed alert.
Ordinary token registration, if requested after signed ON, remains only a
transport prerequisite, not a way around role admission. Ask DJ and Smart
Stack keep their own controls and authority.

This order also works on a cold current Watch pair. Core's signed
`WatchPreferenceEnrollment` compares the lifecycle pair/Profile and does not
require an APNs token, registration ID or realm; only the later first-key
recipient role requires that transport row. After the exact signed ON
readback, WatchKit can return a fresh in-memory native token scoped to this
Watch pair. It is not satisfied by a legacy token or the phone. For
Moments-only, current Core strips the ordinary Moments category, leaving at
most a raw transport row. There is no token/registration bootstrap that grants
Ask DJ or Moments independently of the signed role; absent the independently
protected Watch lifecycle enrollment, this route stays unavailable, not ON.

## Short-lived pre-key scope from the paired Core

The protected Watch composition adapter uses
`POST /api/djconnect/v1/push/native/watch-moments/scope`. The closed request
includes `version:1`, `scope:"watch_moment_alert"`, a fresh canonical
base64url 32-byte `nonce`, and comparison-only
`expected_consent_revision` and `expected_consent_operation` from the exact
confirmed Watch preference. Core independently matches that choice before
and after protected scope resolution. The 19-field response
`state=pre_key_scope` is bounded to 4 KiB and at most 30 seconds; it comes
only from the same authorized Watch HTTPS origin, with no redirects,
credentials caching, phone transport or legacy retry. Watch matches the
nonce, device ID, fresh WatchKit token digest and its exact signed release
build/APNs/App Attest settings, derives its own pair-journal digest, and
requires all consent/lifecycle/catalog coordinates. The Core owner must
have independently verified the protected pre-key seal before projecting
these fields. An HTTP success, preference ACK, prior push, or copied JSON
does not enable the lane.

The projection is accepted while both wall and monotonic clocks, foreground
state and the exact local pairing/consent/native token are still current.
Initial challenge acquisition uses the same lease and exact scope. The
validated server challenge, not the projection, governs first-key generation
and submission. An uncertain submit still has only the existing exact
status-read path. No second registration, application-level retry or user
consent change was added.

No ordinary signed Watch artifact stamps the protected role and
App Attest realm. A receipt-only artifact is static evidence from the exact
protected role, not an installed app. A qualified signed Watch release catalog,
Apple's genuine native proof and the mounted Core pre-key issuer/route remain
prerequisites. The Watch presenter is guarded by the qualified protected
release, foreground state and its exact native WatchKit token and confirmed
Moments choice. An ordinary build cannot call it. Receipt, pairing and
preference read alone never invoke App Attest or confer readiness.
