"""What the phone reads. Versioned: apps depend on it. Twin of `SyncCore/Conversations.swift`."""

import re
from collections.abc import Sequence
from datetime import date, datetime
from typing import ClassVar, Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict

SCHEMA_VERSION = 2


class Model(BaseModel):
    model_config = ConfigDict(frozen=True)


class Speaker(Model):
    label: str
    # None until someone says who it is, or the voice matches a known person.
    name: str | None = None
    is_owner: bool = False
    # True when a person said it, False when the voice matched.
    is_confirmed: bool = False

    @property
    def display_name(self) -> str:
        return "Usted" if self.is_owner else self.name or f"Persona {self.label}"


class Word(Model):
    text: str
    start_ms: int
    end_ms: int
    speaker: str | None
    # Two people were talking, or nobody clearly was: the speaker is a guess.
    is_uncertain: bool = False


class Turn(Model):
    """What one person said in one go. Times count from the start of the conversation."""

    id: int
    speaker: str | None
    start_ms: int
    end_ms: int
    text: str
    is_uncertain: bool = False


class Gap(Model):
    """Time without audio: something may have been said that nobody recorded."""

    start_ms: int
    end_ms: int


class Topic(Model):
    title: str
    summary: str
    turns: list[int]


class Note(Model):
    """One thing worth finding later: a task, something to talk about, a promise, a date, a fact..."""

    text: str
    # A speaker label if the person takes part in the conversation, otherwise the name as it was said.
    person: str | None = None
    # YYYY-MM-DD if it could be deduced, otherwise the words that were used.
    when: str | None = None
    turns: list[int]


class Fight(Model):
    intensity: Literal["leve", "media", "fuerte"] = "media"
    trigger: str
    # What each speaker held, by label.
    positions: dict[str, str]
    key_points: list[str]
    outcome: str
    analysis: str
    turns: list[int]


class Analysis(Model):
    """Every statement cites the turns it comes from, so it can be checked.

    Texts name the speakers as {A}, {B}: a name learned later shows up in what was already written.
    """

    NOTES: ClassVar = ("tasks", "to_discuss", "promises", "decisions", "events", "facts")

    title: str
    summary: str = ""
    topics: list[Topic] = []
    fights: list[Fight] = []
    tasks: list[Note] = []
    to_discuss: list[Note] = []
    promises: list[Note] = []
    decisions: list[Note] = []
    events: list[Note] = []
    facts: list[Note] = []


class DayReport(Model):
    """How a whole day went, in a few sentences. What was found in it is in each conversation."""

    date: date
    overview: str
    updated_at: datetime


class Summary(Model):
    id: UUID
    started_at: datetime
    # Changes when the text does, so the phone knows its copy is old.
    updated_at: datetime
    seconds: float
    speakers: list[Speaker]
    preview: str
    has_gaps: bool
    # What it was about, once it has been read.
    title: str | None = None


class Conversation(Model):
    schema_version: int = SCHEMA_VERSION
    id: UUID
    started_at: datetime
    updated_at: datetime
    seconds: float
    speakers: list[Speaker]
    turns: list[Turn]
    gaps: list[Gap]
    # None until the computer reads it, once a day.
    analysis: Analysis | None = None


def with_names(text: str, speakers: Sequence[Speaker]) -> str:
    """The text as it is shown: each {A} becomes the name of that person."""
    names = {item.label: item.display_name for item in speakers}
    return re.sub(r"\{([A-Z])\}", lambda found: names.get(found[1], f"Persona {found[1]}"), text)
