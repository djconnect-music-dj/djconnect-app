import hashlib
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'release'))
from select_internal_ios_profile import select_profile


class InternalIOSDevelopmentProfileTests(unittest.TestCase):
    now = datetime(2026, 11, 26, tzinfo=timezone.utc)
    bundle = 'dev.djconnect.ios.track-insight-widget'
    identity = hashlib.sha1(b'fixture certificate').hexdigest().upper()

    def profile(self, days=5, **overrides):
        return {
            'Entitlements': {
                'application-identifier': f'TEAM.{self.bundle}',
                'get-task-allow': True,
                'aps-environment': 'development',
                'com.apple.security.application-groups': ['group.dev.djconnect'],
            },
            'DeveloperCertificates': [b'fixture certificate'],
            'ProvisionedDevices': ['approved-device'],
            'ExpirationDate': (self.now + timedelta(days=days)).replace(tzinfo=None),
            **overrides,
        }

    def select(self, candidates):
        return select_profile(candidates, self.bundle, 'approved-device', self.identity, self.now)

    def test_selects_longest_lived_equivalent_profile(self):
        self.assertEqual(self.select([('older', self.profile()), ('renewed', self.profile(30))]), 'renewed')

    def test_expired_wrong_certificate_and_partial_device_do_not_contend(self):
        candidates = [
            ('expired', self.profile(0)),
            ('wrong-cert', self.profile(40, DeveloperCertificates=[b'other certificate'])),
            ('partial-device', self.profile(40, ProvisionedDevices=['other-approved-device'])),
            ('current', self.profile()),
        ]
        self.assertEqual(self.select(candidates), 'current')

    def test_conflicting_authorized_entitlements_fail_closed(self):
        different = self.profile(30)
        different['Entitlements']['keychain-access-groups'] = ['TEAM.another-group']
        with self.assertRaisesRegex(ValueError, 'Conflicting'):
            self.select([('current', self.profile()), ('different', different)])

    def test_exact_profile_wins_over_wildcard(self):
        wildcard = self.profile(30)
        wildcard['Entitlements']['application-identifier'] = 'TEAM.dev.djconnect.*'
        self.assertEqual(self.select([('wildcard', wildcard), ('exact', self.profile())]), 'exact')

    def test_watch_widget_needs_its_own_development_apns_profile(self):
        self.bundle = 'dev.djconnect.ios.watch.complications'
        unsigned = self.profile(40)
        del unsigned['Entitlements']['aps-environment']
        production = self.profile(50)
        production['Entitlements']['aps-environment'] = 'production'
        wildcard = self.profile(60)
        wildcard['Entitlements'].update({
            'application-identifier': 'TEAM.dev.djconnect.ios.watch.*', 'aps-environment': 'development',
        })
        candidates = [('unsigned', unsigned), ('production', production), ('wildcard', wildcard)]
        with self.assertRaisesRegex(ValueError, 'No current development profile'):
            self.select(candidates)
        qualified = self.profile(20)
        qualified['Entitlements']['aps-environment'] = 'development'
        self.assertEqual(self.select([*candidates, ('qualified', qualified)]), 'qualified')

    def test_rejects_profile_without_group_or_development_push(self):
        for key in ('aps-environment', 'com.apple.security.application-groups'):
            candidate = self.profile()
            del candidate['Entitlements'][key]
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, 'required capabilities'):
                self.select([('missing', candidate)])

    def test_requires_development_attest_for_iphone_host(self):
        self.bundle = 'dev.djconnect.ios'
        candidate = self.profile()
        with self.assertRaisesRegex(ValueError, 'required capabilities'):
            self.select([('missing', candidate)])
        candidate['Entitlements']['com.apple.developer.devicecheck.appattest-environment'] = ['development', 'production']
        self.assertEqual(self.select([('qualified', candidate)]), 'qualified')

    def test_multiple_wildcard_profiles_remain_ambiguous(self):
        wildcard = self.profile(30)
        wildcard['Entitlements']['application-identifier'] = 'TEAM.dev.djconnect.*'
        with self.assertRaisesRegex(ValueError, 'Multiple wildcard'):
            self.select([('older', wildcard), ('renewed', wildcard)])
