import base64
import json
from dataclasses import dataclass
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from mic_server.app import create_app
from mic_server.config import Settings
from mic_server.database import Database
from mic_server.identity import Identity
from mic_server.library import Library
from mic_server.storage import Storage

FIXTURES = Path(__file__).parent / "fixtures"


@dataclass
class Tone:
    """A three-second tone written by the iPhone code (see StorageTests.swift)."""

    data: bytes
    id: str
    key: bytes
    packets: int

    @property
    def headers(self) -> dict[str, str]:
        return {"X-Segment-Key": base64.b64encode(self.key).decode()}


@dataclass
class Service:
    client: TestClient
    storage: Storage
    library: Library
    folder: Path

    def pair(self) -> dict[str, str]:
        code = self.storage.create_pairing(5)
        answer = self.client.post("/v1/pair", json={"code": code, "device_name": "iPhone"})
        assert answer.status_code == 200
        return {"Authorization": f"Bearer {answer.json()['token']}"}


@pytest.fixture
def tone() -> Tone:
    facts = json.loads((FIXTURES / "tone.json").read_text())
    data = (FIXTURES / "tone.micseg").read_bytes()
    return Tone(data, facts["id"].lower(), base64.b64decode(facts["key"]), int(facts["packets"]))


@pytest.fixture
def service(tmp_path: Path) -> Service:
    folder = tmp_path / "data"
    settings = Settings(data_dir=folder, max_segment_bytes=100_000)
    identity, database = Identity(folder / "identity", "127.0.0.1"), Database(folder / "mic.sqlite3")
    storage = Storage(folder, database, identity)
    library = Library(storage, identity)
    return Service(TestClient(create_app(settings, storage, library)), storage, library, folder)
