# Protected Apple release: authenticated handoff adapters

This change adds the real host-side adapter for the internal development Apple
producer. It adds no hosted workflow, standing runner, keys, credentials,
provider egress, release upload, TestFlight export or Watch signing. It does
not change the canonical descriptor or redacted artifact wire used by Relay.

## Required independently controlled ports

- **Collector:** a separately controlled OS/service principal, different
  from candidate qualification/build and protected signing principals.
  Authorization and host ACLs must be established independently of the
  candidate or signed output. The controller pins the collector's public key
  digest and policy ID as immutable protected policy. The collector issues
  a detached SHA-256 signature over canonical JSON
  `apple_independent_package_promotion_v1`. It binds exact app source,
  qualification/package IDs and attempts and workflow blobs, registry and
  private asset identity/name/size/ZIP digest, platform/version/build/bundle
  and the unsigned executable digest. Expiry is at most 24 hours. Neither
  the old qualification job's self-generated manifest nor an independently
  unverified copy of it is accepted as authority.
- **Hosting resolver:** the protected controller must authenticate the
  actual repository/run/attempt, workflow content and private registry asset
  metadata via the respective hosting APIs. The adapter cross-checks the
  authenticated views against the detached seal. The controller job metadata
  also has to meet the existing #642 branch, exact job/runner, verifier
  revision, and sole-uploader constraints. Typed witness values are not
  proof if they were created from untrusted input JSON.
- **Signer:** a Darwin signing principal with its already approved native
  keychain/profile setup. The controller provisions the existing sign-only
  scripts and exact entitlement input files on a root-owned immutable
  directory whose pinned hashes are checked before execution. It also pins
  the approved Mac app/widget provisioning profile bytes and prior exact
  device coordinates. The iOS helper must run on a dedicated account with
  its approved development profiles in root-controlled lookup directories;
  qualification must verify those filesystem ACLs and exact profiles
  separately. Its unpaired development signature cannot authorize Watch
  or TestFlight. The build job cannot modify any of those tools, inputs, or
  profile stores. Helpers receive a private extracted tree; no build scripts,
  execution of bundle members, installer or source checkout run here.
- **Publisher:** the existing #642 callable must get an installed
  exclusive two-artifact writer from that protected job. It receives fixed
  redacted artifact/member names and in-memory canonical JSON only. It must
  fetch back the immutable hosted artifact ID/digest and ZIP payload;
  redacted producer validation is unchanged. A file written locally does
  not stand in for a hosted artifact or authenticated readback.

## Bounded unsigned package handling

The adapter reads the unlinked read-only snapshot handed by the existing
controller guard. It accepts only app-relative, case/Unicode-distinct ZIP
paths, regular files/directories and validated framework symlink graphs.
It rejects encrypted or unsupported ZIP entries, symlink ancestors and
escape paths, oversized expansion, special types and named inputs. No
resource fork, AppleDouble metadata, xattr or set-id bit is restored.
The first no-egress native qualification must prove a genuine approved
unsigned internal archive round-trips under these constraints and that the
existing Apple signature/entitlement verifier admits the exact final signed
executable. Use local receipt fixtures/isolated writer for that canary;
do not infer release authority from synthetic data.

Only after the controller, OS-protected inputs, collector seal and uploader
are independently qualified should any hosted wiring be pinned. This
adapter has no default main entry point or positive witness.

## Source-only protected development callsite

`run_authenticated_development_handoff` is the guarded entry point for a future
qualified controller, not an installed job. The exclusive-host guard must
authenticate the exact runner/job/principal and remain current before opening
signing custody and across both publications. Its upload port returns an
authenticated job-scoped receipt; a distinct read port fetches immutable
artifact ID metadata plus exact ZIP bytes. The emitter does not confer any
credibility to applicant/runner-provided booleans. A wrong job, run, attempt,
ZIP, or uncertain upload stops the pair permanently; a first artifact by
itself is not usable. There is no overwrite/retry by name.

Current stable repository facts: `apple-internal-unsigned-package.yml` builds
in candidate checkout and currently uploads only private staging checksum
evidence. The existing private install signer uses a per-release deployment
manifest, not this stable role issuer. No independently qualified collector,
signing-job principal, or sole writer is provisioned by this source. Existing
`testflight-beta.yml` exports inside a candidate-building job and publishes
its own mobile receipts. The latter cannot serve as sole-writer proof; future
qualified TestFlight input must have separately independently approved exact
IPA custody/Watch role support. Nothing here opens that production path.

The separate, default-off protected mobile Activity profile reads exactly
`DJConnectOrdinaryActivityPlaybackUpdateScope=private_existing_activity_playback_v1`
from the checked **final signed host** alongside required Live Activity
support, the exact APNs/App Attest realm, and the same measured source and
artifact. Neutral-only, absent, malformed, remote-start-like, extension,
Mac, and Watch evidence cannot gain this role. With explicit protected policy,
the iPhone/iPad host rows alone add
`activitykit_playback_update_scope=private_existing_activity_playback_v1`
and `["ask_dj","live_activity","moments"]`. Legacy alert and separate WidgetKit
rows remain unchanged. The all-source TestFlight reader can project the same
host proof from a privately qualified final IPA; the existing exporter does
not automatically activate it. This role describes **updates to an existing
activity only**. Independent Relay release authority, current signed
installation, per-activity token, explicit current owner consent and
generation/expiry still gate every delivery. No new start capability exists.
