import pytest
from conftest import Tone

from mic_server.errors import InvalidSegment
from mic_server.segments import parse


def test_reads_what_the_iphone_wrote(tone: Tone) -> None:
    segment = parse(tone.data, tone.key)
    assert str(segment.id) == tone.id
    assert segment.is_complete
    assert len(segment.packets) == tone.packets
    assert abs(segment.seconds - 3) < 0.1
    assert segment.started_at.isoformat() == "2027-01-15T08:00:00+00:00"
    assert segment.listening_since == segment.started_at


def test_accepts_a_segment_cut_by_a_crash(tone: Tone) -> None:
    segment = parse(tone.data[:-10], tone.key)
    assert not segment.is_complete
    assert 0 < len(segment.packets) <= tone.packets


def test_rejects_any_change(tone: Tone) -> None:
    for position in range(0, len(tone.data), 37):
        edited = bytearray(tone.data)
        edited[position] ^= 1
        try:
            segment = parse(bytes(edited), tone.key)
        except InvalidSegment:
            continue
        # A changed length can only look like a cut, never like valid audio.
        assert not segment.is_complete


@pytest.mark.parametrize("data", [b"", b"MICSEG", b"MICSEG\xff\xff\xff\xff", b"RIFF" * 50])
def test_rejects_other_files(data: bytes, tone: Tone) -> None:
    with pytest.raises(InvalidSegment):
        parse(data, tone.key)


def test_rejects_trailing_data_and_wrong_key(tone: Tone) -> None:
    with pytest.raises(InvalidSegment):
        parse(tone.data + b"\x00", tone.key)
    with pytest.raises(InvalidSegment):
        parse(tone.data, bytes(32))
