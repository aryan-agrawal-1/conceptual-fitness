#!/usr/bin/env bash
set -uo pipefail

backend=$(cd "$(dirname "$0")/../backend" && pwd) || exit 1
source "$backend/../scripts/install_backend.sh"
install_backend || exit 1
cd "$backend" || exit 1

failed_checks=()

run_check() {
  local name=$1
  shift
  echo "== $name"
  "$@" || failed_checks+=("$name")
}

run_check "Lint" "$python" -m ruff check .
run_check "Backend tests" "$python" -m pytest -q -n 4

if [ ${#failed_checks[@]} -gt 0 ]; then
  printf 'Failed: %s\n' "${failed_checks[@]}"
  exit 1
fi

echo "All checks passed"
