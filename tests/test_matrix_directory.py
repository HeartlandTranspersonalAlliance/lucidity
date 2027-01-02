"""Offline Board Directory API tests. All identities and HTTP responses are synthetic."""

from contextlib import redirect_stderr, redirect_stdout
import io
import json
import unittest
from unittest.mock import Mock, patch
from urllib.parse import parse_qs, urlsplit

from scripts import matrix_board as board, matrix_directory as directory


PIN = "board123"
TOKEN = "synthetic-only"
USER = {"type": "USER", "id": "100001", "email": "Example@PsychedelicKC.org", "status": "ACTIVE"}


def response(page, *, status=200, length=None):
    raw = page if isinstance(page, bytes) else json.dumps(page).encode()
    reply = Mock(status=status)
    reply.read.return_value = raw
    reply.getheader.return_value = str(len(raw) if length is None else length)
    return reply


class DirectoryTests(unittest.TestCase):
    def setUp(self):
        self.connect = self.enterContext(patch.object(directory, "HTTPSConnection"))
        self.connection = self.connect.return_value
        self.enterContext(patch.object(directory.time, "time", return_value=1000))

    def fetch(self, *pages):
        self.connection.getresponse.side_effect = pages
        return directory.fetch_board(PIN, bearer=TOKEN)

    def test_only_direct_members_on_the_pinned_endpoint(self):
        token = "opaque+/=&parameter"
        roster = self.fetch(
            response({"members": [USER, {"type": "GROUP", "id": "nested"},
                                  {"type": "CUSTOMER", "id": "all"}], "nextPageToken": token}),
            response({"members": [dict(USER, id="2", email="person@heartlandta.org"),
                                  dict(USER, id="3", email="person@safejourneysanctum.org")]}))
        self.assertEqual((roster.group_id, roster.email, roster.fetched_at, roster.complete),
                         (PIN, board.GROUP, 1000, True))
        self.assertEqual([m.subject for m in roster.members], ["100001", "2", "3"])
        self.assertEqual(roster.members[0].email, "example@psychedelickc.org")
        self.assertTrue(all(m.kind == "USER" and m.direct and m.internal and not m.suspended
                            for m in roster.members))
        self.connect.assert_called_once_with("admin.googleapis.com", timeout=10)
        self.assertEqual(self.connection.request.call_count, 2)
        for i, request in enumerate(self.connection.request.call_args_list):
            method, target = request.args
            url = urlsplit(target)
            self.assertEqual(method, "GET")
            self.assertFalse(url.scheme or url.netloc)
            self.assertEqual(url.path, f"/admin/directory/v1/groups/{PIN}/members")
            expected = {"includeDerivedMembership": ["false"], "maxResults": ["200"],
                        "fields": ["nextPageToken,members(id,email,type,status)"]}
            if i:
                expected["pageToken"] = [token]
            self.assertEqual(parse_qs(url.query), expected)
            self.assertEqual(request.kwargs["headers"], {"Authorization": "Bearer " + TOKEN})
        self.connection.close.assert_called_once()

    def test_no_external_or_inactive_grants(self):
        external = [dict(USER, id=str(index), email="person@" + domain) for index, domain in enumerate(
            ("gmail.com", "example.org", "sub.heartlandta.org", "psychedelickc.org.evil"))]
        self.assertEqual(self.fetch(response({"members": external})).members, ())
        for status in ("SUSPENDED", "INACTIVE", "ARCHIVED", "UNKNOWN"):
            with self.subTest(status=status):
                roster = self.fetch(response({"members": [dict(USER, status=status)]}))
                member, = roster.members
                self.assertEqual((member.status, member.suspended), (status, status == "SUSPENDED"))
                binding = board.Binding(subject=member.subject, hosted_domain="psychedelickc.org",
                                        email=member.email, mxid="@example:heartlandta.org",
                                        verified=True, email_verified=True)
                outcome = board.plan(pinned_group_id=PIN, roster=roster, bindings=(binding,),
                                     admins=set(), managed=set(), protected=set(), now=1001, max_age=60)
                self.assertFalse(outcome.grant)

    def test_incomplete_or_ambiguous_results_are_not_empty_rosters(self):
        self.assertEqual(self.fetch(response({"members": []})).members, ())
        first = response({"members": [USER], "nextPageToken": "p2"})
        for page in [
            {}, [], {"members": None}, {"members": [None]}, {"members": [], "nextPageToken": ""},
            {"members": [], "nextPageToken": "p2"}, {"members": [], "nextPageToken": 3},
            {"members": [{"type": "USER", "id": "2"}]}, {"members": [dict(USER, email="other@example.org")]},
            {"members": [dict(USER, id="2")]}, {"members": [dict(USER, id="2", status=None)]},
            {"members": [dict(USER, id="2", email="fake@other@heartlandta.org")]},
            {"members": [dict(USER, id="2", type="INVALID")]}, {"members": [], "error": {}},
            b'{"members":[],"members":[]}', b'{"members":[',
        ]:
            with self.subTest(page=page), self.assertRaises(directory.DirectoryError):
                self.fetch(first, response(page))
        with patch.object(directory, "MAX_PAGES", 1), self.assertRaises(directory.DirectoryError):
            self.fetch(first)
        with self.assertRaises(directory.DirectoryError):
            self.fetch(first, response({"members": []}, length=100))
        with self.assertRaises(directory.DirectoryError):
            self.fetch(first, response(b" " * directory.MAX_BYTES + b'{"members":[]}'))

    def test_failures_do_not_redirect_log_or_return_partial_pages(self):
        for error in [response({}, status=302), response({}, status=403), response({}, status=206),
                      response({}, status=429), TimeoutError(TOKEN)]:
            self.connection.reset_mock()
            logs = io.StringIO()
            with redirect_stdout(logs), redirect_stderr(logs), self.assertRaises(directory.DirectoryError) as caught:
                self.fetch(response({"members": [USER], "nextPageToken": "next"}), error)
            self.assertEqual(self.connection.request.call_count, 2)
            self.assertEqual(logs.getvalue(), "")
            self.assertNotIn(TOKEN, str(caught.exception))

    def test_bad_pin_or_header_is_rejected_before_connection(self):
        for pin, bearer in [(board.GROUP, TOKEN), ("../users", TOKEN), ("", TOKEN), (PIN, ""),
                            (PIN, "invalid\r\nheader"), (PIN, None)]:
            with self.assertRaises(directory.DirectoryError):
                directory.fetch_board(pin, bearer=bearer)
        self.connect.assert_not_called()
