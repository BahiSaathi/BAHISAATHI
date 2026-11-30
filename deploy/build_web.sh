#!/usr/bin/env sh
# Rebuild the Flutter web app into deploy/web (served by docker compose's `web`).
# An empty API base means "same origin": nginx proxies /v1 to the backend.
set -e
cd "$(dirname "$0")/../app"
flutter build web --release --dart-define=BAHI_API_BASE_URL=
rm -rf ../deploy/web
cp -r build/web ../deploy/web
echo "deploy/web updated"
