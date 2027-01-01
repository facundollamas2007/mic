"""One folder per day that a person can open and read, rebuilt from the database whenever that day changes."""

import fcntl
import json
import os
import re
import shutil
from collections.abc import Iterator, Sequence
from contextlib import contextmanager
from datetime import date, datetime
from pathlib import Path

from .contract import Conversation, DayReport, Note, Turn, with_names
from .days import Calendar

SECTIONS = {
    "fights": "Peleas",
    "tasks": "Cosas para hacer",
    "to_discuss": "Cosas para hablar",
    "promises": "Lo que otros dijeron que harían",
    "decisions": "Decisiones y acuerdos",
    "events": "Fechas",
    "facts": "Datos para recordar",
    "topics": "Temas",
}


class DayFolders:
    def __init__(self, root: Path) -> None:
        self._root = root

    @contextmanager
    def locked(self) -> Iterator[None]:
        """One program at a time: the service and the work change the same folders."""
        self._root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (self._root / ".lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def write(
        self,
        day: date,
        calendar: Calendar,
        report: DayReport | None,
        conversations: Sequence[Conversation],
        audio: Sequence[Path],
    ) -> None:
        """Everything is written aside and swapped at the end, so a day is never half there."""
        target = self._root / f"{day:%Y}" / day.isoformat()
        fresh, old = target.with_name(f".{day}.new"), target.with_name(f".{day}.old")
        for leftover in (fresh, old):
            shutil.rmtree(leftover, ignore_errors=True)
        if conversations:
            # One by one: `parents=True` ignores the mode for the ones above.
            for folder in (self._root, target.parent, fresh):
                folder.mkdir(mode=0o700, exist_ok=True)
            for name in ("conversaciones", "datos", "audio"):
                (fresh / name).mkdir(mode=0o700)
            ordered = sorted(conversations, key=lambda item: item.started_at)
            _write(fresh / "resumen.md", _day_text(day, calendar, report, ordered))
            used: set[str] = set()
            for item in ordered:
                name = _unique(_file_name(item, calendar), used)
                _write(fresh / "conversaciones" / f"{name}.md", _conversation_text(item, calendar))
                _write(fresh / "datos" / f"{name}.json", item.model_dump_json(indent=1))
            _write(
                fresh / "datos" / "dia.json",
                report.model_dump_json(indent=1) if report else json.dumps({"date": day.isoformat()}),
            )
            for path in audio:
                (fresh / "audio" / path.name).symlink_to(path)
        if target.exists():
            target.rename(old)
        if conversations:
            fresh.rename(target)
        shutil.rmtree(old, ignore_errors=True)


def _write(path: Path, text: str) -> None:
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as file:
        file.write(text)


def doubt(turn: Turn) -> str:
    return " (?)" if turn.is_uncertain else ""


def _who(label: str | None, conversation: Conversation) -> str | None:
    """A letter becomes the name of that person. Anything else is a name someone said."""
    found = next((item for item in conversation.speakers if item.label == label), None)
    return found.display_name if found else label


def _unique(name: str, used: set[str]) -> str:
    result, count = name, 2
    while result in used:
        result, count = f"{name} ({count})", count + 1
    used.add(result)
    return result


def _file_name(item: Conversation, calendar: Calendar) -> str:
    title = (
        with_names(item.analysis.title, item.speakers)
        if item.analysis
        else ", ".join(person.display_name for person in item.speakers)
    )
    # Names and titles come from speech: nothing in them may become a path.
    safe = re.sub(r"[^\w ,()-]", "", title, flags=re.UNICODE).strip()[:60].strip()
    return f"{item.started_at.astimezone(calendar.zone):%H.%M} {safe}".strip()


def _when(text: str | None) -> str | None:
    """A date as people write it. Anything else is what was said, so it stays as it is."""
    try:
        moment = datetime.fromisoformat(text or "")
    except ValueError:
        return text
    return f"{moment:%d/%m/%Y %H:%M}".removesuffix(" 00:00")


def _note(item: Note, conversation: Conversation) -> str:
    details = [part for part in (_who(item.person, conversation), _when(item.when)) if part]
    return f"- {item.text}" + (f" ({', '.join(details)})" if details else "")


def _findings(item: Conversation) -> dict[str, list[str]]:
    if item.analysis is None:
        return {}
    found = {
        name: [_note(note, item) for note in getattr(item.analysis, name)] for name in item.analysis.NOTES
    }
    found["topics"] = [f"- **{topic.title}**: {topic.summary}" for topic in item.analysis.topics]
    found["fights"] = [
        "\n".join(
            [
                f"### {fight.trigger}",
                f"Intensidad: {fight.intensity}",
                "",
                *(f"- **{_who(label, item)}**: {view}" for label, view in fight.positions.items()),
                "",
                "Puntos clave:",
                *(f"- {point}" for point in fight.key_points),
                "",
                f"Cómo terminó: {fight.outcome}",
                "",
                f"Análisis: {fight.analysis}",
            ]
        )
        for fight in item.analysis.fights
    ]
    return {name: [with_names(line, item.speakers) for line in lines] for name, lines in found.items()}


def _sections(found: dict[str, list[str]]) -> list[str]:
    return [
        f"## {title}\n\n" + ("\n\n" if name == "fights" else "\n").join(found[name])
        for name, title in SECTIONS.items()
        if found.get(name)
    ]


def _day_text(day: date, calendar: Calendar, report: DayReport | None, items: Sequence[Conversation]) -> str:
    merged: dict[str, list[str]] = {}
    for item in items:
        for name, lines in _findings(item).items():
            merged.setdefault(name, []).extend(lines)
    index = [
        f"- {item.started_at.astimezone(calendar.zone):%H:%M}, {max(1, round(item.seconds / 60))} min: "
        + (with_names(item.analysis.title, item.speakers) if item.analysis else "sin leer todavía")
        for item in items
    ]
    intro = report.overview if report else "El resumen todavía no está disponible."
    return "\n\n".join(
        [f"# {day:%d/%m/%Y}", intro, *_sections(merged), "## Conversaciones\n\n" + "\n".join(index), ""]
    )


def _conversation_text(item: Conversation, calendar: Calendar) -> str:
    start = item.started_at.astimezone(calendar.zone)
    lines = [
        f"**{_who(turn.speaker, item) or 'No identificado'}**{doubt(turn)}: {turn.text}"
        for turn in item.turns
    ]
    title = with_names(item.analysis.title, item.speakers) if item.analysis else "Conversación"
    summary = [with_names(item.analysis.summary, item.speakers)] if item.analysis else []
    return "\n\n".join(
        [
            f"# {title}",
            f"{start:%d/%m/%Y %H:%M}, {max(1, round(item.seconds / 60))} min",
            *summary,
            *_sections(_findings(item)),
            "## Transcripción",
            "Automática: puede tener errores en las palabras y en quién las dijo (?).",
            *lines,
            "",
        ]
    )
