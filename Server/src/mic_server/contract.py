"""What the phone reads, and what a future analysis will read and write. Versioned: apps depend on it."""

from datetime import datetime
from typing import Protocol
from uuid import UUID

from pydantic import BaseModel, ConfigDict

SCHEMA_VERSION = 1


class Model(BaseModel):
    model_config = ConfigDict(frozen=True)


class Speaker(Model):
    label: str
    # None until someone says who it is, or the voice matches a known person.
    name: str | None = None
    is_owner: bool = False
    # True when a person said it, False when the voice matched.
    is_confirmed: bool = False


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


class Task(Model):
    text: str
    due: str | None = None
    turns: list[int]


class Fight(Model):
    trigger: str
    # What each speaker held, by label.
    positions: dict[str, str]
    key_points: list[str]
    outcome: str
    turns: list[int]


class Analysis(Model):
    """Every statement cites the turns it comes from, so it can be checked."""

    topics: list[Topic]
    tasks: list[Task]
    fights: list[Fight]


class Summary(Model):
    id: UUID
    started_at: datetime
    # Changes when the text does, so the phone knows its copy is old.
    updated_at: datetime
    seconds: float
    speakers: list[Speaker]
    preview: str
    has_gaps: bool


class Conversation(Model):
    schema_version: int = SCHEMA_VERSION
    id: UUID
    started_at: datetime
    updated_at: datetime
    seconds: float
    speakers: list[Speaker]
    turns: list[Turn]
    gaps: list[Gap]
    # None means nobody analyzed it. No analyzer is connected.
    analysis: Analysis | None = None


class Analyzer(Protocol):
    """The slot for an AI that has not been chosen. Nothing implements or calls it."""

    def analyze(self, conversation: Conversation) -> Analysis: ...
