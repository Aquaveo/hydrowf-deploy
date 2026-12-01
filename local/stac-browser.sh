#!/usr/bin/env bash
# STAC Browser (Radiant Earth's catalog UI) for hydrowf-ogc's STAC catalog (GET /ogc/stac): a container beside
# kind, as hydrowf-ogc is, serving the UI on localhost. The UI runs in your browser, which reads the catalog
# itself: CATALOG must be an address your browser reaches (hydrowf-ogc answers it from any origin, CORS).
# Anonymous, it shows public data; signing in isn't wired, so private data stays in /ogc/data.
# Safe to run again: it replaces the container.
set -euo pipefail
NAME=hydrowf-stac-browser
# 5.2.0 (2026-11-09), pinned by its multi-platform index digest
IMAGE=ghcr.io/radiantearth/stac-browser:5.2.0@sha256:ae93218a3b863f660aa7cc409e28d484a1b75216ed9e8c2eeb8a9d9443c0e8e1
PORT=${PORT:-8090}                                  # 8080 is the local Keycloak's
CATALOG=${CATALOG:-http://localhost:8000/ogc/stac}

docker pull -q "$IMAGE" >/dev/null
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:8080" \
  -e SB_catalogUrl="$CATALOG" -e SB_catalogTitle="hydrowf data" \
  "$IMAGE" >/dev/null
echo "STAC Browser: http://localhost:$PORT  (catalog $CATALOG)"
