"""Plan Board-managed Matrix homeserver admin changes without performing them.

Only a trusted adapter may construct these records. It must verify the Google
OIDC login (including issuer, audience, nonce and expiry), the server-side
subject-to-MXID binding, and Directory membership in the expected Workspace.
Never pass raw claims, user-supplied MXIDs or a partial snapshot as input.
"""

from base64 import urlsafe_b64encode
from collections import Counter
from dataclasses import dataclass
import re


GROUP = "board@psychedelickc.org"
DOMAINS = frozenset({"psychedelickc.org", "heartlandta.org", "safejourneysanctum.org"})
RESERVED = frozenset({"lucidity-alerts", "conduit", "conduwuit", "continuwuity", "server", "ooye"})


@dataclass(frozen=True, kw_only=True)
class Member:
    subject: str  # Immutable Directory user ID
    email: str
    kind: str
    status: str
    direct: bool
    internal: bool
    suspended: bool


@dataclass(frozen=True, kw_only=True)
class Roster:
    group_id: str
    email: str
    fetched_at: int
    complete: bool
    members: tuple[Member, ...]


@dataclass(frozen=True, kw_only=True)
class Binding:
    subject: str  # Verified Google sub, never an email address or display name
    hosted_domain: str
    email: str
    mxid: str
    verified: bool  # Proven association of this Google subject with this MXID
    email_verified: bool


@dataclass(frozen=True)
class Plan:
    grant: frozenset[str]
    revoke: frozenset[str]
    managed: frozenset[str]


def _identifier(value):
    return isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9_-]{1,255}", value)


def _human(mxid):
    match = re.fullmatch(r"@([a-z0-9._=+/-]+):heartlandta\.org", mxid)
    return (match and len(mxid) <= 255 and not match[1].startswith("_")
            and match[1] not in RESERVED)


def _matches(member, binding):
    if not (member.kind == "USER" and member.status == "ACTIVE" and member.direct is True
            and member.internal is True and member.suspended is False
            and binding.verified is True and binding.email_verified is True):
        return False
    if not all(isinstance(value, str) and value.isascii()
               for value in (member.email, binding.email, binding.hosted_domain)):
        return False
    address = binding.email.lower()
    return (address == member.email.lower() and re.fullmatch(r"[a-z0-9._%+-]+@[^@]+", address)
            and address.split("@")[1] in DOMAINS and binding.hosted_domain.lower() in DOMAINS)


def _index(records, expected):
    if not isinstance(records, (list, tuple)):
        raise ValueError("Missing identity snapshot")
    result = {}
    for record in records:
        if not isinstance(record, expected) or not _identifier(record.subject) or record.subject in result:
            raise ValueError("Missing or ambiguous Google subject")
        result[record.subject] = record
    return result


def _roster(pinned_group_id, roster, now, max_age):
    if (not _identifier(pinned_group_id) or not isinstance(roster, Roster)
            or roster.group_id != pinned_group_id or roster.email != GROUP
            or roster.complete is not True
            or not all(type(n) is int and n > 0 for n in (now, max_age, roster.fetched_at))
            or not 0 <= now - roster.fetched_at <= max_age):
        raise ValueError("Untrusted, incomplete or stale Board roster")
    return _index(roster.members, Member)


def plan(*, pinned_group_id, roster, bindings, admins, managed, protected, now, max_age):
    """Use Unix seconds and complete snapshots. ValueError means make no changes.

    admins is the current set of admins. managed contains only confirmed grants
    this policy made. protected includes all independent and recovery accounts.
    Plan.managed is the expected set after success. Never record an unconfirmed
    grant, adopt an existing admin, or treat a failed lookup as an empty roster.
    """
    members = _roster(pinned_group_id, roster, now, max_age)
    for snapshot in (admins, managed, protected):
        if not isinstance(snapshot, (set, frozenset)) or not all(isinstance(x, str) for x in snapshot):
            raise ValueError("Expected a set of Matrix IDs")

    identities = _index(bindings, Binding)
    seen = set()
    eligible = set()
    for subject, binding in identities.items():
        mxid = binding.mxid
        if not isinstance(mxid, str) or mxid in seen:
            raise ValueError("Missing or ambiguous Matrix identity")
        seen.add(mxid)
        if subject in members and _human(mxid) and _matches(members[subject], binding):
            eligible.add(mxid)

    eligible -= protected
    owned = {mxid for mxid in (admins & managed) - protected if _human(mxid)}
    grant = frozenset(eligible - admins)
    return Plan(grant, frozenset(owned - eligible), grant | (owned & eligible))


@dataclass(frozen=True)
class Provisioning:
    # (MXID, Dex subject) pairs, never passwords. Do not log either collection.
    create: tuple[tuple[str, str], ...]
    review: frozenset[str]


def dex_subject(user_id):
    """Dex 2.45.1 IDTokenSubject string fields 1 and 2, connector 'google'.

    Only the single-byte protobuf length range is supported. The local
    rehearsal compares this encoding to a real signed token before use.
    """
    if not _identifier(user_id) or len(user_id) >= 128:
        raise ValueError("Unsupported upstream identifier")
    payload = bytes([10, len(user_id)]) + user_id.encode("ascii") + b"\x12\x06google"
    return urlsafe_b64encode(payload).rstrip(b"=").decode("ascii")


def provision(*, pinned_group_id, roster, occupied, links, reserved, now, max_age):
    """Plan new accounts from a complete roster and authoritative Matrix state.

    occupied must include deactivated users. links maps issuer-bound Dex
    subjects to existing local MXIDs, including off-board users. Never
    use a public profile lookup as evidence that an account is available.
    """
    users = _roster(pinned_group_id, roster, now, max_age)
    if (not isinstance(occupied, (set, frozenset)) or not isinstance(reserved, (set, frozenset))
            or not isinstance(links, dict) or not set(links.values()) <= occupied
            or len(links) != len(set(links.values()))):
        raise ValueError("Inconsistent Matrix account snapshot")
    candidates = {}
    review = set()
    for user_id, m in users.items():
        if (m.kind != "USER" or m.direct is not True or m.internal is not True
                or m.status != "ACTIVE" or m.suspended is not False):
            continue
        if not isinstance(m.email, str) or not m.email.isascii():
            raise ValueError("Invalid Workspace identity")
        name, _, domain = m.email.lower().partition("@")
        if domain not in DOMAINS:
            continue
        subject = dex_subject(user_id)
        if subject in links:
            continue  # Keep the verified MXID on email changes.
        mxid = f"@{name}:heartlandta.org"
        if (not re.fullmatch(r"[a-z0-9][a-z0-9._+-]{0,63}", name)
                or not _human(mxid) or mxid in reserved or mxid in occupied):
            review.add(user_id)
            continue
        candidates[user_id] = (mxid, subject)
    counts = Counter(mxid for mxid, _ in candidates.values())
    review.update(uid for uid, (mxid, _) in candidates.items() if counts[mxid] != 1)
    return Provisioning(tuple(sorted(pair for uid, pair in candidates.items() if uid not in review)),
                        frozenset(review))
