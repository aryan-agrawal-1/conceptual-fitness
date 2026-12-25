# Sourced by check.sh and verify.sh after they set $backend.
python=$backend/.venv/bin/python

install_backend() {
  if [ ! -x "$python" ]; then
    "${PYTHON:-python3}" -m venv "$backend/.venv" || return 1
  fi
  if ! cmp -s "$backend/pyproject.toml" "$backend/.venv/.check-dependencies"; then
    (cd "$backend" && "$python" -m pip install --quiet --disable-pip-version-check -e ".[dev]") || return 1
    cp "$backend/pyproject.toml" "$backend/.venv/.check-dependencies"
  fi
}
