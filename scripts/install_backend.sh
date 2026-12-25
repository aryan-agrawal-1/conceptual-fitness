# Sourced by check.sh and verify.sh after they set $backend.
python=$backend/.venv/bin/python

install_backend() {
  local uv
  uv=$(command -v uv || true)
  if [ ! -x "$python" ]; then
    if [ -n "$uv" ]; then
      "$uv" venv --quiet --seed --python "$(command -v "${PYTHON:-python3}")" "$backend/.venv" || return 1
    else
      "${PYTHON:-python3}" -m venv "$backend/.venv" || return 1
    fi
  fi
  if ! cmp -s "$backend/pyproject.toml" "$backend/.venv/.check-dependencies"; then
    if [ -n "$uv" ]; then
      (cd "$backend" && "$uv" pip install --quiet --python "$python" -e ".[dev]") || return 1
    else
      (cd "$backend" && "$python" -m pip install --quiet --disable-pip-version-check -e ".[dev]") || return 1
    fi
    cp "$backend/pyproject.toml" "$backend/.venv/.check-dependencies"
  fi
}
