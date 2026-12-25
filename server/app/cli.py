"""Admin CLI.  `sshsync enroll-code`  or  `python -m app.cli enroll-code`.

`suggest-host`, `suggested-hosts` and `withdraw-host` keep the list of hosts
waiting to be added in the app; see suggestions.py.
"""

from __future__ import annotations

import argparse
import sys
import uuid

from .config import Settings
from .db import Database, SuggestedHost
from .main import print_enrollment_code
from .security import create_enrollment_code
from .suggestions import SuggestionError, add_suggestion, address, remove_suggestion, waiting


def _enroll_code(db: Database, settings: Settings, _: argparse.Namespace) -> int:
    with db.tx() as s:
        code, _expires = create_enrollment_code(s, settings.code_ttl_seconds)
    print_enrollment_code(code, settings.code_ttl_seconds, "New enrollment code.")
    return 0


def _login(row: SuggestedHost) -> str:
    return f'  login "{row.login}"' if row.login else ""


def _suggest_host(db: Database, _: Settings, args: argparse.Namespace) -> int:
    with db.tx() as s:
        row, added = add_suggestion(s, args.name, args.address, args.port, args.user, args.login)
    state = "Waiting in the app" if added else "Already waiting"
    print(f"{state}: {row.name}  {address(row)}{_login(row)}  id={row.id}")
    return 0


def _suggested_hosts(db: Database, _: Settings, args: argparse.Namespace) -> int:
    with db.tx() as s:
        rows = waiting(s)
    for row in rows:
        print(f"{row.id}  {address(row)}  {row.name}{_login(row)}")
    if not rows:
        print("No hosts are waiting.")
    return 0


def _withdraw_host(db: Database, _: Settings, args: argparse.Namespace) -> int:
    with db.tx() as s:
        removed = remove_suggestion(s, str(args.id))
    print("Withdrawn." if removed else "Not on the list (already added, dismissed or withdrawn).")
    return 0 if removed else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="sshsync", description="sshsync server admin")
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("enroll-code", help="create and print a one-time enrollment code")
    p.set_defaults(run=_enroll_code)
    p = sub.add_parser(
        "suggest-host",
        help="suggest a host; it waits in the app until the owner adds or dismisses it",
        description="Never put a password or key here: the list is not encrypted.",
    )
    p.add_argument("--name", required=True, help="what to call it, such as NAS")
    p.add_argument("--address", required=True, help="host name or IP address")
    p.add_argument("--port", type=int, default=22)
    p.add_argument("--user", default="", help="username, if known")
    p.add_argument(
        "--login",
        default="",
        help="name of a login saved in the app (never a password); the app picks it if it has exactly one by that name",
    )
    p.set_defaults(run=_suggest_host)
    p = sub.add_parser("suggested-hosts", help="list the hosts still waiting")
    p.set_defaults(run=_suggested_hosts)
    p = sub.add_parser("withdraw-host", help="take a suggested host off the list")
    p.add_argument("id", type=uuid.UUID)
    p.set_defaults(run=_withdraw_host)
    args = parser.parse_args(argv)

    settings = Settings.from_env()
    db = Database(settings.db_path)
    try:
        return args.run(db, settings, args)
    except SuggestionError as e:
        print(f"Not added: {e}", file=sys.stderr)
        return 2
    finally:
        db.close()


if __name__ == "__main__":
    raise SystemExit(main())
