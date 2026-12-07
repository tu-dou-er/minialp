#!/bin/sh
set -eu

echo "Starting Alpine minimal container..."
echo "Alpine: $(cat /etc/alpine-release)"
echo "Python: $(python3 --version)"
echo "Listening on 0.0.0.0:${PORT:-8080}"

exec python3 /app/server.py
