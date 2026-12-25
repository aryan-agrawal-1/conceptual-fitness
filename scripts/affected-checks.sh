#!/usr/bin/env bash
set -euo pipefail

backend=false
ios=false

base=${1:-}
if [ -z "$base" ] || ! changed_files=$(git diff --name-only --no-renames "$base...HEAD"); then
  echo "Cannot compare with '$base', so every check runs" >&2
  changed_files=unknown
fi

while IFS= read -r file; do
  case $file in
    "" | docs/* | research/* | .claude/* | *.md | scripts/verify.sh) ;;
    backend/* | scripts/check.sh | docker-compose.yml) backend=true ;;
    ios/*) ios=true ;;
    *) backend=true ios=true ;;
  esac
done <<<"$changed_files"

echo "backend=$backend"
echo "ios=$ios"
