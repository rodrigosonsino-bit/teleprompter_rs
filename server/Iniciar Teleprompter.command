#!/bin/zsh
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$APP_DIR" || exit 1

if ! lsof -i :3456 -sTCP:LISTEN >/dev/null 2>&1; then
  nohup node server.mjs > /tmp/teleprompter-server.log 2>&1 &
  sleep 1
fi

open -a "Google Chrome" "http://localhost:3456"
