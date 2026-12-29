from mic_server.attribution import Activity, SpokenWord, attribute, build_turns
from mic_server.people import match
from mic_server.timeline import Interval, split_at_silences, split_when_company_changes


def said(text: str, start: float, end: float) -> SpokenWord:
    return SpokenWord(text, Interval(start, end))


def talking(speaker: str, start: float, end: float) -> Activity:
    return Activity(speaker, Interval(start, end))


def test_long_silences_split_the_day() -> None:
    speech = [Interval(1000, 1010), Interval(0, 60), Interval(100, 160), Interval(1015, 1100)]
    assert split_at_silences(speech) == [Interval(0, 160), Interval(1000, 1100)]


def test_medium_silences_split_only_when_everyone_changes() -> None:
    def parts(*turns: tuple[str | None, float, float]) -> list[int]:
        found = split_when_company_changes(turns, lambda t: Interval(t[1], t[2]), lambda t: t[0])
        return [len(part) for part in found]

    assert parts(("A", 0, 10), ("B", 11, 20), ("B", 100, 110)) == [3], "someone stayed"
    assert parts(("A", 0, 10), ("B", 11, 20), ("C", 100, 110), ("D", 111, 120)) == [2, 2]
    assert parts(("A", 0, 10), ("C", 40, 50)) == [2], "a short pause never splits"
    assert parts(("A", 0, 10), (None, 100, 110)) == [2], "an unknown voice proves nothing"


def test_words_go_to_whoever_was_talking() -> None:
    activity = [talking("A", 0, 2), talking("B", 1.8, 4)]
    words = [
        said("hola", 0.2, 0.6),
        said("sí", 1.82, 1.98),
        said("bueno", 2.5, 3),
        said("eh", 4.1, 4.2),
        said("x", 9, 9.2),
    ]
    found = [(word.text, word.speaker, word.is_uncertain) for word in attribute(words, activity)]
    assert found == [
        ("hola", "A", False),
        ("sí", "A", True),
        ("bueno", "B", False),
        ("eh", "B", True),
        ("x", None, True),
    ]


def test_turns_follow_the_speaker_and_the_pauses() -> None:
    activity = [talking("A", 0, 3), talking("B", 3, 6), talking("A", 6, 20)]
    words = attribute(
        [
            said("uno", 0, 1),
            said("dos", 1, 2),
            said("tres", 3.1, 4),
            said("cuatro", 6.5, 7),
            said("cinco", 12, 13),
        ],
        activity,
    )
    turns = build_turns(words)
    assert [(turn.speaker, turn.text) for turn in turns] == [
        ("A", "uno dos"),
        ("B", "tres"),
        ("A", "cuatro"),
        ("A", "cinco"),
    ]
    assert [turn.id for turn in turns] == [0, 1, 2, 3]


def test_a_voice_is_named_only_when_it_is_clear() -> None:
    known = {"me": [(1.0, 0.0, 0.0)], "ana": [(0.0, 1.0, 0.0)]}
    assert match({"A": (0.9, 0.1, 0.0)}, known) == {"A": "me"}
    assert match({"A": (0.0, 0.0, 1.0)}, known) == {}, "nobody known"
    assert match({"A": (1.0, 0.98, 0.0)}, known) == {}, "too close to two people"
    assert match({"A": (0.9, 0.3, 0.0), "B": (1.0, 0.0, 0.0)}, known) == {"B": "me"}, (
        "never twice in one conversation"
    )
    assert match({"A": (1.0, 0.0)}, known) == {}, "prints of another model are not comparable"
    assert match({"A": (0.0, 0.0, 0.0)}, known) == {}
    split = {"B": (0.8, 0.65, 0.0)}
    assert match(split, known) == {"B": "me"}
    assert match(split, known, {"me"}) == {}, "never the second best because the best is already there"
