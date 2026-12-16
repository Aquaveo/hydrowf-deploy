#!/usr/bin/env bash
# Runs hydrowf-ogc in Docker beside the kind cluster, with pygeoapi-config.yml: network host, on :8010 (its
# step-key vendor on :8011), as you, so it can read the files below. Replaces a container of the same name.
#
# Needs, once: up.sh, s3-reader.sh, s3-writer.sh, keycloak-ogc-client.sh, and the hydrowf-ogc image
# (docker build -t hydrowf-ogc:dev . in hydrowf-ogc). The registry must be on :8002 and Keycloak on :8080.
# Its keys go to $OUT/ogc.env (mode 600), never on a command line; it prints no key.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
CLUSTER=${CLUSTER:-hydrowf}
ctx=(--context "kind-$CLUSTER")
OUT=${OUT:-$HOME/.config/hydrowf/kind-$CLUSTER}
KEYCLOAK_OUT=${KEYCLOAK_OUT:-$HOME/.config/hydrowf/keycloak-hydrowf}
IMAGE=${IMAGE:-hydrowf-ogc:dev}
NAME=${NAME:-hydrowf-ogc}
PORT=${PORT:-8010}
VENDOR_PORT=${VENDOR_PORT:-8011}

die() { echo "run-ogc.sh: $*" >&2; exit 1; }
[ -s "$KEYCLOAK_OUT/hydrowf-ogc.secret" ] || die "no $KEYCLOAK_OUT/hydrowf-ogc.secret: run keycloak-ogc-client.sh"
docker image inspect "$IMAGE" >/dev/null 2>&1 || die "no image $IMAGE: docker build -t $IMAGE . in hydrowf-ogc"
OUT=$OUT CLUSTER=$CLUSTER "$here/vendor-access.sh" >/dev/null   # the token and CA in $OUT, fresh

secret() {   # secret <name> <key>: a key of a Secret in argo
  kubectl "${ctx[@]}" -n argo get secret "$1" -o "jsonpath={.data.$2}" | base64 -d \
    || die "no Secret argo/$1 (run ${3:-up.sh})"
}
node=$(docker inspect "$CLUSTER-control-plane" -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
gateway=$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' \
  | grep -m1 -E '^[0-9.]+$')
api=$(kubectl "${ctx[@]}" config view --minify -o 'jsonpath={.clusters[0].cluster.server}')
client_secret=$(cat "$KEYCLOAK_OUT/hydrowf-ogc.secret")
s3_key=$(secret my-minio-cred accesskey); s3_secret=$(secret my-minio-cred secretkey)
reader_key=$(secret hydrowf-s3-reader accesskey s3-reader.sh); reader_secret=$(secret hydrowf-s3-reader secretkey s3-reader.sh)
writer_key=$(secret hydrowf-s3-writer accesskey s3-writer.sh); writer_secret=$(secret hydrowf-s3-writer secretkey s3-writer.sh)

umask 077
cat > "$OUT/ogc.env" <<ENV
PORT=$PORT
VENDOR_PORT=$VENDOR_PORT
PYGEOAPI_SERVER_URL=http://localhost:$PORT/ogc
PYGEOAPI_CONFIG=/opt/hydrowf/pygeoapi-config.yml
KIND_NODE=$node
KIND_GATEWAY=$gateway
HYDROWF_OIDC_ISSUER=http://localhost:8080/realms/hydrowf
HYDROWF_OIDC_AUDIENCE=hydrowf-api
HYDROWF_OGC_CLIENT_SECRET=$client_secret
HYDROWF_K8S_API=$api
HYDROWF_K8S_TOKEN_FILE=/run/hydrowf-k8s/token
HYDROWF_K8S_CA_FILE=/run/hydrowf-k8s/ca.crt
HYDROWF_S3_ACCESS_KEY=$s3_key
HYDROWF_S3_SECRET_KEY=$s3_secret
HYDROWF_S3_READER_ACCESS_KEY=$reader_key
HYDROWF_S3_READER_SECRET_KEY=$reader_secret
HYDROWF_S3_WRITER_ACCESS_KEY=$writer_key
HYDROWF_S3_WRITER_SECRET_KEY=$writer_secret
ENV

docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --network host --user "$(id -u):$(id -g)" --env-file "$OUT/ogc.env" \
  -v "$OUT:/run/hydrowf-k8s:ro" -v "$here/pygeoapi-config.yml:/opt/hydrowf/pygeoapi-config.yml:ro" "$IMAGE" >/dev/null

for _ in $(seq 60); do
  if n=$(curl -sf "http://localhost:$PORT/ogc/processes" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["processes"]))' 2>/dev/null); then
    echo "== $NAME on http://localhost:$PORT/ogc: $n processes (from the registry on :8002)"; exit 0
  fi
  docker inspect -f '{{.State.Running}}' "$NAME" | grep -q true || { docker logs --tail 20 "$NAME" >&2; die "$NAME stopped"; }
  sleep 1
done
die "$NAME isn't answering on :$PORT (docker logs $NAME)"
