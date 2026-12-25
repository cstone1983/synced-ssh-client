import re
import sqlite3
import uuid

import pytest
from conftest import auth, change
from test_enroll_auth import assert_error
from test_sync import pull, push

from app import cli
from app.suggestions import MAX_WAITING


@pytest.fixture
def run(server, monkeypatch):
    """The CLI on the same database as the running server, as `docker exec` does."""
    monkeypatch.setenv("SSHSYNC_DB_PATH", server.db_path)

    def _run(*args):
        server.capsys.readouterr()
        try:
            status = cli.main(list(args))
        except SystemExit as e:  # argparse
            status = e.code
        out = server.capsys.readouterr()
        return status, out.out + out.err

    return _run


def suggest(run, name="NAS", address="10.0.0.5", *more):
    status, out = run("suggest-host", "--name", name, "--address", address, *more)
    assert status == 0, out
    return re.search(r"id=(\S+)", out).group(1)


def listed(server, headers):
    r = server.client.get("/v1/suggested-hosts", headers=headers)
    assert r.status_code == 200, r.text
    return r.json()["hosts"]


def test_suggest_list_and_settle(device, run):
    server, headers, _ = device
    assert listed(server, headers) == []
    assert run("suggested-hosts") == (0, "No hosts are waiting.\n")

    nas = suggest(run, "NAS", "10.0.0.5", "--port", "2222", "--user", "admin")
    web = suggest(run, "Büro 🖥", "web.example.com")
    first, second = listed(server, headers)
    assert first.pop("created_at") > 1_600_000_000_000
    assert first == {"id": nas, "name": "NAS", "hostname": "10.0.0.5", "port": 2222, "username": "admin", "login": ""}
    assert (second["id"], second["name"], second["port"], second["username"]) == (web, "Büro 🖥", 22, "")
    status, out = run("suggested-hosts")
    assert status == 0 and "admin@10.0.0.5:2222" in out and "web.example.com:22" in out

    settle = lambda: server.client.delete(f"/v1/suggested-hosts/{nas}", headers=headers)  # noqa: E731
    assert settle().json() == {"removed": True}
    # A second device, or a repeat after a lost reply: nothing to do, no error.
    assert settle().status_code == 200 and settle().json() == {"removed": False}
    assert [h["id"] for h in listed(server, headers)] == [web]

    assert run("withdraw-host", web)[0] == 0
    assert run("withdraw-host", web)[0] == 1
    assert listed(server, headers) == []


def test_a_login_is_only_a_name(device, run):
    server, headers, _ = device
    suggest(run, "NAS", "10.0.0.5", "--login", " Homelab key ")
    assert listed(server, headers)[0]["login"] == "Homelab key"
    assert 'login "Homelab key"' in run("suggested-hosts")[1]
    # Nothing here says whether a device has a login by that name.
    status, out = run("suggest-host", "--name", "web", "--address", "10.0.0.6", "--login", "no such login")
    assert status == 0, out


def test_needs_a_device_that_is_not_revoked(device, run):
    server, headers, info = device
    sid = suggest(run)
    for h, code in ((None, "unauthorized"), (auth("x" * 43), "unauthorized")):
        assert_error(server.client.get("/v1/suggested-hosts", headers=h), 401, code)
        assert_error(server.client.delete(f"/v1/suggested-hosts/{sid}", headers=h), 401, code)
    other = auth(server.enroll(server.new_code(info["token"]), "phone", "android")["token"])
    assert len(listed(server, other)) == 1
    server.client.delete(f"/v1/devices/{info['device_id']}", headers=other)
    assert_error(server.client.get("/v1/suggested-hosts", headers=headers), 401, "device_revoked")
    assert_error(server.client.delete(f"/v1/suggested-hosts/{sid}", headers=headers), 401, "device_revoked")
    assert len(listed(server, other)) == 1


def test_no_device_can_suggest(device):
    server, headers, _ = device
    body = {"name": "x", "hostname": "evil.example", "port": 22, "username": "root"}
    for method in ("POST", "PUT", "PATCH"):
        r = server.client.request(method, "/v1/suggested-hosts", json=body, headers=headers)
        assert_error(r, 405, "method_not_allowed")
    assert_error(server.client.delete("/v1/suggested-hosts/not-an-id", headers=headers), 422, "invalid_request")


@pytest.mark.parametrize(
    "args",
    [
        ("NAS", "root@10.0.0.5"),
        ("NAS", "10.0.0.5:22"),
        ("NAS", "10.0.0.5 evil.example"),
        ("NAS", "http://10.0.0.5"),
        ("NAS", "-oProxyCommand=x"),
        ("NAS", "еxample.com"),  # Cyrillic e
        ("NAS", "fe80::1%eth0"),
        ("NAS", ""),
        ("NAS", "a" * 254),
        ("", "10.0.0.5"),
        ("n" * 65, "10.0.0.5"),
        ("NAS\u202e", "10.0.0.5"),
        ("NAS\nx", "10.0.0.5"),
        ("NAS", "10.0.0.5", "--port", "0"),
        ("NAS", "10.0.0.5", "--port", "65536"),
        ("NAS", "10.0.0.5", "--port", "ssh"),
        ("NAS", "10.0.0.5", "--user", "root@10.0.0.6"),
        ("NAS", "10.0.0.5", "--user", "a b"),
        ("NAS", "10.0.0.5", "--login", "n" * 65),
        ("NAS", "10.0.0.5", "--login", "key\u200b"),
        ("NAS", "10.0.0.5", "--login", "key\nx"),
    ],
)
def test_refuses_what_could_mislead(run, args):
    name, address, *more = args
    # "=" so a value starting with a dash reaches the check.
    status, _ = run("suggest-host", f"--name={name}", f"--address={address}", *more)
    assert status == 2
    assert run("suggested-hosts")[1] == "No hosts are waiting.\n"


def test_accepts_ordinary_addresses(device, run):
    server, headers, _ = device
    for i, a in enumerate(["nas", "nas_1.lan", "xn--bcher-kva.example", "2001:db8::0:1", "[::1]"]):
        suggest(run, f"h{i}", a, "--user", ["", "root", "DOMAIN\\chris", "a.b-c", "svc$"][i])
    assert [h["hostname"] for h in listed(server, headers)][-2:] == ["2001:db8::1", "::1"]


def test_same_host_waits_once_and_the_list_has_a_limit(device, run):
    server, headers, _ = device
    first = suggest(run, "NAS", "nas.lan", "--user", "admin")
    assert suggest(run, "Other name", "NAS.lan", "--user", "admin") == first
    suggest(run, "NAS as root", "nas.lan", "--user", "root")
    assert [h["name"] for h in listed(server, headers)] == ["NAS", "NAS as root"]
    for i in range(MAX_WAITING - 2):
        suggest(run, f"h{i}", f"10.0.1.{i}")
    status, out = run("suggest-host", "--name", "one more", "--address", "10.0.2.1")
    assert status == 2 and "waiting already" in out
    assert len(listed(server, headers)) == MAX_WAITING


def test_leaves_the_vault_and_its_change_numbers_alone(device, run):
    server, headers, _ = device
    push(server, headers, change(b"record"))
    before = pull(server, headers)
    sid = suggest(run)
    server.client.delete(f"/v1/suggested-hosts/{sid}", headers=headers)
    assert pull(server, headers) == before


def test_a_settled_host_is_gone_from_the_file(device, run):
    server, headers, _ = device
    sid = suggest(run, "needle-name", "needle-host.example", "--user", "needle-user")
    server.client.delete(f"/v1/suggested-hosts/{sid}", headers=headers)
    server.sql("PRAGMA wal_checkpoint(TRUNCATE)")
    with open(server.db_path, "rb") as f:
        assert b"needle" not in f.read()


def test_not_in_the_request_log(device, run):
    server, headers, _ = device
    sid = suggest(run, "needle-name", "needle-host.example", "--user", "needle-user")
    server.capsys.readouterr()
    listed(server, headers)
    server.client.delete(f"/v1/suggested-hosts/{sid}", headers=headers)
    out = server.capsys.readouterr().out
    assert "/v1/suggested-hosts" in out and "needle" not in out


# The tables exactly as servers made them before suggestions existed.
OLD_SCHEMA = """
CREATE TABLE meta (key VARCHAR(32) NOT NULL, value VARCHAR(64) NOT NULL, PRIMARY KEY (key));
CREATE TABLE devices (id VARCHAR(36) NOT NULL, name VARCHAR(64) NOT NULL, platform VARCHAR(16) NOT NULL,
  token_hash VARCHAR(64) NOT NULL, created_at BIGINT NOT NULL, last_seen_at BIGINT NOT NULL, revoked_at BIGINT,
  PRIMARY KEY (id), UNIQUE (token_hash));
CREATE TABLE enrollment_codes (code_hash VARCHAR(64) NOT NULL, created_at BIGINT NOT NULL,
  expires_at BIGINT NOT NULL, used_at BIGINT, PRIMARY KEY (code_hash));
CREATE TABLE records (id VARCHAR(36) NOT NULL, seq BIGINT NOT NULL, deleted BOOLEAN NOT NULL, blob BLOB NOT NULL,
  device_id VARCHAR(36) NOT NULL, updated_at BIGINT NOT NULL, PRIMARY KEY (id));
CREATE UNIQUE INDEX ix_records_seq ON records (seq);
CREATE TABLE keyslot (id INTEGER NOT NULL, version BIGINT NOT NULL, blob BLOB NOT NULL,
  updated_at BIGINT NOT NULL, PRIMARY KEY (id));
"""


def test_an_existing_database_upgrades_in_place_and_back(device, tmp_path):
    """The live server's file: same devices, vault and change numbers after
    the update, and still what an older server expects after going back."""
    server, headers, info = device
    record = change(b"sealed")
    push(server, headers, record)
    server.client.put("/v1/keyslot", json={"base_version": 0, "blob": "a2V5"}, headers=headers)
    tables = ("meta", "devices", "enrollment_codes", "records", "keyslot")
    rows = {t: server.sql(f"SELECT * FROM {t} ORDER BY 1") for t in tables}
    server.stop()

    old = tmp_path / "old.db"
    con = sqlite3.connect(old)
    con.executescript(OLD_SCHEMA)
    for t, content in rows.items():
        for row in content:
            con.execute(f"INSERT INTO {t} VALUES ({','.join('?' * len(row))})", row)
    con.commit()
    schema = con.execute("SELECT name, sql FROM sqlite_master ORDER BY name").fetchall()
    con.close()

    server.db_path = str(old)
    server.start()
    assert server.bootstrap_code is None  # still knows its device
    assert {t: server.sql(f"SELECT * FROM {t} ORDER BY 1") for t in tables} == rows
    assert pull(server, headers)["changes"][0]["id"] == record["id"]
    assert server.client.get("/v1/keyslot", headers=headers).json() == {"version": 1, "blob": "a2V5"}
    assert server.client.get("/v1/status", headers=headers).json()["vault_id"] == info["vault_id"]
    assert listed(server, headers) == []
    after = server.sql("SELECT name, sql FROM sqlite_master ORDER BY name")
    assert [r for r in after if "suggested_hosts" not in r[0]] == schema


def test_withdraw_needs_an_id(run):
    assert run("withdraw-host", "nonsense")[0] == 2
    assert run("withdraw-host", str(uuid.uuid4()))[0] == 1
