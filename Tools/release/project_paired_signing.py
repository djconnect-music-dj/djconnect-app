"""Protected descriptor path for an intact development phone and Watch pair."""
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import plistlib
import re

from protected_watch_moment_evidence import PHONE, WATCH, PHONE_WIDGET, WATCH_WIDGET, TEAM, APP_GROUPS, APP_GROUP
from protected_watch_moment_relay import app_targets, verified_cms, APS
from protected_watch_moment_signing_plan import _read_regular, _watch_plan, ROLE_KEY
from signed_iphone_host_receipt import require, read_signed_host
from protected_watch_moment_evidence import signing_requirement, read_candidate


@dataclass(frozen=True)
class Pair:
    watch_udid: str
    profile: Path
    executables: tuple


def constraints(review, package):
    pair = review.pair
    require(type(pair) is Pair and review.target == 'iphone' and package.platform == 'ios'
            and re.fullmatch('[a-fA-F0-9-]{8,64}', pair.watch_udid))
    plan = json.loads(review.manifest)['deployment_constraints'][ROLE_KEY]
    require(re.fullmatch('[a-f0-9]{64}', plan['selected_watch_profile_sha256'])
            and re.fullmatch('[a-f0-9]{40}', plan['selected_watch_signing_leaf_sha1']))
    return dict(dispatch_now=[], signing_receipt_only=['iphone'], watch_moment_first_key_v1=dict(
        role='watch_moment_alert', operation='signed_host_receipt_only', target_device='iphone',
        paired_watch_validation='required', bundle_id=WATCH, team_id=TEAM, signed_build=package.build,
        apns_environment='sandbox', app_attest_environment='development',
        selected_watch_profile_sha256=plan['selected_watch_profile_sha256'],
        selected_watch_signing_leaf_sha1=plan['selected_watch_signing_leaf_sha1']))


def family(app, package, pair):
    watch, widgets = app_targets(app)
    expected = [(app, PHONE), (watch, WATCH), *widgets]
    require({p for p in app.rglob('*') if p.suffix.lower() in ('.app', '.appex')}
            == {p for p, _ in expected[1:]})
    measured = {}
    for folder, identifier in expected:
        data = plistlib.loads(_read_regular(folder/'Info.plist', 131072))
        name = data['CFBundleExecutable']
        wrist = identifier in (WATCH, WATCH_WIDGET)
        require(data['CFBundleIdentifier'] == identifier and data['CFBundleVersion'] == package.build
                and data['CFBundleShortVersionString'] == package.version
                and data['CFBundleSupportedPlatforms'] == (['WatchOS'] if wrist else ['iPhoneOS'])
                and data['UIDeviceFamily'] == ([4] if wrist else [1, 2])
                and data[APS] == 'development' and name == Path(name).name and name not in ('', '.', '..'))
        measured[identifier] = hashlib.sha256(_read_regular(folder/name, 268435456)).hexdigest()
    require(len(pair.executables) == 4 and measured == dict(pair.executables)
            and measured[PHONE] == package.unsigned_executable_sha256)
    return watch, widgets


def prepare(app, package, review, policy, job):
    from protected_apple_release_adapters import _root_owned_file
    pair = review.pair
    watch, widgets = family(app, package, pair)
    manifest = json.loads(review.manifest)
    require(manifest['deployment_constraints'] == constraints(review, package)
            and policy.ios_device_udid.lower() != pair.watch_udid.lower())
    plan = manifest['deployment_constraints'][ROLE_KEY]
    digest = plan['selected_watch_profile_sha256']
    path = _root_owned_file(pair.profile, digest, limit=1048576)
    blob = _read_regular(path, 1048576)
    require(hashlib.sha256(blob).hexdigest() == digest)
    profile = verified_cms(blob)
    leaf = policy.signing_identity.lower()
    info = plistlib.loads(_read_regular(watch/'Info.plist', 131072))
    changes = _watch_plan(manifest=manifest, version=package.version, build=package.build,
                          nested_watch_info=info, selected_profile=profile,
                          selected_profile_sha256=digest, expected_watch_udid=pair.watch_udid,
                          signing_identity_sha1=leaf, now=datetime.now(timezone.utc))
    info.update(changes['marker_updates'])
    grants = dict(profile['Entitlements'], **changes['expected_signed_entitlement_updates'])
    folder = app.parent/'watch-signing-inputs'
    folder.mkdir(mode=0o700)
    for name, value in [('watch-info.plist', plistlib.dumps(info)),
                        ('watch-entitlements.plist', plistlib.dumps(grants)),
                        ('watch-profile-path.txt', str(path).encode()),
                        ('watch-profile-sha256.txt', digest.encode())]:
        with (folder/name).open('xb') as stream:
            stream.write(value)

    def verify():
        signed_info, entitlements = read_signed_host(watch, signing_requirement=signing_requirement(WATCH, leaf))
        require(signed_info == info and entitlements == grants)
        for bundle, identifier in [(app, PHONE), *widgets]:
            i, e = read_signed_host(bundle, signing_requirement=signing_requirement(identifier, leaf))
            require(i['CFBundleIdentifier'] == identifier and i['CFBundleVersion'] == package.build
                    and i['CFBundleShortVersionString'] == package.version and e['aps-environment'] == 'development'
                    and e['application-identifier'] == TEAM + '.' + identifier and APP_GROUP in e[APP_GROUPS])
            if identifier != PHONE:
                require(i['NSExtension']['NSExtensionPointIdentifier'] == 'com.apple.widgetkit-extension')
        facts = dict(repository='djconnect-music-dj/djconnect-app', candidate_sha=package.source_sha,
                     relay_source_sha=job.run.head_sha, run_id=job.run.run, run_attempt=job.run.attempt,
                     manifest_id=manifest['manifest_id'], artifact_id=package.private_asset_id,
                     artifact_sha256=package.package_sha256)
        return read_candidate(app, watch, facts, expected_profile_sha256=digest, signing_leaf_sha1=leaf)

    return folder, verify
