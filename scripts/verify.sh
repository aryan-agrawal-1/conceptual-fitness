#!/usr/bin/env bash
set -euo pipefail

checkout=$(cd "$(dirname "$0")/.." && pwd)
backend=$checkout/backend
source "$checkout/scripts/install_backend.sh"
main_checkout=$(cd "$checkout" && cd "$(git rev-parse --git-common-dir)/.." && pwd)
export LC_ALL=C
state=$main_checkout/tmp/verify
derived_data=$checkout/tmp/verify/derived-data
logs=$state/logs
session_file=$state/session.json
owner_file=$state/checkout
database_file=$state/database

api_port=8010
postgres_port=54329
redis_port=63799
api_url=http://127.0.0.1:$api_port
bundle_id=com.aryan.conceptualfitness.verify
simulator_name=${VERIFY_SIMULATOR:-iPhone 17}
started_simulator_file=$state/simulator
screenshots=$checkout/tmp/verify/screens
all_screens="dashboard fitness journal patterns check-in workout strain readiness sleep
  heart_rate_variability resting_heart_rate skin_temperature_variation oxygen_saturation
  respiratory_rate vo2_max heart_rate steps total_calories distance"
. "$checkout/scripts/simulators.sh"

usage() {
  cat <<'USAGE'
scripts/verify.sh start [test|real]   start a fresh backend with a signed-in account
scripts/verify.sh restart             load changed backend code, keeping the data and the open app
scripts/verify.sh api PATH [CURL...]  call the backend as that account
scripts/verify.sh open [ARGUMENT...]  build the app and open it as that account
scripts/verify.sh look [SCREEN...]    build the app and save screenshots of whole screens
scripts/verify.sh copy-real           replace the local copy of the real database
scripts/verify.sh stop                stop everything start launched
USAGE
}

fail() {
  echo "$1" >&2
  exit 1
}

find_postgres() {
  local candidate
  for candidate in \
    "$(brew --prefix postgresql@16 2>/dev/null || true)/bin" \
    /usr/lib/postgresql/*/bin \
    "$(pg_config --bindir 2>/dev/null || true)"; do
    if [ -x "$candidate/initdb" ]; then
      postgres_bin=$candidate
      return
    fi
  done
  fail "PostgreSQL 16 or later is required"
}

database_url() {
  echo "postgresql+psycopg://verify@127.0.0.1:$postgres_port/$1"
}

use_test_settings() {
  export APP_ENV=local
  export DATABASE_URL
  DATABASE_URL=$(database_url "$1")
  export REDIS_URL=redis://127.0.0.1:$redis_port/0
  export GOOGLE_HEALTH_CLIENT_ID=verify-client-id
  export GOOGLE_HEALTH_CLIENT_SECRET=verify-client-secret
  export GOOGLE_HEALTH_REDIRECT_URI=$api_url/auth/google/callback
  export GOOGLE_HEALTH_SYNC_FRESHNESS_MINUTES=525600
  export TOKEN_ENCRYPTION_KEY=dmVyaWZ5LXRva2VuLWtleS12ZXJpZnktdG9rZW4ta2U=
  export JOURNAL_ENCRYPTION_KEY=dmVyaWZ5LWpvdXJuYWwta2V5LXZlcmlmeS1qb3VybmE=
  export SESSION_SECRET_KEY=verify-session-secret
  export ACCESS_TOKEN_TTL_MINUTES=43200
  export APPLE_TEAM_ID= APPLE_KEY_ID= APPLE_PRIVATE_KEY=
}

postgres() {
  local command=$1
  shift
  PGOPTIONS="-c client_min_messages=warning" "$postgres_bin/$command" --host 127.0.0.1 --port "$postgres_port" --username verify "$@"
}

start_postgres() {
  find_postgres
  if [ ! -f "$state/postgres/PG_VERSION" ]; then
    "$postgres_bin/initdb" --pgdata "$state/postgres" --username verify --auth trust \
      --encoding UTF8 --locale C >"$logs/initdb.log"
  fi
  if ! "$postgres_bin/pg_ctl" --pgdata "$state/postgres" status >/dev/null; then
    "$postgres_bin/pg_ctl" --pgdata "$state/postgres" --log "$logs/postgres.log" --wait \
      --options "-p $postgres_port -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" \
      start >/dev/null || fail "PostgreSQL did not start, see $logs/postgres.log"
  fi
}

start_redis() {
  redis-server --port "$redis_port" --bind 127.0.0.1 --save "" --daemonize yes \
    --dir "$state" --pidfile "$state/redis.pid" --logfile "$logs/redis.log" >/dev/null
}

start_process() {
  local name=$1
  shift
  (cd "$backend" && exec nohup "$@" >"$logs/$name.log" 2>&1 </dev/null) &
  echo $! >"$state/$name.pid"
}

stop_process() {
  local pid_file=$state/$1.pid
  [ -f "$pid_file" ] || return 0
  local pid
  pid=$(cat "$pid_file")
  if ps -p "$pid" -o command= | grep -qE 'uvicorn|celery|redis-server'; then
    # A polite stop waits several seconds for the worker, and nothing here needs saving.
    pkill -KILL -P "$pid" || true
    kill -KILL "$pid"
    # Skip zombies: some containers take seconds to clear a process that has already ended.
    while ps -p "$pid" -o stat= | grep -q '^[^Z]'; do sleep 0.1; done
  fi
  rm -f "$pid_file"
}

require_ownership() {
  local owner
  owner=$(cat "$owner_file" 2>/dev/null || echo "$checkout")
  if [ "$owner" != "$checkout" ] && [ -f "$state/api.pid" ] &&
    kill -0 "$(cat "$state/api.pid")" 2>/dev/null; then
    fail "In use by $owner. Run scripts/verify.sh stop there first."
  fi
}

stop_services() {
  stop_process api
  stop_process worker
  stop_process redis
  rm -f "$session_file" "$owner_file" "$database_file"
}

stop_simulator() {
  [ -f "$started_simulator_file" ] || return 0
  xcrun simctl shutdown "$(cat "$started_simulator_file")" 2>/dev/null || true
  rm -f "$started_simulator_file"
}

stop_postgres() {
  if [ -f "$state/postgres/postmaster.pid" ]; then
    find_postgres
    "$postgres_bin/pg_ctl" --pgdata "$state/postgres" --mode fast stop >/dev/null
  fi
}

account() {
  (cd "$backend" && PYTHONPATH=. "$python" scripts/verify_account.py "$@")
}

wait_for_api() {
  local attempt
  for attempt in {1..300}; do
    if ! kill -0 "$(cat "$state/api.pid")" 2>/dev/null; then
      break
    fi
    if curl --silent --fail --output /dev/null "$api_url/healthz"; then
      return
    fi
    sleep 0.1
  done
  tail -20 "$logs/api.log" >&2
  fail "The backend did not start"
}

migrate() {
  (cd "$backend" && "$python" -m alembic upgrade head >"$logs/migrations.log" 2>&1) ||
    fail "Migrations failed, see $logs/migrations.log"
}

start_backend() {
  start_process api "$python" -m uvicorn app.main:app --host 127.0.0.1 --port "$api_port"
  start_process worker "$python" -m celery -A app.tasks.celery_app worker \
    --loglevel info --concurrency 1
  wait_for_api
}

restart() {
  [ -f "$database_file" ] || fail "Run scripts/verify.sh start first"
  stop_process api
  stop_process worker
  install_backend
  use_test_settings "$(cat "$database_file")"
  migrate
  start_backend
  echo "Restarted with the same data at $api_url, logs in $logs"
}

start() {
  local kind=${1:-test}
  [[ $kind == test || $kind == real ]] || fail "Choose test or real"
  stop_services
  echo "$checkout" >"$owner_file"
  install_backend
  start_postgres
  start_redis

  local database=verify_$kind
  postgres dropdb --if-exists --force "$database"
  if [ "$kind" = real ]; then
    postgres createdb --template real_source "$database" 2>/dev/null ||
      fail "There is no copy of the real database yet. Ask the owner to run copy-real."
  else
    postgres createdb "$database"
  fi

  use_test_settings "$database"
  migrate
  account "$kind" "$session_file"
  echo "$database" >"$database_file"

  start_backend
  echo "Ready with the $kind account at $api_url, logs in $logs"
}

copy_real() {
  [ -n "${DATABASE_URL:-}" ] || fail "Set DATABASE_URL to the real database"
  [ -n "${JOURNAL_ENCRYPTION_KEY:-}" ] || fail "Set JOURNAL_ENCRYPTION_KEY to the real key"
  local source_url=${DATABASE_URL/+psycopg/}
  local source_journal_key=$JOURNAL_ENCRYPTION_KEY
  [[ $source_url == postgresql://* ]] || fail "DATABASE_URL must be a PostgreSQL database"
  [[ $source_url != *:$postgres_port/* ]] || fail "DATABASE_URL already points at the copy"

  stop_services
  install_backend
  start_postgres
  postgres dropdb --if-exists --force real_incoming
  postgres createdb real_incoming
  PGOPTIONS="-c default_transaction_read_only=on" "$postgres_bin/pg_dump" \
    --dbname "$source_url" --format custom --no-owner --no-privileges \
    --exclude-table-data app_sessions \
    --exclude-table-data app_access_tokens \
    --exclude-table-data app_refresh_tokens \
    --exclude-table-data app_auth_codes \
    --exclude-table-data oauth_states \
    --exclude-table-data sensitive_action_grants |
    postgres pg_restore --dbname real_incoming --no-owner --no-privileges --exit-on-error

  use_test_settings real_incoming
  JOURNAL_ENCRYPTION_KEY="$JOURNAL_ENCRYPTION_KEY,$source_journal_key" account strip-secrets
  postgres dropdb --if-exists --force real_source
  postgres psql --quiet --dbname postgres \
    --command "ALTER DATABASE real_incoming RENAME TO real_source"
  echo "Copied. The real database was only read."
}

session_value() {
  [ -f "$session_file" ] || fail "Run scripts/verify.sh start first"
  "$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' \
    "$session_file" "$1"
}

call_api() {
  [ $# -gt 0 ] || fail "Give a path such as /dashboard/bundle"
  local path=$1 token
  shift
  token=$(session_value access_token)
  curl --silent --show-error --write-out '\nHTTP %{http_code}\n' \
    --header "Authorization: Bearer $token" "$@" "$api_url$path"
}

open_app() {
  local token user_id simulator already_booted=
  local built_app=$derived_data/Build/Products/Debug-iphonesimulator/ConceptualFitness.app
  local verify_app=$derived_data/Verify.app
  token=$(session_value access_token)
  user_id=$(session_value app_user_id)
  simulator=$(find_simulator "$simulator_name")
  [ -n "$simulator" ] || fail "No installed simulator is called $simulator_name"
  if [ -z "${HEAVY_WORK_QUEUED:-}" ]; then
    exec "$checkout/scripts/one-at-a-time.py" "$checkout/scripts/verify.sh" "$command" "$@"
  fi
  require_free_simulator "$simulator"

  xcodebuild build -quiet \
    -project "$checkout/ios/ConceptualFitness.xcodeproj" \
    -scheme ConceptualFitness \
    -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO >"$logs/build.log" 2>&1 ||
    { grep -E 'error:' "$logs/build.log" >&2; fail "The build failed, see $logs/build.log"; }

  rsync --archive --delete "$built_app/" "$verify_app/"
  plutil -replace CFBundleIdentifier -string "$bundle_id" "$verify_app/Info.plist"
  plutil -replace CFBundleDisplayName -string Verify "$verify_app/Info.plist"

  if is_booted "$simulator"; then
    already_booted=yes
  fi
  xcrun simctl bootstatus "$simulator" -b >/dev/null
  [ -n "$already_booted" ] || echo "$simulator" >"$started_simulator_file"
  xcrun simctl install "$simulator" "$verify_app"
  SIMCTL_CHILD_FITNESS_TEST_API_URL=$api_url \
    SIMCTL_CHILD_FITNESS_TEST_USER_ID=$user_id \
    SIMCTL_CHILD_FITNESS_TEST_ACCESS_TOKEN=$token \
    xcrun simctl launch --terminate-running-process "$simulator" "$bundle_id" \
    -FitnessTestSession "$@"
}

look() {
  local simulator folder app_process names request attempt unknown=0
  [ $# -gt 0 ] || set -- $all_screens
  [ -n "${HEAVY_WORK_QUEUED:-}" ] ||
    exec "$checkout/scripts/one-at-a-time.py" "$checkout/scripts/verify.sh" look "$@"

  names=$(IFS=,; echo "$*")
  app_process=$(open_app -ShowScreens "$names" -ScreensFolder "screens-$$")
  app_process=${app_process##* }
  simulator=$(find_simulator "$simulator_name")
  folder=$(xcrun simctl get_app_container "$simulator" "$bundle_id" data)/tmp/screens-$$
  rm -rf "$screenshots"
  mkdir -p "$screenshots"

  while :; do
    for attempt in {1..600}; do
      [ ! -f "$folder/request" ] || break
      kill -0 "$app_process" 2>/dev/null || fail "The app stopped"
      sleep 0.05
    done
    request=$(cat "$folder/request" 2>/dev/null) || fail "The app did not show its next screen within 30 seconds"
    case $request in
      photo\ *)
        xcrun simctl io "$simulator" screenshot "$screenshots/${request#* }.png" >/dev/null 2>&1 ||
          fail "The simulator could not take a screenshot"
        ;;
      unknown\ *)
        echo "No screen to show for ${request#* }. Choose from: $all_screens" >&2
        unknown=1
        ;;
    esac
    rm "$folder/request"
    [ "$request" != done ] || break
  done
  rm -r "$folder"
  ls "$screenshots"/*.png 2>/dev/null || true
  return "$unknown"
}

mkdir -p "$logs"
require_ownership

command=${1:-}
[ $# -eq 0 ] || shift
case $command in
  start) start "$@" ;;
  restart) restart ;;
  api) call_api "$@" ;;
  open) open_app "$@" ;;
  look) look "$@" ;;
  copy-real) copy_real ;;
  stop)
    stop_services
    stop_postgres
    stop_simulator
    ;;
  *)
    usage
    exit 1
    ;;
esac
