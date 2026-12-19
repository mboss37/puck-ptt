#!/bin/sh
set -e
cd "$(dirname "$0")/.."
lines=$(wc -l < BACKLOG.md)
if [ "$lines" -gt 200 ]; then echo "BACKLOG.md has $lines lines (max 200)"; exit 1; fi
if grep -Eiq '^\|.*\|[[:space:]]*(done|dropped)[[:space:]]*\|[[:space:]]*$' BACKLOG.md; then
  echo "BACKLOG.md still holds a closed row; move it to HISTORY.md"; exit 1
fi
echo "backlog ok"
