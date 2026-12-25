#!/usr/bin/env bash
set -euo pipefail

checkout=$(cd "$(dirname "$0")/.." && pwd)
simulator_name=${TEST_SIMULATOR:-Fitness Tests}
log=$checkout/tmp/verify/test-ios.log
. "$checkout/scripts/simulators.sh"

usage() {
  cat <<'USAGE'
scripts/test-ios.sh [CLASS[/TEST]...]  run all app unit tests, or only the ones named
scripts/test-ios.sh stop               shut down the test simulator
USAGE
}

case ${1:-} in
  -*)
    usage
    exit 1
    ;;
esac

simulator=$(find_simulator "$simulator_name")
if [ -z "$simulator" ] && [ -n "${TEST_SIMULATOR:-}" ]; then
  echo "No installed simulator is called $simulator_name" >&2
  exit 1
fi

if [ -z "${HEAVY_WORK_QUEUED:-}" ]; then
  exec "$checkout/scripts/one-at-a-time.py" "$checkout/scripts/test-ios.sh" "$@"
fi

if [ "${1:-}" = stop ]; then
  if [ -n "$simulator" ] && is_booted "$simulator"; then
    xcrun simctl shutdown "$simulator"
  fi
  exit
fi

if [ -z "$simulator" ]; then
  simulator=$(xcrun simctl create "$simulator_name" "iPhone 17")
fi
require_free_simulator "$simulator"
# A starting simulator slows the build by about a minute on the CI runner, so there xcodebuild starts it after building.
if [ -z "${CI:-}" ]; then
  xcrun simctl bootstatus "$simulator" -b >/dev/null
fi

selected=()
for name in "$@"; do
  selected+=("-only-testing:ConceptualFitnessTests/$name")
done

run_tests() {
  xcodebuild test \
    -project "$checkout/ios/ConceptualFitness.xcodeproj" \
    -scheme ConceptualFitness \
    -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$checkout/tmp/verify/derived-data" \
    ${selected[@]+"${selected[@]}"} \
    CODE_SIGNING_ALLOWED=NO
}

report_names_that_ran_nothing() {
  local name started missing=0
  for name in "$@"; do
    started="Test Case '-[ConceptualFitnessTests.${name/\// }"
    [[ $name == */* ]] && started+="]' started" || started+=" "
    if ! grep -F "$started" "$log" >/dev/null; then
      echo "No test ran for $name" >&2
      missing=1
    fi
  done
  return "$missing"
}

status=0
if [ -n "${CI:-}" ]; then
  run_tests || status=$?
  xcrun simctl shutdown "$simulator" || true
  exit "$status"
fi

mkdir -p "$(dirname "$log")"
run_tests >"$log" 2>&1 || status=$?
grep -E 'error:|^Testing failed' "$log" | sort -u || true
grep -E 'Executed [0-9]+ test' "$log" | tail -1 || true
echo "Full log: $log"
if [ "$status" -eq 0 ]; then
  report_names_that_ran_nothing "$@" || status=1
fi
exit "$status"
