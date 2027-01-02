"""Synthetic directory and Matrix snapshots. No live identity or admin APIs."""

from dataclasses import replace
import unittest

from scripts import matrix_board as board


MXID = "@example:heartlandta.org"
RESCUE = "@rescue:heartlandta.org"
MANUAL = "@independent:heartlandta.org"
MEMBER = board.Member(subject="100000000000000000001", email="person@psychedelickc.org",
                      kind="USER", status="ACTIVE", direct=True, internal=True, suspended=False)
GROUP = board.Roster(group_id="group123", email="board@psychedelickc.org",
                     fetched_at=1000, complete=True, members=(MEMBER,))
BINDING = board.Binding(subject=MEMBER.subject, email=MEMBER.email,
                        hosted_domain="psychedelickc.org", mxid=MXID,
                        verified=True, email_verified=True)
NONE = board.Plan(frozenset(), frozenset(), frozenset())


def plan(**changes):
    inputs = dict(pinned_group_id="group123", roster=GROUP, bindings=(BINDING,),
                  admins={MANUAL, RESCUE}, managed=set(), protected={RESCUE},
                  now=1060, max_age=60)
    return board.plan(**(inputs | changes))


class BoardPolicyTests(unittest.TestCase):
    def test_grants_are_idempotent_and_only_own_new_admins(self):
        first = plan()
        self.assertEqual(first, board.Plan(frozenset({MXID}), frozenset(), frozenset({MXID})))
        self.assertEqual(plan(admins={RESCUE, MANUAL, MXID}, managed=first.managed),
                         replace(NONE, managed=first.managed))
        self.assertEqual(plan(admins={RESCUE, MANUAL, MXID}), NONE)
        self.assertEqual(plan(protected={MXID, RESCUE}), NONE)

    def test_exact_workspace_domains(self):
        for domain in ("psychedelickc.org", "heartlandta.org", "safejourneysanctum.org"):
            address = "person@" + domain
            roster = replace(GROUP, members=(replace(MEMBER, email=address),))
            binding = replace(BINDING, hosted_domain=domain, email=address.upper())
            self.assertEqual(plan(roster=roster, bindings=(binding,)).grant, {MXID})
        for domain in ("", "gmail.com", "sub.heartlandta.org", "psychedelickc.org.evil",
                       "safejourneysanctum.org.", "psychedelicKc.org", None):
            with self.subTest(domain=domain):
                self.assertEqual(plan(bindings=(replace(BINDING, hosted_domain=domain),)), NONE)
                address = "person@" + str(domain)
                roster = replace(GROUP, members=(replace(MEMBER, email=address),))
                self.assertEqual(plan(roster=roster, bindings=(replace(BINDING, email=address),)), NONE)

    def test_membership_requires_direct_active_internal_user(self):
        for change in ({"direct": False}, {"direct": 1}, {"internal": False}, {"suspended": True},
                       {"suspended": None}, {"kind": "GROUP"}, {"kind": "CUSTOMER"},
                       {"status": "SUSPENDED"}, {"status": "UNKNOWN"}):
            with self.subTest(change=change):
                roster = replace(GROUP, members=(replace(MEMBER, **change),))
                self.assertEqual(plan(roster=roster), NONE)
                self.assertEqual(plan(roster=roster, admins={MXID, RESCUE}, managed={MXID}),
                                 replace(NONE, revoke=frozenset({MXID})))

    def test_no_fallback_from_subject_to_email_or_mxid(self):
        self.assertEqual(plan(bindings=()), NONE)
        for change in ({"subject": "100000000000000000002"}, {"email": "example@psychedelickc.org"},
                       {"verified": False}, {"email_verified": False}, {"verified": "true"},
                       {"email_verified": 1}, {"mxid": "@example:other.heartlandta.org"},
                       {"mxid": "@example:heartlandta.org:443"}, {"mxid": "@person"}, {"mxid": ""}):
            with self.subTest(change=change):
                self.assertEqual(plan(bindings=(replace(BINDING, **change),)), NONE)
        with self.assertRaises(ValueError):
            plan(bindings=({"sub": MEMBER.subject, "email": MEMBER.email, "groups": [GROUP.email],
                            "preferred_username": MXID, "verified": True},))

    def test_never_grants_service_identities(self):
        for name in ("_ooye_bot", "_ooye_member", "_other", "lucidity-alerts", "conduit",
                     "conduwuit", "continuwuity", "server", "ooye"):
            with self.subTest(name=name):
                self.assertEqual(plan(bindings=(replace(BINDING, mxid=f"@{name}:heartlandta.org"),)), NONE)

    def test_empty_complete_roster_only_withdraws_our_grants(self):
        empty = replace(GROUP, members=())
        result = plan(roster=empty, admins={MXID, MANUAL, RESCUE}, managed={MXID, RESCUE})
        self.assertEqual(result, replace(NONE, revoke=frozenset({MXID})))
        self.assertEqual(plan(roster=empty, managed=result.managed), NONE)
        self.assertEqual(plan(roster=empty, managed={MXID}), NONE)

    def test_rejects_ambiguous_subjects_and_many_to_one_bindings(self):
        other = replace(BINDING, subject="100000000000000000002", email="other@heartlandta.org")
        for change in ({"roster": replace(GROUP, members=(MEMBER, MEMBER))},
                       {"bindings": (BINDING, replace(BINDING, mxid=MANUAL))},
                       {"bindings": (BINDING, other)}, {"bindings": (replace(BINDING, subject=""),)},
                       {"bindings": (replace(BINDING, subject=MEMBER.email),)}, {"bindings": None}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                plan(**change)

    def test_bad_snapshots_are_not_authoritative_empty_rosters(self):
        for change in ({"group_id": "different"}, {"group_id": ""}, {"email": "board@heartlandta.org"},
                       {"email": "board@psychedelickc.org.evil"}, {"complete": False}, {"complete": 1},
                       {"fetched_at": 999}, {"fetched_at": 1061}, {"fetched_at": None}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                plan(roster=replace(GROUP, members=(), **change), admins={MXID, RESCUE}, managed={MXID})
        for change in ({"pinned_group_id": ""}, {"max_age": 0}, {"admins": None},
                       {"protected": RESCUE}, {"managed": None}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                plan(**change)


class ProvisioningTests(unittest.TestCase):
    def prepare(self, *users, **changes):
        args = dict(pinned_group_id=GROUP.group_id, roster=replace(GROUP, members=users),
                    occupied={RESCUE}, reserved={RESCUE}, links={}, now=1060, max_age=60)
        return board.provision(**(args | changes))

    def test_provision_once_and_keep_verified_id_across_rename(self):
        for domain in board.DOMAINS:
            user = replace(MEMBER, email='New.Name@' + domain)
            mxid = '@new.name:heartlandta.org'
            subject = board.dex_subject(user.subject)
            self.assertEqual(self.prepare(user).create, ((mxid, subject),))
            for again in (user, replace(user, email='renamed@heartlandta.org')):
                result = self.prepare(again, occupied={mxid}, links={subject: mxid})
                self.assertEqual(result, board.Provisioning((), frozenset()))

    def test_existing_or_conflicting_names_need_review(self):
        name = '@person:heartlandta.org'
        for args in [dict(occupied={name}), dict(reserved={name}),
                     dict(occupied={name}, links={'previous_owner':name})]:
            self.assertEqual(self.prepare(MEMBER, **args).review, {MEMBER.subject})
        other = replace(MEMBER, subject='20002', email='PERSON@safejourneysanctum.org')
        result = self.prepare(other, MEMBER)
        self.assertEqual(result.create, ())
        self.assertEqual(result.review, {MEMBER.subject, other.subject})
        for local in ('-unsafe', 'lucidity-alerts', 'conduit', '_ooye_bot', 'a b', 'a/b'):
            self.assertFalse(self.prepare(replace(MEMBER, email=local+'@heartlandta.org')).create)

    def test_inactive_nested_foreign_stale_and_inconsistent(self):
        for change in ({'status':'SUSPENDED'}, {'suspended':True}, {'internal':False},
                       {'kind':'GROUP'}, {'direct':False}, {'email':'a@example.org'}):
            self.assertEqual(self.prepare(replace(MEMBER, **change)), board.Provisioning((), frozenset()))
        for args in (dict(now=1061), dict(links={'dangling':MXID}), dict(pinned_group_id='other'),
                     dict(links={'first':RESCUE, 'second':RESCUE})):
            with self.assertRaises(ValueError):
                self.prepare(MEMBER, **args)
