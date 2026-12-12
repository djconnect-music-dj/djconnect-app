# Review only: protected Apple signing and role-evidence controller

This adds no active workflow, runtime authority, credential access, signing,
publisher, or release automation. Baseline Apple main is
`917956579749ed3c3e3f4e8e2422a5aa1d79acce` plus the reviewed inert producer.
Tests inject synthetic signed facts and an in-memory redacted uploader.

## Sanctioned inputs, exact trust boundary

The existing `apple-internal-unsigned-package.yml` pairs a successful exact
`ci.yml` main-push run to the requested app SHA, builds signed-disabled iOS
and Mac products in ordinary qualification, and writes immutable-sized private
handoff archives. It records app source, qualification run ID, packaging
workflow SHA and run/attempt, version/build, plus each ZIP and executable
digest. Public hosted artifact is only its checksum report, not a signed build.
Existing protected Mac and iPhone/iPad distribution stages consume approved
private registry asset IDs+hashes; neither the unsigned package nor these
historical device manifests authorizes any new dispatch.

Once-only controller pin: repository ID `1264041589`, controller workflow
`.github/workflows/apple-project-release-controller.yml`, protected
`refs/heads/project-release-controller`, one vetted immutable controller commit
and workflow content blob, independent vetted verifier revision, protected
`apple-project-release-signing` environment, existing qualified runner
`djconnect-apple-macos-macmini`, and sole trusted job
**Sign and verify exact Apple push release**. Separately pin unchanged
qualification and package workflow content. These controller objects are
proposed; none is declared in code or installed. APP source and controller
commit must be distinct. Normal app versions/SHA don't rotate controller
trust. Candidate source is never checked out, built, loaded or executed in the
signing/verifying/upload job.

Logical ordered steps (review actual executable topology before pinning):
1. **Resolve immutable qualified unsigned Apple package**: authenticate hosting
   metadata and exact successful CI and packaging attempts/workflow contents,
   independent package origin/approved private registry asset and SHA-256.
2. **Sign and verify exact final Apple push release**: outside candidate source,
   in the same protected Mac signer lifetime, read an unlinked, read-only
   snapshot of the verified package directly (not candidate path re-open).
   The callable verifies the literal packaged root plist, bundle/version/build
   and original executable bytes against the verified packaging record. Only a
   pinned private no-execution extractor/signer may consume the sealed bytes;
   verify the final native signed tree and its exact signed executable before
   existing trap cleanup. Never use installation as a proof step.
3. **Publish redacted project push role evidence**: only the fixed per-attempt
   named redacted JSON, through the sole protected uploader, with exact
   immutable ID/digest and downloaded ZIP review.
4. **Publish redacted project push verification**: second closed per-attempt
   redacted artifact binds the first accepted ID/digest and descriptor digests.
   A same-step implementation must have the actual equivalent ordered calls
   inside the pinned step; do not claim fictitious separate hosted steps.

Use existing Mac/Python 3.9/native signature tools, not candidate binaries.
Normal candidate packaging runs `xcodebuild` separately. The current
TestFlight workflow itself checks out/builds candidate app code inside the
protected signing job; it does not meet the new controller boundary. Do not
admit TestFlight or Watch via this callable. A later TestFlight split requires
a separately qualified distribution-ready unsigned archive (including proper
Info realm and exact version/build) and a pinned export/sign-only process that
does not run app build scripts; recheck true final IPA lineage/provenance.
Watch Smart Stack, native Watch Moments and ActivityKit authorization remain
separate. No product or device scope is enabled by this controller.

## Concrete live blockers, not hidden defaults

- Authenticate the immutable controller and its full executable/upload topology
  independently, including exclusive upload control in that run/attempt.
  Existing hosted artifact metadata does not identify which job uploaded it.
  Current package job runs candidate build as the same runner account before
  its checksum publisher; the package JSON alone is not independent proof of
  original compiler inputs or exclusive publication. A real authenticated seal
  from an independently trusted package collector/private promotion, checked
  against protected build-job provenance and exact allowed bytes, is still
  required. Do not hard-code a positive witness or pass it from arbitrary JSON.
- Implement/review the pinned package extraction and existing signing-helper
  adapter as data only on the already-approved runner. It receives a read-only
  anonymous package snapshot. This reference reads its exact plist/executable
  without unpacking arbitrary members. Real extraction must fail closed on
  traversal, case-collision, symlink escape and package shape, isolating the
  supported filesystem structures of a genuine sanctioned Apple archive.
  No qualified data-only signer adapter or actual release archive is included.
- Bind and verify the exclusive trusted two-artifact uploader/readback using
  the already-authorized job and Actions scope. It receives only canonical
  JSON bytes and fixed logical names; never receives app/IPA paths, signed ZIP,
  device IDs, profiles or keys. No standing issuer key or added permissions.
  Keep Relay intake unmounted until the proven hosted topology and authenticated
  redacted outcome are independently verified. Do not feed a redacted artifact
  into a role that assumes it is the actual signed package.

The cautionary checks are executable in local fixtures only. The witness
dataclasses constrain already authenticated inputs; they do not authenticate
provider facts by themselves, and the fixture defaults must never configure live.
