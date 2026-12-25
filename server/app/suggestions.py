"""Suggested hosts: a waiting list the owner goes through in the app.

Someone with access to this machine (the owner's assistant, say) puts a host's
name, address and username on the list with the CLI. The app shows it, and
only the owner's tap there puts it in the vault, which the app does itself. So
whoever suggests hosts needs no device token and no sync key, and nothing gets
into the vault from here alone.

There is deliberately no HTTP call that adds a suggestion.
"""

from __future__ import annotations

import ipaddress
import re
import unicodedata
import uuid

from sqlalchemy import delete, func, select
from sqlalchemy.orm import Session

from .db import SuggestedHost
from .security import now_ms

MAX_WAITING = 50
MAX_NAME = 64

# ASCII only: a look-alike letter in an address would be easy to miss.
# The app checks the same things again (core: src/sync/suggestions.dart).
_HOST = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9._-]{0,251}[A-Za-z0-9])?")
_USER = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._+$\\-]{0,63}")


class SuggestionError(ValueError):
    """The message says what is wrong and is fit to show."""


def _clean_name(name: str, what: str = "name") -> str:
    name = name.strip()
    if not 1 <= len(name) <= MAX_NAME:
        raise SuggestionError(f"the {what} must have 1 to {MAX_NAME} characters")
    if any(unicodedata.category(c)[0] == "C" or c in "\u2028\u2029" for c in name):
        raise SuggestionError(f"the {what} has control or invisible characters")
    return name


def _clean_host(hostname: str) -> str:
    hostname = hostname.strip()
    if _HOST.fullmatch(hostname):
        return hostname
    try:
        if "%" in hostname:
            raise ValueError
        return str(ipaddress.IPv6Address(hostname.removeprefix("[").removesuffix("]")))
    except ValueError:
        raise SuggestionError(
            "the address must be a host name or an IP address by itself (port and username go separately)"
        ) from None


def add_suggestion(
    s: Session, name: str, hostname: str, port: int = 22, username: str = "", login: str = ""
) -> tuple[SuggestedHost, bool]:
    """Puts a host on the list. False if the same address and username is
    already waiting; that one is returned unchanged.

    [login] is the name of one of the owner's saved logins. This server can't
    tell whether it exists, and the app doesn't say."""
    name = _clean_name(name)
    hostname = _clean_host(hostname)
    username = username.strip()
    if username and not _USER.fullmatch(username):
        raise SuggestionError("the username has characters that are not allowed")
    login = _clean_name(login, "login name") if login.strip() else ""
    if not 1 <= port <= 65535:
        raise SuggestionError("the port must be from 1 to 65535")
    same = s.scalar(
        select(SuggestedHost).where(
            func.lower(SuggestedHost.hostname) == hostname.lower(),
            SuggestedHost.port == port,
            SuggestedHost.username == username,
        )
    )
    if same is not None:
        return same, False
    if s.scalar(select(func.count()).select_from(SuggestedHost)) >= MAX_WAITING:
        raise SuggestionError(f"{MAX_WAITING} hosts are waiting already; add or dismiss some first")
    row = SuggestedHost(
        id=str(uuid.uuid4()),
        name=name,
        hostname=hostname,
        port=port,
        username=username,
        login=login,
        created_at=now_ms(),
    )
    s.add(row)
    return row, True


def waiting(s: Session) -> list[SuggestedHost]:
    return list(s.scalars(select(SuggestedHost).order_by(SuggestedHost.created_at, SuggestedHost.id)))


def remove_suggestion(s: Session, suggestion_id: str) -> bool:
    """True if it was still waiting."""
    return s.execute(delete(SuggestedHost).where(SuggestedHost.id == suggestion_id)).rowcount > 0


def address(h: SuggestedHost) -> str:
    host = f"[{h.hostname}]" if ":" in h.hostname else h.hostname
    return f"{h.username + '@' if h.username else ''}{host}:{h.port}"
