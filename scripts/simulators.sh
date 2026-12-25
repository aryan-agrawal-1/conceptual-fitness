max_booted_simulators=2

find_simulator() {
  xcrun simctl list devices available --json | python3 -c '
import json, re, sys

def version(runtime):
    return [int(part) for part in re.findall(r"\d+", runtime.rsplit(".", 1)[-1])]

matches = [
    (version(runtime), device["udid"])
    for runtime, devices in json.load(sys.stdin)["devices"].items()
    for device in devices
    if sys.argv[1] in (device["name"], device["udid"])
]
print(max(matches)[1] if matches else "")
' "$1"
}

is_booted() {
  xcrun simctl list devices booted | grep -F "$1" >/dev/null
}

require_free_simulator() {
  local booted
  booted=$(xcrun simctl list devices booted | grep '(Booted)' || true)
  if [[ $booted == *"$1"* ]]; then
    return
  fi
  if [ "$(grep -c . <<<"$booted")" -ge "$max_booted_simulators" ]; then
    echo "$max_booted_simulators simulators are already running, and one more can overload the Mac:" >&2
    echo "$booted" >&2
    echo "Wait for that work to finish, or shut down one that you started." >&2
    exit 1
  fi
}
