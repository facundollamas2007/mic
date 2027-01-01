"""The whole path from received audio to the phone's screen, with invented models."""

from collections.abc import Sequence
from datetime import UTC, datetime, timedelta
from uuid import UUID, uuid4

import pytest
from conftest import Service

from mic_server.attribution import Activity, SpokenWord
from mic_server.errors import InvalidSegment
from mic_server.processing import Clip, Processor, Recognition
from mic_server.segments import Segment
from mic_server.timeline import Interval

DAY = datetime(2026, 12, 29, 12, tzinfo=UTC)
MINE, HERS = (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)


class Models:
    """Speech is where `script` says. Each line is one word per second by one speaker."""

    def __init__(
        self, script: dict[int, list[tuple[str, str]]], voices: dict[str, tuple[float, ...]]
    ) -> None:
        self.script, self.voices = script, voices
        self.clips = 0

    def _minute(self, segment: Segment) -> int:
        return round((segment.started_at - DAY).total_seconds() / 60)

    def detect(self, segment: Segment) -> Sequence[Interval]:
        lines = self.script.get(self._minute(segment), [])
        return [Interval(1, 1 + len(lines))] if lines else []

    def recognize(self, clip: Clip) -> Recognition:
        self.clips += 1
        words, activity = [], []
        for offset, segment in clip.segments:
            for index, (speaker, text) in enumerate(self.script.get(self._minute(segment), [])):
                when = Interval(offset + 1 + index, offset + 2 + index)
                words.append(SpokenWord(text, when))
                activity.append(Activity(speaker, when))
        heard = {item.speaker for item in activity}
        return Recognition(
            words, activity, {name: print_ for name, print_ in self.voices.items() if name in heard}
        )


def receive(service: Service, minutes: Sequence[int], listening_since: int | None = None) -> None:
    """Minutes in a row mean the phone was listening since the first of them, unless told otherwise."""
    service.pair()
    device = UUID(service.storage.devices()[0][0])
    for minute in minutes:
        started = DAY + timedelta(minutes=minute)
        if minute - 1 not in minutes:
            since = started
        heard_since = since if listening_since is None else DAY + timedelta(minutes=listening_since)
        segment = Segment(uuid4(), started, heard_since, 16_000, 320, [b"x"] * 3000, True)
        service.storage.add_segment(device, segment, str(minute).encode(), bytes(32))


@pytest.fixture(autouse=True)
def readable_segments(service: Service, monkeypatch: pytest.MonkeyPatch) -> None:
    """The stored bytes here are not real audio, so reading returns only what the models need."""

    def read(segment_id: UUID) -> Segment:
        item = next(item for item in service.storage.unprocessed() if item.id == segment_id)
        started = datetime.fromtimestamp(item.when.start, UTC)
        return Segment(segment_id, started, started, 16_000, 320, [], True)

    monkeypatch.setattr(service.storage, "read_segment", read)


def titles(service: Service, headers: dict[str, str]) -> list[dict[str, object]]:
    query = {"since": DAY.isoformat(), "until": (DAY + timedelta(days=1)).isoformat()}
    return service.client.get("/v1/conversations", params=query, headers=headers).json()["conversations"]


def test_a_day_becomes_conversations(service: Service) -> None:
    receive(service, [0, 1, 2, 3, *range(10, 13), *range(13, 20)])
    models = Models(
        {0: [("A", "hola"), ("B", "buenas")], 2: [("A", "chau")], 11: [("C", "che")]}, {"A": MINE, "B": HERS}
    )
    headers = service.pair()
    processor = Processor(service.storage, service.library, models, models)
    assert processor.run() == 2
    found = titles(service, headers)
    assert [item["preview"] for item in found] == ["che", "hola buenas chau"]
    first = service.client.get(f"/v1/conversations/{found[1]['id']}", headers=headers).json()
    assert [(turn["speaker"], turn["text"]) for turn in first["turns"]] == [
        ("A", "hola"),
        ("B", "buenas"),
        ("A", "chau"),
    ]
    assert first["turns"][0]["start_ms"] == 0
    assert first["started_at"] == "2026-12-29T12:00:01Z"
    assert first["gaps"] == [], "a silent minute is not lost audio"
    assert first["analysis"] is None
    assert (processor.run(), models.clips, service.storage.unprocessed()) == (0, 2, [])


def test_missing_audio_inside_a_conversation_is_shown(service: Service) -> None:
    receive(service, [0, 1, 3, *range(4, 11)])
    models = Models({1: [("A", "uno")], 3: [("A", "dos")]}, {})
    Processor(service.storage, service.library, models, models).run()
    headers = service.pair()
    [item] = titles(service, headers)
    assert item["has_gaps"]
    detail = service.client.get(f"/v1/conversations/{item['id']}", headers=headers).json()
    assert detail["gaps"] == [{"start_ms": 59_000, "end_ms": 119_000}]


def test_silence_the_phone_skipped_is_not_missing_audio(service: Service) -> None:
    receive(service, [0, 2, 4], listening_since=0)
    models = Models({0: [("A", "uno")], 2: [("A", "dos")], 4: [("A", "tres")]}, {})
    assert Processor(service.storage, service.library, models, models).run(finish=True) == 1
    [item] = titles(service, service.pair())
    assert (item["preview"], item["has_gaps"]) == ("uno dos tres", False)


def test_a_damaged_file_is_shown_as_missing_audio(service: Service, monkeypatch: pytest.MonkeyPatch) -> None:
    receive(service, range(10))
    damaged, read = service.storage.unprocessed()[1].id, service.storage.read_segment

    def fail_one(segment_id: UUID) -> Segment:
        if segment_id == damaged:
            raise InvalidSegment
        return read(segment_id)

    monkeypatch.setattr(service.storage, "read_segment", fail_one)
    models = Models({0: [("A", "uno")], 1: [("A", "perdido")], 2: [("A", "dos")]}, {})
    assert Processor(service.storage, service.library, models, models).run() == 1
    [item] = titles(service, service.pair())
    assert (item["preview"], item["has_gaps"]) == ("uno dos", True)
    assert service.storage.unprocessed() == []


def test_a_conversation_still_going_on_waits(service: Service) -> None:
    receive(service, [0, 1, 2])
    models = Models({0: [("A", "uno")], 2: [("A", "dos")]}, {})
    processor = Processor(service.storage, service.library, models, models)
    assert processor.run() == 0
    assert len(service.storage.unprocessed()) == 3, "nothing is lost while it waits"
    assert processor.run(finish=True) == 1
    assert service.storage.unprocessed() == []


def test_the_last_conversation_closes_when_the_phone_has_nothing_else(service: Service) -> None:
    receive(service, [0])
    models = Models({0: [("A", "buenas noches")]}, {})
    processor = Processor(service.storage, service.library, models, models)
    headers = service.pair()

    def sent_until(minutes: int) -> int:
        body = {"moment": (DAY + timedelta(minutes=minutes)).isoformat()}
        return service.client.put("/v1/sent-until", json=body, headers=headers).status_code

    assert processor.run() == 0
    assert sent_until(2) == 204
    assert processor.run() == 0, "less than two minutes of silence can still be the same conversation"
    assert sent_until(8) == 204
    assert processor.run() == 1
    assert service.client.put("/v1/sent-until", json={"moment": DAY.isoformat()}).status_code == 401


def test_a_failure_leaves_everything_to_be_repeated(service: Service) -> None:
    receive(service, range(10))
    models = Models({0: [("A", "uno")]}, {})
    processor = Processor(service.storage, service.library, models, models)
    working, models.recognize = models.recognize, lambda _: 1 / 0  # type: ignore[method-assign]
    with pytest.raises(ZeroDivisionError):
        processor.run()
    assert len(service.storage.unprocessed()) == 1, "the silent ones are done"
    models.recognize = working  # type: ignore[method-assign]
    assert processor.run() == 1


def test_noise_without_words_separates_conversations(service: Service) -> None:
    receive(service, range(10))
    script = {minute: [("A", "")] for minute in range(10)} | {0: [("A", "uno")], 9: [("A", "dos")]}
    models = Models(script, {})
    working = models.recognize

    def only_words(clip: Clip) -> Recognition:
        heard = working(clip)
        return Recognition([word for word in heard.words if word.text], heard.activity, heard.voices)

    models.recognize = only_words  # type: ignore[method-assign]
    assert Processor(service.storage, service.library, models, models).run(finish=True) == 2
    assert [item["preview"] for item in titles(service, service.pair())] == ["dos", "uno"]


def test_no_conversation_is_endless(service: Service) -> None:
    receive(service, range(150))
    models = Models({minute: [("A", "hola")] for minute in range(150)}, {})
    Processor(service.storage, service.library, models, models).run(finish=True)
    headers = service.pair()
    found = [
        service.client.get(f"/v1/conversations/{t['id']}", headers=headers).json()
        for t in titles(service, headers)
    ]
    assert all(item["seconds"] <= 3600 for item in found)
    assert sum(len(item["turns"]) for item in found) == 150, "nothing is lost at the cuts"


def test_redoing_keeps_who_everybody_is(service: Service) -> None:
    receive(service, [1])
    models = Models({1: [("A", "uno"), ("B", "dos")]}, {"A": MINE, "B": HERS})
    processor = Processor(service.storage, service.library, models, models)
    processor.run(finish=True)
    headers = service.pair()
    first = titles(service, headers)[0]["id"]
    body = {"name": "Usted", "is_owner": True}
    service.client.put(f"/v1/conversations/{first}/speakers/A", json=body, headers=headers)
    for _ in range(4):
        assert service.library.redo() == 1, "as many times as needed"
        assert titles(service, headers) == []
        processor.run(finish=True)
    [item] = titles(service, headers)
    assert [speaker["is_owner"] for speaker in item["speakers"]] == [True, False]  # type: ignore[attr-defined]


def test_naming_a_voice_once_names_it_everywhere(service: Service) -> None:
    receive(service, range(30))
    models = Models(
        {0: [("A", "hola"), ("B", "buenas")], 10: [("X", "otra"), ("Y", "vez")], 20: [("Z", "nadie")]},
        {"A": MINE, "B": HERS, "X": (0.1, 0.9, 0.0), "Y": (0.95, 0.1, 0.0), "Z": (0.0, 0.0, 1.0)},
    )
    Processor(service.storage, service.library, models, models).run()
    headers = service.pair()
    third, second, first = titles(service, headers)

    def name(item: dict[str, object], label: str, **body: object) -> int:
        url = f"/v1/conversations/{item['id']}/speakers/{label}"
        return service.client.put(url, json=body, headers=headers).status_code

    assert name(first, "A", name="Yo", is_owner=True) == 200
    assert name(first, "B", name="Ana") == 200
    third, second, first = titles(service, headers)
    assert [(s["label"], s["name"], s["is_owner"], s["is_confirmed"]) for s in second["speakers"]] == [
        ("X", "Ana", False, False),
        ("Y", "Yo", True, False),
    ]
    assert third["speakers"][0]["name"] is None
    assert name(first, "B", name="Yo", is_owner=True) == 409, "the same person cannot be two voices"
    assert name(first, "Q", name="Ana") == 404
    # A correction wins over the guess and is respected afterwards.
    assert name(second, "X", name="Eva") == 200
    assert titles(service, headers)[1]["speakers"][0]["name"] == "Eva"


def test_conversations_can_be_deleted_and_need_a_device(service: Service) -> None:
    receive(service, range(10))
    models = Models({0: [("A", "secreto")]}, {"A": MINE})
    Processor(service.storage, service.library, models, models).run()
    headers = service.pair()
    [item] = titles(service, headers)
    url = f"/v1/conversations/{item['id']}"
    for method, address in [
        ("GET", url),
        ("DELETE", url),
        ("PUT", f"{url}/speakers/A"),
        ("GET", "/v1/conversations"),
    ]:
        assert service.client.request(method, address, json={"name": "x"}).status_code == 401
    assert service.client.delete(url, headers=headers).status_code == 204
    assert service.client.get(url, headers=headers).status_code == 404
    assert titles(service, headers) == []


def test_deleting_a_conversation_erases_its_audio_and_text(service: Service) -> None:
    receive(service, range(20))
    models = Models({0: [("A", "secretísimo")], 1: [("A", "sigue")], 10: [("A", "otra")]}, {"A": MINE})
    Processor(service.storage, service.library, models, models).run()
    headers = service.pair()
    other, item = titles(service, headers)
    url = f"/v1/conversations/{item['id']}"
    service.client.put(f"{url}/speakers/A", json={"name": "Nombre reservado"}, headers=headers)
    sent = [UUID(path.stem) for path in service.folder.rglob("*.micseg")]
    service.client.put(f"/v1/conversations/{other['id']}/speakers/A", json={"name": "Ana"}, headers=headers)
    assert service.client.delete(url, headers=headers).status_code == 204
    left = {path.stem for path in service.folder.rglob("*.micseg")}
    assert len(left) == 18
    assert service.storage.missing(sent) == [], "the phone must not send it again"
    raw = b"".join(path.read_bytes() for path in service.folder.glob("mic.sqlite3*"))
    assert "secretísimo".encode() not in raw
    assert b"Nombre reservado" not in raw
    assert b"otra" in raw


def test_a_passing_read_error_keeps_the_audio_pending(
    service: Service, monkeypatch: pytest.MonkeyPatch
) -> None:
    receive(service, range(10))
    models = Models({0: [("A", "uno")]}, {})
    read = service.storage.read_segment

    def fail(_: UUID) -> Segment:
        raise PermissionError

    monkeypatch.setattr(service.storage, "read_segment", fail)
    with pytest.raises(PermissionError):
        Processor(service.storage, service.library, models, models).run()
    assert len(service.storage.unprocessed()) == 10
    monkeypatch.setattr(service.storage, "read_segment", read)
    assert Processor(service.storage, service.library, models, models).run() == 1


def test_audio_is_deleted_only_after_processing(service: Service) -> None:
    receive(service, range(10))
    models = Models({0: [("A", "uno")]}, {})
    later = DAY + timedelta(days=8)
    assert service.storage.delete_audio(later) == 0
    Processor(service.storage, service.library, models, models).run()
    ids = [path.stem for path in service.folder.rglob("*.micseg")]
    assert service.storage.delete_audio(later) == 10
    assert list(service.folder.rglob("*.micseg")) == []
    assert service.storage.missing([UUID(item) for item in ids]) == [], "the phone must not send it again"


def erase(service: Service, ids: Sequence[UUID]) -> int:
    body = {"ids": [str(item) for item in ids]}
    return service.client.post("/v1/segments/erase", json=body, headers=service.pair()).status_code


def test_what_was_deleted_on_the_phone_never_becomes_a_conversation(service: Service) -> None:
    receive(service, [1, 10])
    first, second = (item.id for item in service.storage.unprocessed())
    assert erase(service, [first, uuid4()]) == 204
    models = Models({1: [("A", "secret")], 10: [("A", "kept")]}, {})
    Processor(service.storage, service.library, models, models).run(finish=True)
    assert [item["preview"] for item in titles(service, service.pair())] == ["kept"]
    assert service.storage.missing([first, second]) == [], "the phone must not send it again"


def test_erasing_audio_also_removes_the_conversation_made_with_it(service: Service) -> None:
    receive(service, [1, 2])
    first, second = (item.id for item in service.storage.unprocessed())
    models = Models({1: [("A", "secret")], 2: [("A", "kept")]}, {"A": MINE})
    processor = Processor(service.storage, service.library, models, models)
    processor.run(finish=True)
    assert erase(service, [first]) == 204
    assert titles(service, service.pair()) == []
    assert [item.id for item in service.storage.unprocessed()] == [second]
    processor.run(finish=True)
    assert [item["preview"] for item in titles(service, service.pair())] == ["kept"]


def test_deleting_while_the_models_work_wins(service: Service) -> None:
    receive(service, [1])
    [item] = service.storage.unprocessed()

    class Slow(Models):
        def recognize(self, clip: Clip) -> Recognition:
            assert erase(service, [item.id]) == 204
            return super().recognize(clip)

    models = Slow({1: [("A", "secret")]}, {})
    assert Processor(service.storage, service.library, models, models).run(finish=True) == 0
    assert titles(service, service.pair()) == []


def test_erasing_needs_a_device(service: Service) -> None:
    assert service.client.post("/v1/segments/erase", json={"ids": []}).status_code == 401
