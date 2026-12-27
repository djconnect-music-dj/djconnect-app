# Native Mac push split-realm qualification

## Ordinary signed project releases

The current host and paired transport use the signed
`macos_project_release_v1` profile for ordinary Ask DJ and Moments.
Core documents this route in `docs/technical/DJConnect-Push-Implementatie.md`.
Only the active native signed Mac host on arm64 macOS 27 or later may request
it. The host checks App Attest availability, App Group, team, designated
identifier, development APNs and CDhash signing shape. Relay must independently
verify the actual Apple proof, the exact approved project release and each
channel's current consent and target. APNs remains sandbox. Registration and
renewal of the paired key alone do not enable any channel. WidgetKit still
uses its own first key and signed extension policy.

Presence of the private canary marker excludes the ordinary route. Its broker
checks and separate custody remain mandatory for marked packages. A malformed
marker closes both routes. The following historical private qualification
applies to the separate canary and supplies no authority for a project release.

## Historical private development qualification

This is a private development policy for `dev.djconnect.mac` on macOS 27+.
It does not enable native Mac enrollment, production APNs, or any device test.

## Separate evidence

1. **Signed distribution.** The current protected release relay verifies the
   exact approved private ZIP and signed code. The optional v2 Mac host
   artifact binds source, approved build, signed executable, and signed archive
   to the profile `macos_sandbox_apns_production_app_attest_v1`. Its signed and
   Apple-issued embedded profile grants both say APNs development and CDhash.
   Neither has an App Attest environment entitlement. A null receipt field
   reports that absence; neither the artifact nor the signed Info.plist marker
   asserts an Apple AAGUID, registration, or readiness. The static WidgetKit
   receipt is independent and unchanged.
2. **Apple live key.** The API verifies Apple’s signature and its chain,
   challenge nonce, exact RP/credential linkage, actual production AAGUID,
   Mac development validation category, and Mac key access policy. APNs still
   uses the sandbox. Never substitute plist metadata, companion logs, native
   notification tokens, or a software-generated proof for that check.
3. **Exact running release.** The Apple proof supplies no authenticated build
   number for the observed native signing shape. Before admitting the key,
   require a separate protected binding that connects the exact staged,
   approved running host to that particular key and one API challenge. A
   static signing receipt plus an attestation from an unspecified app is
   insufficient, even when both carry the same team and bundle ID.

Mobile v1 keeps the identical wire and custody. The new Mac-only selector is
required in the challenge and status requests, in *both* nested challenge
objects covered by the original transcript, and in the registered and status
responses. Register sends the same three fields as v1 (version, operation ID,
opaque Apple proof). A missing or foreign profile is a rejection, never a
retry as mobile or legacy Mac.

## Protected runtime gate still required

The existing protected independent smoke checks static signature, bundle,
selected host and build, then launches and probes for a process name. It does
not verify the launch peer or bind an API challenge to an Apple key. Do not
upgrade this result or read an ordinary app container journal as runtime
evidence.

Possible qualification uses the same protected environment, private target
allowlist and authenticated runner/remote-host path. Before any activation:

- The protected API issues an expiring one-shot challenge for the current
  immutable signed distribution, target pairing, operation, and purpose.
  No API credential enters the launched app, a device preferences record,
  public GitHub artifact, or log.
- The full, foreground, hardened Mac app communicates with a protected,
  mutually authenticated local peer. Verify kernel-backed code requirements
  in both directions before any challenge is exposed. The broker pins the
  approved exact app CDHash, team, designated identifier and signature;
  the app pins the approved broker identity. Use the supported
  NSXPCListener/NSXPCConnection code-signing requirements, not a path, process
  name, peer-supplied PID or a self-reported executable digest alone. Endpoint
  delivery must preserve protected provenance; a file that any process under
  that user account can replace is not sufficient.
- A single verified live app session generates and attests exactly one key
  to that original challenge. Tie any later private runtime evidence to the
  exact key/operation/current pair; send a redacted audit receipt through a
  protected intake, not through the normal widget or alert user journal.
- Fail closed on wrong peer, profile, role, app or helper CDHash, changed
  pairing, expired/replayed challenge, transport loss, unknown outcome, or
  unavailable protected authority. No retries may generate a different key
  for an unresolved original request. Removal or replacement of the exact
  approved build must stop enrollment/dispatch for it.

No mutually authenticated endpoint delivery, protected runtime issuer, or
runtime intake is supplied by the existing smoke. Source validation and
unsigned native compilation do not demonstrate those requirements. Until
protected source and separately authorized runtime qualification cover
them, the neutral Mac enrollment path stays closed.

## Independent tests

- Offline: Mac realm selection/receipt and transcript parity; rejects no
  marker, unsupported role, profile or signer mismatch, missing/explicit
  contradictory grant, and legacy status; iOS/v1 receipt and challenge
  bytes unchanged. No token, key, or UI state implied.
- Later, protected real native Mac: wrong/stale peer first, one authorized
  challenge/Apple proof for each approved exact build and machine and its
  original pairing, sandbox APNs only, then visible Ask DJ and Moments in
  their distinct channels. Static sign/smoke and APNs acceptance are not
  user-visible delivery.
- Mac WidgetKit remains a separate first-key/consent/extension token chain;
  neither the neutral alert key nor the normal host APNs token counts as a
  registered WidgetKit target. Widget freshness after app closure still
  needs visible on-device acceptance.

## Offline witness tooling (not enrolled)

Run `bash Tools/qualification/mac-runtime-witness/test_offline.sh` on macOS.
The tool compiles the pinned Security requirement (Apple anchor, application
identifier, team, exact leaf certificate and architecture-specific CDHash),
and typechecks the two AppKit-independent Foundation XPC policy setters.
Neither the runtime preparation path nor the fixture substitutes a real
kernel-accepted NSXPC session. Both live preparation entry points stop before
configuring any connection while protected authority is unavailable.

The code's fixture-only entry point proves interoperability of the original
challenge transcript, padded canonical key-ID text hash, redacted installation
evidence digest and flat intake body. The body is kept in memory and would be
sent only to the independently protected direct intake with authorized runner
identity (never the installed app’s bearer). No key ID, challenge or proof is
printed by the fixture. The app already holds `group.dev.djconnect`; Apple
documents using an App Group to constrain a Mach/XPC namespace between
sandboxed and nonsandboxed processes. Matching a group or Mach service name
does **not** authenticate either peer and is not a protected runner identity.
No launchd registration, App Group service, signed helper or authenticated
endpoint delivery is installed by these tools.

## Unmounted NSXPC pre-ready prototype

`MacPreReadyXPC.swift` has no shipping target or caller. It contains the
public Foundation app-listener/delegate and protected broker-connection
recipe for a **pre-ready echo only**. The proposed name
`group.dev.djconnect.mac-push-witness-v1` follows the existing App Group
namespace; this does not mean such a Mach name is available or registered.
The broker's proposed identifier is `dev.djconnect.mac.runtime-broker`;
there is no approved signed broker or registered service in this patch.

A future protected private workflow must supply immutable approved signing
inputs and both protected staged and installed app/broker paths. Independent
Security checks require the Apple signature with pinned identifier, team and
leaf; the existing signed App Group, thin arm64 Mach-O and expected signed
executable SHA-256; and the same measured CDHash across the staged and
installed bytes for each role. No XPC message can supply or overwrite any of
those coordinates. Dynamic NSXPC requirements pin both those exact identities
again before resuming either peer. Static matches are not kernel-accepted
connection proof, and a pre-ready reply is never authority to generate or
attest a key.

The only accepted data is the byte-exact canonical pre-ready frame for one
already authenticated original (credential, operation, pairing epoch, server
nonce, transcript, fresh pre-ready nonce and bounded expiry). Both directions
use the same scope, with distinct request and no-activation response kinds.
Timing is fenced by wall and monotonic clocks. A wrong or late frame,
interruption, loss, or duplicate retires that original; no reconnect/retry,
storage, proof or token is included. The prototype stops before creating a
connection or attaching a listener, because there is no protected mount
authority, signed broker distribution, authenticated peer qualification, or
protected runner-to-intake wiring. Offline mock transport tests do not test
or confer these permissions.

## Mac mini / HA-dev canary source bridge

Normal signed packages still have no `DJConnectProtectedMacCanary` pin and
cannot open a broker connection. The source bridge adds only this explicitly
scoped native Mac path. Shared iOS, WidgetKit, Watch and normal APNs authority
remain unchanged. With separately issued, signed release metadata, the app:

1. Checks the exact signed Mac host role, CDhash entitlement, native
   signing shape and approved HA installation against the sealed **static**
   broker pin. Pins the kernel-checked broker leaf/team/role/CDHash on private
   XPC. Uses a fresh probe nonce to obtain the **dynamic** protected run and
   approval from that same pinned peer; no use of defaults, role claims sent
   by the app, or local argument overrides. Pre-ready is completed before
   requesting the short Core challenge.
2. Checks the server-issued exact predetermined first operation, opaque
   Core credential and transcript. The broker must confirm and reserve the
   actual current pending Core original through the independently protected
   control plane before any DeviceCheck SDK call. An uncertain or expired
   original is closed, not recycled into a successor.
3. Generates and attests once in the real Mac host. Only the canonical key
   identifier and exact transcript go over the authenticated XPC connection.
   The raw Apple object stays on the existing paired App→Core register path
   after the protected broker receives the exact private API witness ACK. No
   HA bearer enters the broker; no runner credential enters the app.

The broker builds the closed canonical flat binding and ES256 witness envelope
accepted by the private canary handler. Its local reference actor exercises
pre-ready, authenticated pending confirmation and exact ACK; only an
offline conditional fixture may supply mocked protected control-plane
callbacks. The prospective ListenerDelegate pins the exact installed host;
it requires a `ProtectedMount` capability. The stock entry point fails
closed. This is a source bridge, not an installed runtime.

The unmounted protected tool verifies a local run grant from a separately
pinned issuer, distinct from the ephemeral witness signing key. That grant
binds the runtime workflow/run/attempt/check-run, prior completed catalog run,
exact approval/pair/first operation, signed artifact and independently measured
app/broker CDHashes, witness public-key digest, private origin and time window.
The mount binder checks real Security-derived pins. It cannot turn an ordinary
journal or an app-provided claim into a protected fact.

The protected client adapter obtains and verifies the API's **independently
signed** short-lived `ready` and `reserved` receipts. At mount and before the
Core challenge it uses the private broker nonce and one exact full/cohort run
grant; after challenge it sends that receipt plus the current exact server
original coordinates and verifies the returned transcript/expiry before key
generation. The final body passes the signed reservation without changing
the witness transcript or the final binding-only OIDC audience. Ready and
reserve audiences hash their entire canonical requests. The phase and final
HTTPS requests have closed paths, exact private origin, no redirects and small
response limits. Only the API final gate atomically retains evidence; neither
phase changes the registry. A loss, mismatched signer, nonce, transcript,
grant, expiry or response closes the local actor, with no second final
submission. No credential comes from the app or its HA pairing.

### Protected execution dependencies and operator decision

The completed signing/catalog run and the later live runtime run are distinct.
The protected plan comparators in `Tools/release/private_mac_canary_plan.py`
are deliberately inert. Neither accepts ordinary app fields as authority or
writes or signs an app. To complete the protected wiring:

- Authorize a **private exact broker distribution** for
  `dev.djconnect.mac.runtime-broker` (current Apple Development authority, same
  approved App Group and exact thin arm64 binary). Produce and measure the
  broker first under the existing protected Apple environment. Later stamp
  only the plan's static broker leaf/CDHash and approved HA-dev installation
  hash before signing the exact host. No prospective runtime run ID or
  ephemeral witness key is part of the signed host. Retain the distinct,
  completed catalog run and immutable signed-host artifact. A different
  broker code hash is a new static release decision, not a localhost setting.
- Establish one **later**, individually approved Mac mini job under
  `apple-secure-distribution` with scoped GitHub OIDC for only that live
  canary operation. The existing general release workflow has actions/content
  read permissions; do not broaden them for unrelated jobs. Pin its exact
  workflow/job/run/environment/host role and exact Mac mini / HA-dev current
  pairing scope and deterministic first operation. Independently preapprove
  the run's short-lived in-memory public witness key with the private API
  control plane; do not let an app/request choose the key and do not persist
  private witness key bytes or create a per-HA secret.
- Provide and independently authorize the runner-side grant issuer and
  separately pin its public key, the API's distinct phase receipt signer
  and private intake origin. Wire the approved endpoint loader and the
  narrowly scoped GitHub OIDC token source. The implemented ready/reserve
  adapter requires the matching protected API service to independently
  inspect the owner-approved run and server-backed native pending original;
  receipt of a matching App→XPC frame is insufficient.
- Register the fixed App Group Mach namespace **only for that job on the
  approved Mac mini**, with precise cleanup on loss, expiry or completion.
  Re-read the approved staged and installed app/broker signatures and exact
  CDHashes independently; enforce both runtime code requirements. Use the
  implemented private sender only after the mount, never the static
  artifact publisher, public API, ordinary app journal or an expired GitHub
  job's credential.

The verification and direct sender code are offline. There is no configured
grant/phase issuer, authorized endpoint/OIDC source, approved signed broker
distribution, launchd mount or private API activation in the normal release workflow. The production
constructor therefore cannot become reachable merely by setting a flag.
Before enabling or testing it, the operator must approve the exact
broker/package and one scoped signing/runtime sequence with those authority
bindings. The offline executable proves state/order, signature/wire
parity and closed failure behavior, not an actual XPC session, Apple
attestation, APNs delivery or visible status.
