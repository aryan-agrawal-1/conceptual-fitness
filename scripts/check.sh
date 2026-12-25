#!/usr/bin/env bash
set -uo pipefail

if [ -z "${HEAVY_WORK_QUEUED:-}" ]; then
  exec "$(dirname "$0")/one-at-a-time.py" "$(dirname "$0")/check.sh" "$@"
fi

cd "$(dirname "$0")/../backend" || exit 1

python=.venv/bin/python
installed_marker=.venv/.check-dependencies

if [ ! -x "$python" ]; then
  "${PYTHON:-python3}" -m venv .venv || exit 1
fi

if ! cmp -s pyproject.toml "$installed_marker"; then
  "$python" -m pip install --quiet --disable-pip-version-check -e ".[dev]" || exit 1
  cp pyproject.toml "$installed_marker"
fi

failed_checks=()

run_check() {
  local name=$1
  shift
  echo "== $name"
  "$@" || failed_checks+=("$name")
}

run_check "Lint" "$python" -m ruff check .
run_check "Backend tests" "$python" -m pytest -q -n 2

if [ ${#failed_checks[@]} -gt 0 ]; then
  printf 'Failed: %s\n' "${failed_checks[@]}"
  exit 1
fi

echo "All checks passed"
