"""The computer's side of a day: turns on the card, reading, and the folder of each day. Invented models."""

import fcntl
import json
import os
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from datetime import UTC, date, datetime, timedelta
from pathlib import Path
from uuid import UUID
from zoneinfo import ZoneInfo

import httpx
import pytest
from conftest import Service
from test_processing import HERS, MINE, Models, readable_segments, receive

from mic_server import card, reader
from mic_server.attribution import Activity
from mic_server.card import CardBusy, turn
from mic_server.contract import Analysis, Conversation, Fight, Note, Speaker, Turn, with_names
from mic_server.days import Calendar
from mic_server.folders import DayFolders, _when
from mic_server.processing import ModelsUnavailable, Processor, Recognition
from mic_server.reader import Reader, UnreadableAnswer
from mic_server.stream import Clock, Piece, clean_speech, spread
from mic_server.timeline import Interval
from mic_server.work import Worker

__all__ = ["readable_segments"]
ZONE = ZoneInfo("America/New_York")
CALENDAR = Calendar(ZONE, 5)
# The invented recordings start on 2026-12-29 at 12:00 UTC.
DAY = date(2026, 12, 29)
NEXT_MORNING = datetime(2026, 12, 30, 6, 30, tzinfo=ZONE)


def test_a_late_night_belongs_to_the_day_before() -> None:
    assert CALENDAR.day_of(datetime(2027, 1, 1, 4, 59, tzinfo=ZONE)) == date(2026, 12, 31)
    assert CALENDAR.day_of(datetime(2027, 1, 1, 5, 0, tzinfo=ZONE)) == date(2027, 1, 1)
    start, end = CALENDAR.bounds(date(2027, 1, 1))
    assert (start.astimezone(ZONE).hour, end - start) == (5, timedelta(days=1))


def test_times_come_back_from_the_stream_without_silences() -> None:
    clock = Clock([Piece(0, 0, 60), Piece(60, 100, 60)])
    assert (clock.at(10), clock.at(60), clock.at(70)) == (10, 100, 110)
    assert clock.parts(50, 70) == [Interval(50, 60), Interval(100, 110)]
    assert [(w.text, w.when, w.is_approximate) for w in spread("ya  fue", 4, 6)] == [
        ("ya", Interval(4, 5), True),
        ("fue", Interval(5, 6), True),
    ]


def test_voices_are_learned_where_nobody_else_talks() -> None:
    found = clean_speech(
        [Activity("A", Interval(0, 10)), Activity("B", Interval(4, 6)), Activity("C", Interval(20, 21))]
    )
    assert found == {"A": [Interval(0.1, 3.9), Interval(6.1, 9.9)]}


class TestTurns:
    def test_takes_every_lock_and_gives_them_back(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        monkeypatch.setattr(card, "memory_in_use", lambda: 9)
        locks = [tmp_path / "one", tmp_path / "two", tmp_path / "missing" / "disk"]
        for path in locks[:2]:
            path.touch()
        with turn(locks, 600), pytest.raises(CardBusy), turn([locks[1]], 600):
            pass
        with turn(locks, 600):
            pass

    def test_waits_if_one_is_taken_without_keeping_the_others(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        monkeypatch.setattr(card, "memory_in_use", lambda: 9)
        locks = [tmp_path / "one", tmp_path / "two"]
        for path in locks:
            path.touch()
        with locks[1].open() as theirs:
            fcntl.flock(theirs, fcntl.LOCK_EX)
            with pytest.raises(CardBusy), turn(locks, 600):
                pass
            with turn([locks[0]], 600):
                pass

    def test_respects_who_uses_the_card_without_a_lock(self, monkeypatch: pytest.MonkeyPatch) -> None:
        monkeypatch.setattr(card, "memory_in_use", lambda: 5000)
        with pytest.raises(CardBusy), turn([], 600):
            pass


def talk(text: str = "hay que pagar la luz") -> Conversation:
    now = datetime(2026, 12, 29, 15, tzinfo=UTC)
    return Conversation(
        id="6f0e0a52-6f0b-4f0e-9d0c-2b8c1f1f7a11",
        started_at=now,
        updated_at=now,
        seconds=60,
        speakers=[Speaker(label="A", name="Yo", is_owner=True), Speaker(label="B", name="Ana")],
        turns=[
            Turn(id=0, speaker="A", start_ms=0, end_ms=10, text=text),
            Turn(id=1, speaker="B", start_ms=20, end_ms=30, text="dale", is_uncertain=True),
        ],
        gaps=[],
    )


class TestReader:
    def reader(
        self, answers: list[str], check: Callable[[], None] = lambda: None
    ) -> tuple[Reader, list[dict]]:  # type: ignore[type-arg]
        asked = []

        def respond(request: httpx.Request) -> httpx.Response:
            asked.append(json.loads(request.content))
            return httpx.Response(200, json={"choices": [{"message": {"content": answers[len(asked) - 1]}}]})

        result = Reader("http://model", "key", check)
        result._http = httpx.Client(base_url="http://model", transport=httpx.MockTransport(respond))
        return result, asked

    def test_keeps_only_what_cites_a_real_turn(self) -> None:
        note = {
            "text": "P1 debe pagar la luz a P2, no a P9",
            "person": "P1",
            "when": "2026-12-30",
            "turns": [0, 99],
        }
        answer = {"title": "Cuentas", "tasks": [note], "facts": [{"text": "Inventado", "turns": [50]}]}
        answer["fights"] = [
            {
                "intensity": "leve",
                "trigger": "La luz",
                "positions": {"P1": "No", "P2": "Sí, P1"},
                "key_points": [],
                "outcome": "",
                "analysis": "",
                "turns": [1],
            }
        ]
        model, asked = self.reader([f"```json\n{json.dumps(answer)}\n```"])
        found = model.read(talk(), ZONE)
        assert [(item.text, item.turns) for item in found.tasks] == [
            ("{A} debe pagar la luz a {B}, no a P9", [0])
        ]
        assert found.tasks[0].person == "A"
        assert found.fights[0].positions == {"A": "No", "B": "Sí, {A}"}
        assert found.facts == []
        text = asked[0]["messages"][1]["content"]
        assert asked[0]["reasoning_budget_tokens"] > 0
        assert "P1 es el dueño del teléfono; P2 es Ana" in text
        assert "[1] P2 (?): dale" in text
        assert "martes 2026-12-29 10:00" in text, "the hour of the person, not UTC"

    def test_asks_twice_and_then_gives_up(self) -> None:
        model, asked = self.reader(["no", '{"title": "Bien"}'])
        assert model.read(talk(), ZONE).title == "Bien"
        model, asked = self.reader(["no", "tampoco"])
        with pytest.raises(UnreadableAnswer):
            model.read(talk(), ZONE)
        assert len(asked) == 2

    def test_stops_before_asking_if_someone_needs_the_model(self) -> None:
        def busy() -> None:
            raise CardBusy

        model, asked = self.reader([], busy)
        with pytest.raises(CardBusy):
            model.read(talk(), ZONE)
        assert asked == []


class TestBorrowing:
    """`nano` is the state of a pretended model of the computer."""

    @pytest.fixture
    def nano(self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, int]:
        state = {"on": 0, "requests": 0, "in_flight": 0, "last_request_at": 0, "starts": 0, "stops": 0}
        (tmp_path / "key").write_text('export ANTHROPIC_AUTH_TOKEN="secret"\n')
        monkeypatch.setattr(card, "memory_in_use", lambda: 9)
        monkeypatch.setattr(reader, "_is_running", lambda _: bool(state["on"]))
        monkeypatch.setattr(Reader, "status", lambda _: dict(state))

        def run(command: list[Path], **_: object) -> object:
            is_start = command[0].name == "start"
            state["starts" if is_start else "stops"] += 1
            state["on"] = int(is_start)
            return type("Done", (), {"returncode": 0, "stdout": "", "stderr": ""})

        monkeypatch.setattr(reader.subprocess, "run", run)
        return state

    def model(self, tmp_path: Path) -> reader.LocalModel:
        locks = [tmp_path / "lock"]
        locks[0].touch()
        return reader.LocalModel(
            "model",
            "http://model",
            tmp_path / "key",
            tmp_path / "start",
            tmp_path / "stop",
            locks,
            600,
            tmp_path / "marker",
        )

    def test_turns_it_on_and_off(self, tmp_path: Path, nano: dict[str, int]) -> None:
        with self.model(tmp_path):
            assert nano["on"] == 1
            with pytest.raises(CardBusy), turn([tmp_path / "lock"], 600):
                pass
        assert (nano["starts"], nano["stops"], nano["on"]) == (1, 1, 0)

    def test_leaves_it_on_if_someone_started_using_it(self, tmp_path: Path, nano: dict[str, int]) -> None:
        with self.model(tmp_path) as model:
            nano.update(requests=1, last_request_at=int(datetime.now(UTC).timestamp()))
            with pytest.raises(CardBusy):
                model._is_mine_to_use()
        assert nano["stops"] == 0
        assert not (tmp_path / "marker").exists(), "now it is theirs"

    def test_a_run_that_was_killed_does_not_leave_it_on(self, tmp_path: Path, nano: dict[str, int]) -> None:
        now = int(datetime.now(UTC).timestamp())
        (tmp_path / "marker").write_text("3")
        nano.update(on=1, requests=3, in_flight=1, last_request_at=now)
        self.model(tmp_path).release()
        assert (nano["stops"], nano["on"]) == (1, 0), "its only requests were ours, a moment ago"
        (tmp_path / "marker").write_text("3")
        nano.update(on=1, requests=4, in_flight=0)
        self.model(tmp_path).release()
        assert nano["stops"] == 1, "someone asked it something a moment ago"
        nano["on"] = 1
        self.model(tmp_path).release()
        assert nano["stops"] == 1, "without the marker it is not ours"

    def test_turns_it_off_if_it_comes_up_after_its_command_failed(
        self, tmp_path: Path, nano: dict[str, int], monkeypatch: pytest.MonkeyPatch
    ) -> None:
        working = reader.subprocess.run

        def late(command: list[Path], **options: object) -> object:
            done = working(command, **options)
            if command[0].name == "start":
                raise TimeoutError
            return done

        monkeypatch.setattr(reader.subprocess, "run", late)
        with pytest.raises(TimeoutError), self.model(tmp_path):
            pass
        assert nano["on"] == 0

    def test_turns_it_off_even_if_the_work_fails(self, tmp_path: Path, nano: dict[str, int]) -> None:
        with pytest.raises(ZeroDivisionError), self.model(tmp_path):
            _ = 1 / 0
        assert nano["stops"] == 1

    def test_uses_the_one_that_is_on_and_never_turns_it_off(
        self, tmp_path: Path, nano: dict[str, int]
    ) -> None:
        nano["on"] = 1
        with self.model(tmp_path) as model:
            model._is_mine_to_use()
            nano.update(requests=3, last_request_at=int(datetime.now(UTC).timestamp()))
            with pytest.raises(CardBusy):
                model._is_mine_to_use()
        assert (nano["starts"], nano["stops"]) == (0, 0)

    def test_waits_if_it_is_answering_someone(self, tmp_path: Path, nano: dict[str, int]) -> None:
        nano.update(on=1, in_flight=1)
        with pytest.raises(CardBusy), self.model(tmp_path):
            pass
        assert nano["stops"] == 0

    def test_does_not_start_it_if_the_card_is_taken(self, tmp_path: Path, nano: dict[str, int]) -> None:
        model = self.model(tmp_path)
        with turn([tmp_path / "lock"], 600), pytest.raises(CardBusy), model:
            pass
        assert nano["starts"] == 0


class FakeReader:
    def __init__(self) -> None:
        self.read_texts: list[str] = []
        self.busy_after: int | None = None

    def read(self, conversation: Conversation, zone: ZoneInfo) -> Analysis:
        if self.busy_after is not None and len(self.read_texts) >= self.busy_after:
            raise CardBusy
        text = conversation.turns[0].text
        self.read_texts.append(text)
        return Analysis(title=f"Sobre {text}", tasks=[Note(text=f"Hacer {text}", person="A", turns=[0])])

    def overview(self, conversations: list[Conversation], zone: ZoneInfo) -> str:
        return "Día: " + ", ".join(item.analysis.title for item in conversations if item.analysis)


class Home:
    """Everything together, with a script of what is said in each minute."""

    def __init__(self, service: Service, folder: Path) -> None:
        self.service, self.folder = service, folder
        self.models = Models({}, {"A": MINE, "B": HERS})
        self.reader = FakeReader()
        self.card_is_free = True
        self.borrowed = 0
        self.transcribed = 0

    def worker(self, delivered: datetime = NEXT_MORNING) -> Worker:
        """`delivered` is until when the phone says it has sent everything."""
        storage, library = self.service.storage, self.service.library
        for device in storage.devices():
            storage.set_sent_until(UUID(device[0]), delivered)

        def transcribe() -> None:
            if not self.card_is_free:
                raise CardBusy
            self.transcribed += 1
            Processor(storage, library, self.models, self.models).run(finish=True)

        @contextmanager
        def borrow() -> Iterator[Reader]:
            if not self.card_is_free:
                raise CardBusy
            self.borrowed += 1
            yield self.reader  # type: ignore[misc]

        return Worker(storage, library, DayFolders(self.folder), CALENDAR, 6, transcribe, borrow)

    @property
    def day(self) -> Path:
        return self.folder / "2026" / "2026-12-29"


@pytest.fixture
def home(service: Service, tmp_path: Path) -> Home:
    return Home(service, tmp_path / "Mic")


LONG = " ".join(["palabra"] * 30)


def test_transcribes_at_once_and_reads_the_next_morning(home: Home) -> None:
    receive(home.service, [1, 10])
    home.models.script = {1: [("A", f"uno {LONG}")], 10: [("B", f"dos {LONG}")]}
    worker = home.worker()
    worker.run(datetime(2026, 12, 29, 20, tzinfo=ZONE))
    assert len(list((home.day / "conversaciones").iterdir())) == 2
    assert "todavía no está disponible" in (home.day / "resumen.md").read_text()
    worker.run(datetime(2026, 12, 30, 5, 30, tzinfo=ZONE))
    assert home.borrowed == 0, "the last deliveries of the day may still arrive"
    worker.run(NEXT_MORNING)
    summary = (home.day / "resumen.md").read_text()
    assert summary.index("Día: Sobre uno") < summary.index("## Cosas para hacer")
    assert "Hacer uno" in summary and "(Persona A)" in summary
    assert sorted(path.name for path in home.day.iterdir()) == [
        "audio",
        "conversaciones",
        "datos",
        "resumen.md",
    ]
    assert all(path.resolve().exists() for path in (home.day / "audio").iterdir())
    assert home.day.stat().st_mode & 0o077 == 0
    assert (home.day / "resumen.md").stat().st_mode & 0o077 == 0
    worker.run(NEXT_MORNING + timedelta(hours=1))
    assert (home.transcribed, home.borrowed) == (1, 1), "nothing new, so the card is not touched"


def test_a_day_is_read_when_all_of_it_has_arrived(home: Home) -> None:
    receive(home.service, [1])
    home.models.script = {1: [("A", LONG)]}
    home.worker(delivered=NEXT_MORNING - timedelta(hours=10)).run(NEXT_MORNING)
    assert (home.transcribed, home.borrowed) == (1, 0)
    home.worker().run(NEXT_MORNING)
    assert home.borrowed == 1


def test_work_piles_up_while_the_card_is_busy(home: Home) -> None:
    receive(home.service, [1])
    home.models.script = {1: [("A", LONG)]}
    home.card_is_free = False
    worker = home.worker()
    worker.run(NEXT_MORNING)
    since = home.service.storage.state("waiting_since")
    worker.run(NEXT_MORNING + timedelta(hours=1))
    assert since is not None and home.service.storage.state("waiting_since") == since
    answer = home.service.client.get("/v1/status", headers=home.service.pair()).json()
    assert (answer["waiting_recordings"], answer["waiting_since"] is None) == (1, False)
    home.card_is_free = True
    worker.run(NEXT_MORNING + timedelta(hours=2))
    assert home.service.storage.state("waiting_since") is None
    assert home.service.library.report(DAY) is not None


def test_each_day_is_finished_before_the_next_one_starts(home: Home) -> None:
    receive(home.service, [1, 1441, 1442])
    home.models.script = {
        1: [("A", f"uno {LONG}")],
        1441: [("A", f"dos {LONG}")],
        1442: [("A", f"tres {LONG}")],
    }
    home.reader.busy_after = 1
    later = NEXT_MORNING + timedelta(days=1)
    home.worker(delivered=later).run(later)
    assert home.service.library.report(DAY) is not None
    assert home.service.library.report(DAY + timedelta(days=1)) is None
    assert "Sobre uno" in (home.day / "resumen.md").read_text()


def test_goes_on_where_it_was_if_the_model_is_needed(home: Home) -> None:
    receive(home.service, [1, 10])
    home.models.script = {1: [("A", f"uno {LONG}")], 10: [("A", f"dos {LONG}")]}
    home.reader.busy_after = 1
    home.worker().run(NEXT_MORNING)
    assert home.service.library.report(DAY) is None
    home.reader.busy_after = None
    home.worker().run(NEXT_MORNING)
    assert [text.split()[0] for text in home.reader.read_texts] == ["uno", "dos"]
    assert home.service.library.report(DAY) is not None


def test_a_model_that_refuses_everything_does_not_use_up_the_attempts(home: Home) -> None:
    receive(home.service, [1, 10])
    home.models.script = {1: [("A", LONG)], 10: [("A", LONG)]}
    request = httpx.Request("POST", "http://model")

    def refuse(*_: object) -> Analysis:
        raise httpx.HTTPStatusError("", request=request, response=httpx.Response(503))

    working, home.reader.read = home.reader.read, refuse  # type: ignore[method-assign]
    for _ in range(4):
        with pytest.raises(httpx.HTTPStatusError):
            home.worker().run(NEXT_MORNING)
    home.reader.read = working  # type: ignore[method-assign]
    home.worker().run(NEXT_MORNING)
    assert home.service.library.report(DAY) is not None


def test_a_day_that_cannot_be_told_gets_a_plain_list(home: Home) -> None:
    receive(home.service, [1])
    home.models.script = {1: [("A", f"uno {LONG}")]}

    def fail(*_: object) -> str:
        raise UnreadableAnswer

    home.reader.overview = fail  # type: ignore[method-assign]
    home.worker().run(NEXT_MORNING)
    home.worker().run(NEXT_MORNING)
    report = home.service.library.report(DAY)
    assert report is not None and "Sobre uno" in report.overview
    assert home.borrowed == 1, "it is not tried every ten minutes"


def test_what_is_deleted_while_the_day_is_told_never_comes_back(home: Home) -> None:
    receive(home.service, [1, 10])
    home.models.script = {1: [("A", f"secreto {LONG}")], 10: [("A", f"otro {LONG}")]}
    library, working = home.service.library, home.reader.overview

    def slow(conversations: list[Conversation], zone: ZoneInfo) -> str:
        text = working(conversations, zone)
        target = next(c for c in conversations if "secreto" in c.turns[0].text)
        library.delete(target.id)
        return text

    home.reader.overview = slow  # type: ignore[method-assign]
    home.worker().run(NEXT_MORNING)
    assert library.report(DAY) is None
    assert "secreto" not in (home.day / "resumen.md").read_text()


def test_late_audio_and_new_names_update_the_day(home: Home) -> None:
    receive(home.service, [1])
    home.models.script = {1: [("A", f"uno {LONG}")], 60: [("A", f"tarde {LONG}")]}
    home.worker().run(NEXT_MORNING)
    receive(home.service, [60])
    home.worker().run(NEXT_MORNING + timedelta(hours=3))
    report = home.service.library.report(DAY)
    assert report is not None and "tarde" in report.overview
    first = home.service.library.within(*CALENDAR.bounds(DAY))[0]
    home.service.library.name_speaker(first.id, "A", "Ana", False)
    assert home.service.library.stale_days() == {DAY}
    borrowed = home.borrowed
    home.worker().run(NEXT_MORNING + timedelta(hours=4))
    assert home.borrowed == borrowed, "a name waits for the next reading"


def test_a_card_that_fails_is_not_the_fault_of_the_recording(home: Home) -> None:
    receive(home.service, [1, 10])
    home.models.script = {1: [("A", LONG)], 10: [("A", LONG)]}

    def broken(_: object) -> Recognition:
        raise ModelsUnavailable

    working, home.models.recognize = home.models.recognize, broken  # type: ignore[method-assign]
    for _ in range(4):
        with pytest.raises(ModelsUnavailable):
            home.worker().run(NEXT_MORNING)
    assert (len(home.service.storage.unprocessed()), home.service.storage.failed()) == (2, 0)
    home.models.recognize = working  # type: ignore[method-assign]
    home.worker().run(NEXT_MORNING)
    assert home.service.storage.unprocessed() == []


def test_a_deleted_conversation_leaves_the_folder_and_the_summary(home: Home) -> None:
    receive(home.service, [1, 10])
    home.models.script = {1: [("A", f"secreto {LONG}")], 10: [("A", f"otro {LONG}")]}
    worker = home.worker()
    worker.run(NEXT_MORNING)
    library = home.service.library
    target = next(c for c in library.within(*CALENDAR.bounds(DAY)) if "secreto" in c.turns[0].text)
    worker.write_folders({CALENDAR.day_of(library.delete(target.id))})
    everything = "".join(
        path.read_text() for path in home.day.rglob("*.*") if path.suffix in {".md", ".json"}
    )
    assert "secreto" not in everything
    assert library.report(DAY) is None, "the text about the day is written again without it"
    worker.run(NEXT_MORNING)
    report = library.report(DAY)
    assert report is not None and "secreto" not in report.overview


def test_the_phone_says_where_it_is_before_sending(service: Service) -> None:
    headers = service.pair()
    for zone, known in [
        ("America/Santiago", "America/Santiago"),
        ("Nowhere", "America/Santiago"),
        (None, "America/Santiago"),
    ]:
        body = {"ids": [], "timezone": zone}
        assert service.client.post("/v1/segments/missing", json=body, headers=headers).status_code == 200
        assert service.storage.timezone() == known


def test_the_phone_reads_the_days(home: Home) -> None:
    receive(home.service, [1])
    home.models.script = {1: [("A", LONG)]}
    home.worker().run(NEXT_MORNING)
    headers = home.service.pair()
    query = {"since": "2026-12-01", "until": "2026-12-31"}
    [found] = home.service.client.get("/v1/days", params=query, headers=headers).json()["days"]
    assert (found["date"], found["overview"].startswith("Día")) == ("2026-12-29", True)
    assert home.service.client.get("/v1/days", params=query).status_code == 401


def test_names_learned_later_show_up_in_what_was_written() -> None:
    shown = with_names("{A} le debe a {B} y a {Z}, no a {nadie}", talk().speakers)
    assert shown == "Usted le debe a Ana y a Persona Z, no a {nadie}"


@pytest.mark.parametrize(
    ("when", "shown"),
    [
        ("2027-01-15T21:00", "15/01/2027 21:00"),
        ("2027-01-15", "15/01/2027"),
        ("después", "después"),
        (None, None),
    ],
)
def test_dates_are_written_for_people(when: str | None, shown: str | None) -> None:
    assert _when(when) == shown


def test_a_name_someone_said_never_becomes_a_path(tmp_path: Path) -> None:
    analysis = Analysis(
        title="../../etc/passwd",
        fights=[
            Fight(
                trigger="Plata",
                positions={"A": "No"},
                key_points=["Dijo que no"],
                outcome="Nada",
                analysis="Tensión",
                turns=[0],
            )
        ],
    )
    item = talk().model_copy(update={"analysis": analysis})
    DayFolders(tmp_path).write(DAY, CALENDAR, None, [item], [])
    [file] = (tmp_path / "2026" / "2026-12-29" / "conversaciones").iterdir()
    assert os.path.commonpath([file.resolve(), tmp_path.resolve()]) == str(tmp_path.resolve())
    assert "## Peleas" in file.read_text() and "**Usted**: No" in file.read_text()
