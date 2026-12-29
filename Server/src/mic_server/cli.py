"""Command line: run the service, pair a phone, list and revoke devices."""

import argparse
import sys
from urllib.parse import urlencode
from uuid import UUID

import segno
import uvicorn

from .app import create_app
from .config import Settings
from .database import Database
from .identity import Identity
from .library import Library
from .storage import Storage


def pairing_link(settings: Settings, identity: Identity, code: str) -> str:
    query = {"host": settings.public_host, "port": settings.port, "pin": identity.fingerprint, "code": code}
    return f"mic-pair://v1?{urlencode(query)}"


def main() -> None:
    parser = argparse.ArgumentParser(prog="mic-server")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("serve", help="run the service")
    commands.add_parser("pair", help="show a single-use QR to pair a phone")
    commands.add_parser("devices", help="list paired devices")
    commands.add_parser("revoke", help="stop accepting a device").add_argument("device", type=UUID)
    arguments = parser.parse_args()

    settings = Settings()
    identity = Identity(settings.data_dir / "identity", settings.public_host)
    database = Database(settings.data_dir / "mic.sqlite3")
    storage = Storage(settings.data_dir, database, identity, settings.min_free_bytes)

    match arguments.command:
        case "serve":
            uvicorn.run(
                create_app(settings, storage, Library(database, identity)),
                host=settings.bind_host,
                port=settings.port,
                ssl_certfile=str(identity.certificate_path),
                ssl_keyfile=str(identity.private_key_path),
                server_header=False,
                access_log=False,
            )
        case "pair":
            link = pairing_link(settings, identity, storage.create_pairing(settings.pairing_minutes))
            segno.make(link, error="m").terminal(compact=True)
            print(f"Scan it with the iPhone camera. Valid for {settings.pairing_minutes} minutes, once.")
        case "devices":
            for device_id, name, created_at, revoked_at in storage.devices():
                print(device_id, name, created_at[:16], "revoked" if revoked_at else "active", sep="  ")
        case "revoke":
            if not storage.revoke(arguments.device):
                sys.exit("No active device has that identifier.")
            print("Revoked.")
