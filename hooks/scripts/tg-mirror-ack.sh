#!/usr/bin/env bash
# Отметка зеркалированных записей tg-watch. Использование:
#   tg-mirror-ack.sh in:<inbox-id> [in:<id> ...] out:<out_id> [...]
set -euo pipefail
FILE="$HOME/hooks/state/tg-watch-mirrored.txt"
mkdir -p "$(dirname "$FILE")"
touch "$FILE"
for id in "$@"; do
  grep -qxF "$id" "$FILE" || echo "$id" >> "$FILE"
done
