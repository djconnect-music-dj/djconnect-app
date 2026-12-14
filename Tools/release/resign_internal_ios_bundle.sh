#!/bin/bash
set -euo pipefail

# Re-sign an already checksum-verified unsigned iOS bundle for one approved
# internal iPhone + paired Watch target, or one approved iPad target. Profiles
# and private keys stay local.

if test "$#" -ne 3 && test "$#" -ne 4 && test "$#" -ne 5; then
  echo "usage: $0 <DJConnect.app> <signing-identity> <ios-device-udid> [watch-udid]" >&2
  echo "The protected paired receipt-only relay supplies its verified inputs as the fifth argument." >&2
  exit 64
fi

app_bundle="$1"
signing_identity="$2"
ios_device_udid="$3"
watch_udid="${4:-}"
protected_watch_inputs="${5:-}"
if test "$#" -eq 5; then
  test -n "$protected_watch_inputs" && test "${OPERATION:-}" = signed_host_receipt_only
  if test "${GITHUB_REF:-}" = refs/heads/project-release-controller; then
    # The pinned controller has verified Core, both devices, the profile and all four binaries.
    [[ "${DJC_PROJECT_RELEASE:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[1-9][0-9]*$ ]] || exit 64
    test "${MANIFEST_ID:-}" = "release-apple-internal-$DJC_PROJECT_RELEASE-iphone-watch-moment-attest"
  else
    case "${MANIFEST_ID:-}" in
      release-apple-internal-4.1.20-40588-iphone-watch-moment-attest|release-apple-internal-4.1.22-40590-iphone-watch-moment-attest|release-apple-internal-4.1.23-40591-iphone-watch-moment-attest) ;;
      *) exit 64 ;;
    esac
    test "${GITHUB_REF:-}" = refs/heads/main
  fi
  test "$protected_watch_inputs" = "$(dirname "$app_bundle")/watch-signing-inputs"
  test -n "$watch_udid" && test -d "$protected_watch_inputs" && test ! -L "$protected_watch_inputs"
  for f in watch-info.plist watch-entitlements.plist watch-profile-sha256.txt watch-profile-path.txt; do
    test -f "$protected_watch_inputs/$f" && test ! -L "$protected_watch_inputs/$f"
  done
fi

test -d "$app_bundle"
security find-identity -v -p codesigning | grep -F -- "$signing_identity" >/dev/null

profiles=(
  "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
  "$HOME/Library/MobileDevice/Provisioning Profiles"
)
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

sign_bundle() {
  local bundle="$1" identifier required_udid profile decoded entitlements apns_environment
  identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Info.plist")"
  required_udid="$ios_device_udid"
  if [[ "$identifier" == *".watch"* ]]; then
    test -n "$watch_udid" || { echo "watch bundle found without an approved Watch UDID" >&2; exit 1; }
    required_udid="$watch_udid"
  fi
  entitlements="$scratch/${identifier}.entitlements.plist"
  if [[ -n "$protected_watch_inputs" && "$identifier" = dev.djconnect.ios.watch ]]; then
    # Receipt-only sidecars were produced from the immutable approved archive
    # and exact staged CMS. Never pick an ordinary/global or wildcard Watch profile.
    test "$bundle" = "$app_bundle/Watch/DJConnect.app"
    profile="$(cat "$protected_watch_inputs/watch-profile-path.txt")"
    local expected_profile_sha
    expected_profile_sha="$(cat "$protected_watch_inputs/watch-profile-sha256.txt")"
    printf '%s' "$expected_profile_sha" | grep -Eq '^[0-9a-f]{64}$'
    test -f "$profile" && test ! -L "$profile"
    test "$(shasum -a 256 "$profile" | awk '{print $1}')" = "$expected_profile_sha"
    test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.devicecheck.appattest-environment' "$protected_watch_inputs/watch-entitlements.plist")" = development
    cp "$protected_watch_inputs/watch-info.plist" "$bundle/Info.plist"
    cp "$protected_watch_inputs/watch-entitlements.plist" "$entitlements"
  else
    profile="$(/usr/bin/python3 "$script_dir/select_internal_ios_profile.py" \
      "$identifier" "$required_udid" "$signing_identity" "${profiles[@]}")"
    decoded="$scratch/${identifier}.profile.plist"
    security cms -D -i "$profile" > "$decoded"
    plutil -extract Entitlements xml1 -o "$entitlements" "$decoded"
  fi
  if [[ "$identifier" = dev.djconnect.ios ]]; then
    # A provisioning profile lists allowed values. The signed application
    # requests a single App Attest environment, matching the iOS target.
    /usr/bin/python3 - "$entitlements" <<'PYTHON'
import plistlib
from pathlib import Path
import sys

path = Path(sys.argv[1])
values = plistlib.loads(path.read_bytes())
key = "com.apple.developer.devicecheck.appattest-environment"
provided = values.get(key)
if provided != "development" and not (
    isinstance(provided, list) and "development" in provided
):
    raise SystemExit("The selected iOS profile does not allow App Attest development")
values[key] = "development"
path.write_bytes(plistlib.dumps(values))
PYTHON
  fi
  case "$identifier" in
    dev.djconnect.ios|dev.djconnect.ios.track-insight-widget|dev.djconnect.ios.watch|dev.djconnect.ios.watch.complications)
      apns_environment="$(/usr/libexec/PlistBuddy -c 'Print :aps-environment' "$entitlements")"
      test "$apns_environment" = development
      # Seal the selected environment into the bundle for iOS and watchOS, where
      # Security does not expose the macOS process entitlement reader.
      /usr/libexec/PlistBuddy -c 'Delete :DJConnectInternalAPNSEnvironment' "$bundle/Info.plist" >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :DJConnectInternalAPNSEnvironment string $apns_environment" "$bundle/Info.plist"
      ;;
  esac
  cp "$profile" "$bundle/embedded.mobileprovision"
  /usr/bin/codesign --force --sign "$signing_identity" --entitlements "$entitlements" --timestamp=none --generate-entitlement-der "$bundle"
  case "$identifier" in
    dev.djconnect.ios|dev.djconnect.ios.track-insight-widget|dev.djconnect.ios.watch|dev.djconnect.ios.watch.complications)
      /usr/bin/codesign -d --entitlements - --xml "$bundle" > "$scratch/signed.plist"
      test "$(/usr/libexec/PlistBuddy -c 'Print :aps-environment' "$scratch/signed.plist")" = "$apns_environment"
      test "$(/usr/libexec/PlistBuddy -c 'Print :DJConnectInternalAPNSEnvironment' "$bundle/Info.plist")" = "$apns_environment"
      if [[ "$identifier" = dev.djconnect.ios || ( -n "$protected_watch_inputs" && "$identifier" = dev.djconnect.ios.watch ) ]]; then
        test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.devicecheck.appattest-environment' "$scratch/signed.plist")" = development
      fi
      ;;
  esac
}

find "$app_bundle" -name '._*' -type f -delete
xattr -cr "$app_bundle"
if test -z "$watch_udid"; then
  # An iPad is a standalone internal target. Do not sign or ship the embedded
  # Watch companion without an explicitly approved paired Watch device.
  rm -rf "$app_bundle/Watch"
fi
find "$app_bundle" -type d -name '*.framework' -print0 | while IFS= read -r -d '' framework; do
  /usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$framework"
done
find "$app_bundle" -type f -name '*.dylib' -print0 | while IFS= read -r -d '' library; do
  /usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$library"
done
find "$app_bundle" \( -name '*.app' -o -name '*.appex' \) -type d -depth -print0 | while IFS= read -r -d '' bundle; do
  sign_bundle "$bundle"
done
/usr/bin/codesign --verify --deep --strict "$app_bundle"
