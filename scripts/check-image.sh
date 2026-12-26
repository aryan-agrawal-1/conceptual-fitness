#!/usr/bin/env bash
# Builds the backend image and checks that the API and worker code load in it.
set -euo pipefail

backend=$(cd "$(dirname "$0")/../backend" && pwd)
image=conceptual-fitness-backend:check

docker build --tag "$image" "$backend"

container=$(docker run --detach --publish 127.0.0.1::8000 \
  --env GOOGLE_HEALTH_CLIENT_ID=check \
  --env GOOGLE_HEALTH_CLIENT_SECRET=check \
  --env GOOGLE_HEALTH_REDIRECT_URI=http://localhost:8000/auth/google/callback \
  --env TOKEN_ENCRYPTION_KEY=check \
  --env JOURNAL_ENCRYPTION_KEY=check \
  --env SESSION_SECRET_KEY=check \
  "$image")
trap 'docker rm --force "$container" >/dev/null' EXIT

address=$(docker port "$container" 8000/tcp || true)
for _ in {1..30}; do
  if [ -n "$address" ] && curl --fail --silent --max-time 2 "http://$address/healthz"; then
    echo
    docker exec "$container" python -c \
      "from app.tasks.celery_app import celery_app; celery_app.loader.import_default_modules()"
    echo "Docker image works"
    exit 0
  fi
  sleep 1
done

echo "The API did not start in the Docker image" >&2
docker logs "$container" >&2
exit 1
