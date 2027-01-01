"""Command line: run the service, pair a phone, list and revoke devices."""

import argparse
import fcntl
import logging
import signal
import subprocess
import sys
from datetime import datetime, timedelta
from urllib.parse import urlencode
from uuid import UUID
from zoneinfo import ZoneInfo

import segno
import uvicorn

from .app import create_app
from .card import turn
from .config import Settings
from .database import Database
from .days import Calendar
from .folders import DayFolders
from .identity import Identity
from .library import Library
from .reader import LocalModel
from .storage import Storage
from .work import Worker


def pairing_link(settings: Settings, identity: Identity, code: str) -> str:
    port = settings.public_port or settings.port
    query = {"host": settings.public_host, "port": port, "pin": identity.fingerprint, "code": code}
    return f"mic-pair://v1?{urlencode(query)}"


def transcribe(settings: Settings, storage: Storage, library: Library) -> None:
    """In its own process, so that the card is completely free when it ends, whatever happens."""
    from .processing import Processor
    from .speech import CardRecognizer, WholeSegment

    with CardRecognizer(settings.models_dir) as recognizer:
        stored = Processor(storage, library, WholeSegment(), recognizer).run()
    logging.getLogger(__name__).info("Conversations stored: %d", stored)


def local_model(settings: Settings) -> LocalModel:
    return LocalModel(
        settings.model_unit,
        settings.model_url,
        settings.model_key_file,
        settings.model_start,
        settings.model_stop,
        settings.card_locks,
        settings.card_most_in_use,
        settings.data_dir / "model-is-ours",
    )


def worker(settings: Settings, storage: Storage, library: Library) -> Worker:
    every_lock = [*settings.card_locks, *([settings.model_lock] if settings.model_lock else [])]

    def transcribe_in_its_turn() -> None:
        # Far more than a whole week needs. A card that stopped answering must not keep the turn.
        command = [sys.executable, "-m", "mic_server.cli", "transcribe"]
        with turn(every_lock, settings.card_most_in_use):
            subprocess.run(command, check=True, timeout=7200)  # noqa: S603

    return Worker(
        storage,
        library,
        DayFolders(settings.days_dir),
        Calendar(ZoneInfo(storage.timezone() or settings.home_zone), settings.day_starts_at),
        settings.reading_hour,
        transcribe_in_its_turn,
        (lambda: local_model(settings)) if settings.model_unit else None,
    )


def main() -> None:
    parser = argparse.ArgumentParser(prog="mic-server")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("serve", help="run the service")
    commands.add_parser("work", help="transcribe what arrived and, once a day, read it")
    commands.add_parser("release", help="turn off the language model if a run that was killed left it on")
    commands.add_parser("retry", help="try again the recordings that failed too many times")
    commands.add_parser("rematch", help="compare every voice again with the ones that have a name")
    commands.add_parser("redo", help="transcribe everything again, keeping the names")
    commands.add_parser("transcribe", help="used by work: the part that needs the graphics card")
    commands.add_parser("pair", help="show a single-use QR to pair a phone")
    commands.add_parser("devices", help="list paired devices")
    commands.add_parser("revoke", help="stop accepting a device").add_argument("device", type=UUID)
    arguments = parser.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s %(message)s")
    # Its lines name every address requested, which tells when there were conversations.
    logging.getLogger("httpx").setLevel(logging.WARNING)
    settings = Settings()
    identity = Identity(settings.data_dir / "identity", settings.public_host)
    database = Database(settings.data_dir / "mic.sqlite3")
    storage = Storage(settings.data_dir, database, identity, settings.min_free_bytes)
    library = Library(storage, identity)

    def rewrite_days(moments: list[datetime]) -> None:
        work = worker(settings, storage, library)
        # The days around it too: it may have been filed in another one before the person changed time zone.
        days = {work.calendar.day_of(moment) for moment in moments}
        work.write_folders({day + timedelta(days=change) for day in days for change in (-1, 0, 1)})

    match arguments.command:
        case "serve":
            uvicorn.run(
                create_app(settings, storage, library, rewrite_days),
                host=settings.bind_host,
                port=settings.port,
                ssl_certfile=str(identity.certificate_path),
                ssl_keyfile=str(identity.private_key_path),
                server_header=False,
                access_log=False,
                # One phone. Anything above this is not it.
                limit_concurrency=40,
                timeout_keep_alive=10,
            )
        case "release":
            if settings.model_unit:
                local_model(settings).release()
        case "rematch":
            print(library.rematch(), "conversations changed.")
            rewrite_days(library.moments())
        case "redo":
            print(library.redo(), "conversations will be transcribed again.")
        case "retry":
            storage.retry_failed()
        case "work":
            # So that being stopped also gives back the card and the model.
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
            with (settings.data_dir / "work.lock").open("w") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    sys.exit("Another run is already working.")
                worker(settings, storage, library).run()
        case "transcribe":
            transcribe(settings, storage, library)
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


if __name__ == "__main__":
    main()
