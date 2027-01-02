"""Read the direct Board roster with admin.directory.group.member.readonly.

The caller must independently pin the immutable ID of board@psychedelickc.org.
members.list does not attest the group's address or query individual users.
Use only ACTIVE rows for provisioning. An internal address is a domain filter,
never proof of sign-in or ownership of an MXID. Require a verified Google OIDC
binding and the Board policy before considering any admin grant.
"""

from contextlib import closing
from http.client import HTTPException, HTTPSConnection
import json
import re
import time
from urllib.parse import urlencode

from scripts.matrix_board import DOMAINS, GROUP, Member, Roster


ID = re.compile(r"[a-zA-Z0-9_-]{1,255}")
MAX_BYTES = 1_048_576
MAX_PAGES = 100


class DirectoryError(ValueError):
    """Discard the whole observation. Never substitute an empty roster."""


def _unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise DirectoryError("Ambiguous Directory response")
    return obj


def _page(connection, group, bearer, query):
    path = f"/admin/directory/v1/groups/{group}/members?{urlencode(query)}"
    # HTTPSConnection does not follow redirects or consult proxy settings.
    connection.request("GET", path, headers={"Authorization": "Bearer " + bearer})
    response = connection.getresponse()
    if response.status != 200:
        raise DirectoryError("Directory request rejected")
    body = response.read(MAX_BYTES + 1)
    length = response.getheader("Content-Length")
    if len(body) > MAX_BYTES or (length is not None and int(length) != len(body)):
        raise DirectoryError("Incomplete or oversized Directory response")
    page = json.loads(body, object_pairs_hook=_unique)
    if (not isinstance(page, dict) or page.keys() - {"members", "nextPageToken"}
            or not isinstance(page.get("members"), list) or len(page["members"]) > 200):
        raise DirectoryError("Invalid Directory page")
    return page


def _member(row, seen):
    if not isinstance(row, dict) or row.keys() - {"id", "email", "type", "status"}:
        raise DirectoryError("Invalid member record")
    subject = row.get("id")
    if not isinstance(subject, str) or not ID.fullmatch(subject) or subject in seen:
        raise DirectoryError("Invalid or duplicate Directory ID")
    seen.add(subject)
    kind = row.get("type")
    if kind in ("GROUP", "CUSTOMER", "EXTERNAL"):
        return None
    email, status = row.get("email"), row.get("status")
    if (kind != "USER" or not isinstance(email, str) or not email.isascii()
            or not re.fullmatch(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+", email)
            or status not in ("ACTIVE", "SUSPENDED", "INACTIVE", "ARCHIVED", "UNKNOWN")):
        raise DirectoryError("Incomplete or invalid Directory user")
    email = email.lower()
    if email.split("@")[1] not in DOMAINS:
        return None
    if email in seen:
        raise DirectoryError("Ambiguous Directory email")
    seen.add(email)
    return Member(subject=subject, email=email, kind=kind, status=status, direct=True,
                  internal=True, suspended=status == "SUSPENDED")


def fetch_board(pinned_group_id, *, bearer):
    """Return one complete snapshot or raise DirectoryError without logging input."""
    if (not isinstance(pinned_group_id, str) or not ID.fullmatch(pinned_group_id)
            or not isinstance(bearer, str) or not re.fullmatch(r"[a-zA-Z0-9._~+/-]{1,8192}=*", bearer)):
        raise DirectoryError("Invalid Directory configuration")
    started = int(time.time())
    query = {"includeDerivedMembership": "false", "maxResults": 200,
             "fields": "nextPageToken,members(id,email,type,status)"}
    members, seen, tokens = [], set(), set()
    try:
        with closing(HTTPSConnection("admin.googleapis.com", timeout=10)) as connection:
            for _ in range(MAX_PAGES):
                page = _page(connection, pinned_group_id, bearer, query)
                for row in page["members"]:
                    member = _member(row, seen)
                    if member is not None:
                        members.append(member)
                if "nextPageToken" not in page:
                    return Roster(group_id=pinned_group_id, email=GROUP, fetched_at=started,
                                  complete=True, members=tuple(members))
                token = page["nextPageToken"]
                if (not isinstance(token, str) or not re.fullmatch(r"[!-~]{1,4096}", token)
                        or token in tokens):
                    raise DirectoryError("Invalid Directory pagination")
                tokens.add(token)
                query["pageToken"] = token
    except DirectoryError:
        raise
    except (OSError, HTTPException, ValueError, RecursionError):
        raise DirectoryError("Directory request or decoding failed") from None
    raise DirectoryError("Directory pagination limit exceeded")
