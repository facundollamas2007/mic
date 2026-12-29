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
from mic_server.cli import Settings, Identity, Storage, pairing_link
s = Settings(); i = Identity(s.data_dir / "identity", s.public_host)
print(pairing_link(s, i, Storage(s.data_dir, i).create_pairing(5)))')"
(cd Packages/SyncCore && swift test)
echo "--- server log"; cat "$MIC_DATA_DIR/server.log"
