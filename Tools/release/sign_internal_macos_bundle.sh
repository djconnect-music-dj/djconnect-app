#!/bin/bash
set -euo pipefail

test "$#" -eq 2
app_bundle="$1"
signing_identity="$2"
: "${MAC_APP_PROFILE:?Missing runner-local macOS app provisioning profile path}"
: "${MAC_WIDGET_PROFILE:?Missing runner-local macOS widget provisioning profile path}"
: "${MAC_MINI_PROVISIONING_UDID:?Missing Mac mini provisioning UDID}"
: "${MACBOOK_PROVISIONING_UDID:?Missing MacBook provisioning UDID}"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

sign_bundle() {
  local bundle="$1" profile="$2" requested="$3" expected_id="$4" identifier
  local attest_key=com.apple.developer.devicecheck.appattest-environment claim
  local opt_in_key=com.apple.developer.devicecheck.app-attest-opt-in
  identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")"
  test "$identifier" = "$expected_id"
  security cms -D -i "$profile" > "$scratch/profile.plist"
  /usr/bin/python3 Tools/release/macos_development_entitlements.py "$scratch/profile.plist" \
    "$requested" "$scratch/entitlements.plist" "$identifier" "$signing_identity" \
    "$MAC_MINI_PROVISIONING_UDID" "$MACBOOK_PROVISIONING_UDID"
  cp "$profile" "$bundle/Contents/embedded.provisionprofile"
  local signing_flags=()
  if test "$expected_id" = dev.djconnect.mac &&
      claim="$(/usr/libexec/PlistBuddy -c 'Print :DJConnectMacNativeAttestationProfile' "$bundle/Contents/Info.plist" 2>/dev/null)"; then
    case "$claim" in
      macos_sandbox_apns_production_app_attest_v1|macos_project_release_v1) ;;
      *) return 1 ;;
    esac
    signing_flags+=(--options runtime)
  fi
  /usr/bin/codesign --force --sign "$signing_identity" --timestamp=none \
    ${signing_flags[@]+"${signing_flags[@]}"} \
    --entitlements "$scratch/entitlements.plist" --generate-entitlement-der "$bundle"
  /usr/bin/codesign -d --entitlements - --xml "$bundle" > "$scratch/signed.plist"
  test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.aps-environment' "$scratch/signed.plist")" = development
  if test "$expected_id" = dev.djconnect.mac; then
    test "$(/usr/libexec/PlistBuddy -c "Print :$opt_in_key:0" "$scratch/signed.plist")" = CDhash
  elif /usr/libexec/PlistBuddy -c "Print :$opt_in_key" "$scratch/signed.plist" >/dev/null 2>&1; then
    echo "Signed Mac widget claimed host App Attest Opt-In." >&2
    return 1
  fi
  if claim="$(/usr/libexec/PlistBuddy -c "Print :$attest_key" "$scratch/entitlements.plist" 2>/dev/null)"; then
    test "$claim" = development
    test "$(/usr/libexec/PlistBuddy -c "Print :$attest_key" "$scratch/signed.plist")" = "$claim"
  elif /usr/libexec/PlistBuddy -c "Print :$attest_key" "$scratch/signed.plist" >/dev/null 2>&1; then
    echo "Signed Mac component claimed unapproved App Attest." >&2
    return 1
  fi
}

widget_identifier=dev.djconnect.mac.track-insight-widget
widget_bundle=""
for extension in "$app_bundle"/Contents/PlugIns/*.appex; do
  test -d "$extension" || continue
  identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$extension/Contents/Info.plist")"
  test "$identifier" = "$widget_identifier" || continue
  if test -n "$widget_bundle"; then
    echo "Multiple extensions match the approved macOS widget bundle identifier." >&2
    exit 1
  fi
  widget_bundle="$extension"
done
if test -z "$widget_bundle"; then
  echo "No extension matches the approved macOS widget bundle identifier." >&2
  exit 1
fi

find "$app_bundle" -depth -type d -name '*.framework' -print0 | while IFS= read -r -d '' framework; do
  /usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$framework"
done
sign_bundle "$widget_bundle" "$MAC_WIDGET_PROFILE" \
  Apps/DJConnectTrackInsightWidgets/DJConnectTrackInsightWidgetsMac.entitlements "$widget_identifier"
sign_bundle "$app_bundle" "$MAC_APP_PROFILE" Apps/DJConnectMac/DJConnectMac.entitlements dev.djconnect.mac
/usr/bin/codesign --verify --deep --strict "$app_bundle"
/usr/bin/python3 Tools/release/apple_build_capabilities.py product "$app_bundle" --platform macos --signed --environment development
