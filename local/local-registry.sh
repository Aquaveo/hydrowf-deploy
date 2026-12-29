#!/usr/bin/env bash
# A local image registry for the kind cluster on localhost:5001 (kind's local-registry setup). You push images
# there; the cluster's nodes pull them under the same name, and the studio reads a tool's contract from them
# (its images_dev_registry setting). A tool's image is then localhost:5001/<name>@sha256:...
# Safe to run again: it keeps the registry (starting it if stopped), and what was pushed to it, and adds only what's missing. On a
# cluster made before kind-config.yaml had containerdConfigPatches, it adds config_path to each node and
# restarts containerd there once.
set -euo pipefail
CLUSTER=${CLUSTER:-hydrowf}
NAME=kind-registry
PORT=${PORT:-5001}
# distribution (registry) 2, pinned by its multi-platform index digest
IMAGE=registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
ctx=(--context "kind-$CLUSTER")

if ! docker inspect "$NAME" >/dev/null 2>&1; then
  docker run -d --restart=always --name "$NAME" -p "127.0.0.1:$PORT:5000" "$IMAGE" >/dev/null
elif [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" != true ]; then
  docker start "$NAME" >/dev/null                 # keeps what was pushed (its volume)
fi
[ "$(docker inspect -f '{{if index .NetworkSettings.Networks "kind"}}y{{end}}' "$NAME")" = y ] \
  || docker network connect kind "$NAME"

for node in $(kind get nodes --name "$CLUSTER"); do
  # shellcheck disable=SC2016  # expanded on the node
  docker exec -e PORT="$PORT" -e NAME="$NAME" "$node" sh -euc '
    dir=/etc/containerd/certs.d/localhost:$PORT
    mkdir -p "$dir"
    printf "[host.\"http://%s:5000\"]\n" "$NAME" > "$dir/hosts.toml"
    conf=/etc/containerd/config.toml
    if ! grep -Eq "config_path *= *\"/etc/containerd/certs.d\"" "$conf"; then
      if ! grep -Eq "^version *= *2" "$conf"; then
        echo "local-registry.sh: $conf is not a version 2 config: set the CRI registry config_path to /etc/containerd/certs.d by hand" >&2
        exit 1
      fi
      if grep -Fq "[plugins.\"io.containerd.grpc.v1.cri\".registry]" "$conf"; then
        echo "local-registry.sh: $conf already has a registry table: set its config_path to /etc/containerd/certs.d by hand" >&2
        exit 1
      fi
      printf "\n[plugins.\"io.containerd.grpc.v1.cri\".registry]\n  config_path = \"/etc/containerd/certs.d\"\n" >> "$conf"
      systemctl restart containerd
      echo "== $(hostname): containerd restarted with config_path"
    fi'
done

# kind's documented way of telling tools where the cluster's local registry is (KEP-1755)
kubectl "${ctx[@]}" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:$PORT"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
YAML

cat <<MSG
Local registry: localhost:$PORT (container $NAME, on the kind network)
  docker tag <image> localhost:$PORT/<name>:<tag> && docker push localhost:$PORT/<name>:<tag>
  studio: tethys app_settings set hydrowf_studio images_dev_registry localhost:$PORT   (dev only)
MSG
