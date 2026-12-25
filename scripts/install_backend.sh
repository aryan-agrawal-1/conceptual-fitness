# Sourced by check.sh and verify.sh after they set $backend.
python=$backend/.venv/bin/python

install_backend() {
  local uv base_python
  uv=$(command -v uv || true)
  if [ ! -x "$python" ]; then
    base_python=$(command -v "${PYTHON:-python3}") || {
      echo "${PYTHON:-python3} is not installed" >&2
      return 1
    }
    if [ -n "$uv" ]; then
      UV_VENV_CLEAR=1 "$uv" venv --quiet --seed --python "$base_python" "$backend/.venv" || return 1
    else
      "$base_python" -m venv "$backend/.venv" || return 1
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
