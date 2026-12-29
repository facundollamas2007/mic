#!/bin/zsh
# End-to-end test: the phone's upload code against a real server on this Mac, with invented audio.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIC_DATA_DIR="$(mktemp -d)" MIC_PORT=8729 MIC_MIN_FREE_BYTES=0
SERVER=(uv run --project Server --quiet)
"${SERVER[@]}" mic-server serve > "$MIC_DATA_DIR/server.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null; rm -rf "$MIC_DATA_DIR"' EXIT
for _ in {1..50}; do curl -sk "https://127.0.0.1:$MIC_PORT/v1/health" >/dev/null && break; sleep 0.2; done
export MIC_TEST_LINK="$("${SERVER[@]}" python -c '
from mic_server.cli import Database, Identity, Settings, Storage, pairing_link
s = Settings(); i = Identity(s.data_dir / "identity", s.public_host)
db = Database(s.data_dir / "mic.sqlite3")
from datetime import UTC, datetime
from uuid import UUID
from mic_server.attribution import build_turns
from mic_server.contract import Word
from mic_server.library import Library
words = [Word(text="hola", start_ms=0, end_ms=500, speaker="A"), Word(text="buenas", start_ms=600, end_ms=900, speaker="B")]
with db.connect() as c:
    Library(Storage(s.data_dir, db, i), i).save(c, UUID(int=7), datetime(2026, 12, 29, 12, 0, 1, 250000, UTC), 0.9, words, build_turns(words), [], {"A": (1.0, 0.0)}, [])
print(pairing_link(s, i, Storage(s.data_dir, db, i).create_pairing(5)))')"
(cd Packages/SyncCore && swift test)
echo "--- server log"; cat "$MIC_DATA_DIR/server.log"
