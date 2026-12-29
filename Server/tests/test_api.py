import sqlite3
import stat
from uuid import UUID, uuid4

import pytest
from conftest import Service, Tone

from mic_server.errors import StorageFull


def test_uploads_once_and_keeps_it_readable(service: Service, tone: Tone) -> None:
    device = service.pair()
    url = f"/v1/segments/{tone.id}"
    other = str(uuid4())
    ask = {"ids": [tone.id, other]}
    assert service.client.post("/v1/segments/missing", json=ask, headers=device).json()["missing"] == [
        tone.id,
        other,
    ]
    first = service.client.put(url, content=tone.data, headers=device | tone.headers)
    again = service.client.put(url, content=tone.data, headers=device | tone.headers)
    assert (first.status_code, first.json()["status"]) == (201, "stored")
    assert (again.status_code, again.json()["status"]) == (200, "already_stored")
    assert service.client.post("/v1/segments/missing", json=ask, headers=device).json()["missing"] == [other]
    files = [path for path in service.folder.rglob("*") if path.is_file() and "segments" in path.parts]
    assert len(files) == 1
    assert len(service.storage.read_segment(UUID(tone.id)).packets) == tone.packets


def test_nothing_on_disk_reveals_the_key_or_is_public(service: Service, tone: Tone) -> None:
    device = service.pair()
    service.client.put(f"/v1/segments/{tone.id}", content=tone.data, headers=device | tone.headers)
    token = device["Authorization"].split()[1].encode()
    for path in service.folder.rglob("*"):
        mode = stat.S_IMODE(path.stat().st_mode)
        if path.is_file():
            content = path.read_bytes()
            assert tone.key not in content
            assert token not in content
        if path.suffix in {".micseg", ".key"} or path.name in {"private-key.pem", "mic.sqlite3"}:
            assert mode == 0o600, path


@pytest.mark.parametrize("header", [{}, {"Authorization": "Bearer nope"}, {"Authorization": "Basic abc"}])
def test_every_route_needs_a_paired_device(service: Service, tone: Tone, header: dict[str, str]) -> None:
    put = service.client.put(f"/v1/segments/{tone.id}", content=tone.data, headers=header | tone.headers)
    ask = service.client.post("/v1/segments/missing", json={"ids": []}, headers=header)
    assert (put.status_code, ask.status_code) == (401, 401)
    assert service.client.get("/docs").status_code == 404


def test_a_revoked_device_is_rejected(service: Service) -> None:
    device = service.pair()
    device_id = service.storage.devices()[0][0]
    assert service.storage.revoke(UUID(device_id))
    assert service.client.post("/v1/segments/missing", json={"ids": []}, headers=device).status_code == 401


def test_a_phone_paired_again_keeps_working(service: Service, tone: Tone) -> None:
    before, after = service.pair(), service.pair()
    url = f"/v1/segments/{tone.id}"
    service.client.put(url, content=tone.data, headers=before | tone.headers)
    ask = service.client.post("/v1/segments/missing", json={"ids": [tone.id]}, headers=after)
    assert ask.json()["missing"] == []
    again = service.client.put(url, content=tone.data, headers=after | tone.headers)
    assert (again.status_code, again.json()["status"]) == (200, "already_stored")


def test_a_cut_recording_is_completed_but_never_shortened(service: Service, tone: Tone) -> None:
    device = service.pair()
    url = f"/v1/segments/{tone.id}"
    ask = {"ids": [tone.id]}
    cut = tone.data[:-10]
    assert service.client.put(url, content=cut, headers=device | tone.headers).status_code == 201
    assert service.client.post("/v1/segments/missing", json=ask, headers=device).json()["missing"] == [
        tone.id
    ]
    assert service.client.put(url, content=tone.data, headers=device | tone.headers).status_code == 201
    assert service.client.post("/v1/segments/missing", json=ask, headers=device).json()["missing"] == []
    assert service.client.put(url, content=cut, headers=device | tone.headers).status_code == 409
    assert service.storage.read_segment(UUID(tone.id)).is_complete


def test_pairing_codes_work_once_and_expire(service: Service) -> None:
    code = service.storage.create_pairing(5)
    body = {"code": code, "device_name": "iPhone"}
    assert service.client.post("/v1/pair", json=body).status_code == 200
    assert service.client.post("/v1/pair", json=body).status_code == 403
    expired = {"code": service.storage.create_pairing(-1), "device_name": "iPhone"}
    assert service.client.post("/v1/pair", json=expired).status_code == 403
    old = service.storage.create_pairing(5)
    service.storage.create_pairing(5)
    assert service.client.post("/v1/pair", json={"code": old, "device_name": "iPhone"}).status_code == 403


def test_pairing_attempts_are_limited(service: Service) -> None:
    body = {"code": "x" * 43, "device_name": "iPhone"}
    answers = [service.client.post("/v1/pair", json=body).status_code for _ in range(12)]
    assert answers == [403] * 10 + [429] * 2


def test_rejects_bad_uploads(service: Service, tone: Tone) -> None:
    device = service.pair()
    url = f"/v1/segments/{tone.id}"
    put = service.client.put
    assert put(f"/v1/segments/{uuid4()}", content=tone.data, headers=device | tone.headers).status_code == 422
    assert put(url, content=b"not audio", headers=device | tone.headers).status_code == 422
    assert put(url, content=tone.data, headers=device | {"X-Segment-Key": "AAAA"}).status_code == 422
    assert put(url, content=tone.data, headers=device | {"X-Segment-Key": "***"}).status_code == 422
    assert put(url, content=bytes(100_001), headers=device | tone.headers).status_code == 413
    assert put(
        "/v1/segments/..%2F..%2Fetc", content=tone.data, headers=device | tone.headers
    ).status_code in {404, 422}
    assert not (service.folder / "segments").exists()


def test_refuses_when_the_disk_is_nearly_full(service: Service, tone: Tone) -> None:
    device = service.pair()
    service.storage._min_free_bytes = 1 << 60
    answer = service.client.put(f"/v1/segments/{tone.id}", content=tone.data, headers=device | tone.headers)
    assert answer.status_code == StorageFull.status
    with sqlite3.connect(service.folder / "mic.sqlite3") as db:
        assert db.execute("SELECT count(*) FROM segments").fetchone() == (0,)
