#!/usr/bin/env bash
# Deletes the local cluster, with everything in it (workflows, the S3 bucket, loaded images), STAC Browser
# and the local registry.
set -euo pipefail
CLUSTER=${CLUSTER:-hydrowf}
kind delete cluster --name "$CLUSTER"
docker rm -f hydrowf-stac-browser >/dev/null 2>&1 || true   # stac-browser.sh's container, if it runs
docker rm -fv kind-registry >/dev/null 2>&1 || true         # local-registry.sh's registry, with what was pushed
