"""Taking turns on the graphics card. Mic never stops anyone: if the card is in use, it waits."""

import fcntl
import logging
import subprocess
from collections.abc import Iterator, Sequence
from contextlib import contextmanager
from pathlib import Path

log = logging.getLogger(__name__)


class CardBusy(Exception):
    """Someone else is using the card. Nothing failed: the work stays for later."""


def memory_in_use() -> int:
    """MiB used on the card, which also counts programs that take it without any lock."""
    answer = subprocess.run(
        ["/usr/bin/nvidia-smi", "--query-gpu=memory.used", "--format=csv,noheader,nounits"],
        capture_output=True,
        text=True,
        timeout=20,
        check=True,
    )
    return int(answer.stdout.split()[0])


@contextmanager
def turn(locks: Sequence[Path], most_in_use: int) -> Iterator[None]:
    """Holds every lock the other programs of this computer use, or raises `CardBusy` at once.

    It never waits holding one: two programs that each hold what the other wants would stop forever.
    """
    files = []
    try:
        for path in locks:
            if not path.parent.is_dir():
                # That program is not on this computer now, for example because its disk is not mounted.
                continue
            # Created if nobody has yet: skipping it would let its owner take the card a moment later.
            file = path.open("ab")
            files.append(file)
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise CardBusy(path.parent.name) from None
        if (used := memory_in_use()) > most_in_use:
            raise CardBusy(f"{used} MiB in use")
        yield
    finally:
        for file in files:
            file.close()
