# Session Voor jou: Apple implementation

## Source boundary

Implements Core `SESSION_FOR_YOU_V1.md` from Source PR1463
(`b8c07abd434abb06bed8fbedd1a7a3a10f3c32b5`), finalized by PR1464
(`2bcc36150544b044c6c48fa6690086debd6e9c4c`).
The checked-in JSON is Core's synthetic measured example, not a live Profile,
Spotify result, provider credential, or device authority. Backend-authored labels
and intro are rendered unchanged (the example includes an English intro).

The card is an iOS/iPadOS/macOS Session surface. It is not a Watch launcher or a
local recommendation engine. An authenticated Profile conversation owner and
the Core capability must qualify before choices can appear.

## Behavior

- The DJ avatar opens the Moments menu. For-you is a peer of the other options.
  Its three genre choices replace the list inside the same card.
- Opening requests fresh choices through Core's manual-open contract. A new
  app-started Session opts out of automatic preparation. Polling while the
  detail is mounted reads the cached projection.
- Selection carries the original opaque action and Session thread through Ask DJ,
  with audio response `never`. An output choice uses that same conversation route.
- Acknowledgement or unrelated playback does not locally hide the offer. Core's
  confirmed projection controls visibility. Unknown outcomes are not retried.
- The back arrow returns to the Moments menu locally. Open the option again for
  a fresh offer. A request to prepare choices never starts playback.
- Original wall/monotonic leases only shrink; setting, owner, origin and Session
  changes fence old choices. Older Core versions use their explicit refresh
  prompt when the user opens For-you.
- Only the bounded visual recipe enters local Foundation Models. Actions, URIs,
  conversation and Profile data do not. An unavailable model uses an honestly
  labelled procedural illustration. The Session illustration cache is bounded.

## Validation

Contract/model tests exercise malformed/future offers, original thread and action
identity, no initial effect, music already playing, expiry, scope changes,
unknown outcomes, legacy terminal projections and output-choice bubble dispatch.
The native iPhone simulator test checks the initial menu, three in-bounds
choices, one request per open and no server operation when returning.

Run the loopback-only rendering fixture explicitly:

```sh
python3 Tools/qualification/for-you/native_fixture.py
```

Then run the named UI test with `TEST_RUNNER_DJCONNECT_FOR_YOU_UI_FIXTURE=1`.
Without that explicit fixture flag the test is skipped, not accepted as native
qualification. The fixture has no playback effect adapter.

Unsigned builds and synthetic tests do not qualify live Core installation,
Spotify mix playback, local Foundation Models generation, physical Apple devices,
APNs, or real music output. These require separate integrated acceptance.
