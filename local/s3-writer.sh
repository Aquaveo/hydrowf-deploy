#!/usr/bin/env bash
# The S3 writer hydrowf-ogc issues upload keys from, copies published uploads with (POST /ogc/data/uploads,
# .../publish) and deletes data with (DELETE /ogc/data/..., /ogc/jobs/.../outputs/...): RustFS user hydrowf-writer
# with policy hydrowf-write (s3-writer-policy.json: Put, Get, Delete and multipart on uploads/<UUID>/*,
# users/<UUID>/data/* and platform/* of my-bucket, and listing only there; Delete alone on users/<UUID>/runs/*).
# An upload key is an STS session of this user narrowed to one upload prefix, so it never reaches further.
# It also gives my-bucket the uploads expiry rule: what is under uploads/ (uploads never published) goes a day
# after it was written, and multipart uploads left incomplete there a day after they began. Other lifecycle
# rules the bucket has are kept (rewritten through minio-py's model: an element it doesn't know is dropped).
# Its keys are kept in the Secret hydrowf-s3-writer (namespace argo), made once; the script prints none.
# Safe to run again: it sets the policy, the user and its secret to what they should be.
#
# Needs the S3 API on localhost:9000 (kubectl --context kind-hydrowf -n argo port-forward svc/minio 9000)
# and Docker: the user is made with minio-py's admin client in a container (RustFS speaks MinIO's admin API).
#
# Then run hydrowf-ogc with HYDROWF_S3_WRITER_ACCESS_KEY / HYDROWF_S3_WRITER_SECRET_KEY from that Secret.
set -euo pipefail
cd "$(dirname "$0")"
ctx=(--context "kind-${CLUSTER:-hydrowf}" -n argo)
S3=${S3:-localhost:9000}
MINIO_PY="minio==7.2.20"
BUCKET=my-bucket               # as in s3-writer-policy.json

secret() {                     # <secret> <key>: its value, or exit (never an empty key)
  local value
  if ! value=$(kubectl "${ctx[@]}" get secret "$1" -o "jsonpath={.data.$2}") || [ -z "$value" ]; then
    echo "s3-writer.sh: secret $1 has no $2" >&2; exit 1
  fi
  printf '%s' "$value" | base64 -d
}

if ! kubectl "${ctx[@]}" get secret hydrowf-s3-writer >/dev/null 2>&1; then
  # from stdin: the new key is never on a command line
  printf 'accesskey=hydrowf-writer\nsecretkey=%s\n' "$(python3 -c 'import secrets; print(secrets.token_urlsafe(30))')" \
    | kubectl "${ctx[@]}" create secret generic hydrowf-s3-writer --from-env-file=/dev/stdin >/dev/null
  echo "== Secret hydrowf-s3-writer: created"
fi

# Read every key first (a failure stops here), then hand them to the container by name only: docker run
# -e NAME takes the value from this environment, so no key is on a command line.
ADMIN_K=$(secret my-minio-cred accesskey); ADMIN_S=$(secret my-minio-cred secretkey)
WRITER_K=$(secret hydrowf-s3-writer accesskey); WRITER_S=$(secret hydrowf-s3-writer secretkey)
export S3 BUCKET ADMIN_K ADMIN_S WRITER_K WRITER_S

echo "== policy hydrowf-write and user hydrowf-writer on $S3"
docker run --rm --network host -v "$PWD/s3-writer-policy.json:/policy.json:ro" \
  -e S3 -e BUCKET -e ADMIN_K -e ADMIN_S -e WRITER_K -e WRITER_S \
  python:3.12-slim sh -c "pip install -q --disable-pip-version-check --root-user-action=ignore '$MINIO_PY' >/dev/null && python -I -c '
import json, os
from minio.credentials import StaticProvider
from minio.minioadmin import MinioAdmin
admin = MinioAdmin(endpoint=os.environ[\"S3\"], secure=False,
                   credentials=StaticProvider(os.environ[\"ADMIN_K\"], os.environ[\"ADMIN_S\"]))
admin.policy_add(\"hydrowf-write\", \"/policy.json\")
admin.user_add(os.environ[\"WRITER_K\"], os.environ[\"WRITER_S\"])
try:
    admin.attach_policy([\"hydrowf-write\"], user=os.environ[\"WRITER_K\"])
except Exception as err:  # RustFS answers in a cipher minio-py 7.2 cannot read; MinIO refuses a policy already
    print(\"   attach:\", type(err).__name__, \"(checked below)\")   # attached. Either way user_info decides:
info = json.loads(admin.user_info(os.environ[\"WRITER_K\"]))
assert info.get(\"policyName\") == \"hydrowf-write\" and info.get(\"status\") == \"enabled\", info
print(\"   user\", os.environ[\"WRITER_K\"], \"enabled, policy\", info[\"policyName\"])

from minio import Minio
from minio.commonconfig import ENABLED, Filter
from minio.lifecycleconfig import AbortIncompleteMultipartUpload, Expiration, LifecycleConfig, Rule
s3 = Minio(os.environ[\"S3\"], access_key=os.environ[\"ADMIN_K\"], secret_key=os.environ[\"ADMIN_S\"], secure=False)
bucket, rule_id = os.environ[\"BUCKET\"], \"uploads-expire\"
found = s3.get_bucket_lifecycle(bucket)
others = [r for r in (found.rules if found else []) if r.rule_id != rule_id]
s3.set_bucket_lifecycle(bucket, LifecycleConfig(others + [Rule(
    ENABLED, rule_filter=Filter(prefix=\"uploads/\"), rule_id=rule_id, expiration=Expiration(days=1),
    abort_incomplete_multipart_upload=AbortIncompleteMultipartUpload(days_after_initiation=1))]))
ours = [r for r in s3.get_bucket_lifecycle(bucket).rules if r.rule_id == rule_id]
assert len(ours) == 1 and ours[0].rule_filter.prefix == \"uploads/\" and ours[0].expiration.days == 1, ours
assert ours[0].abort_incomplete_multipart_upload.days_after_initiation == 1, ours
print(\"   bucket\", bucket, \"rule\", rule_id, \"(uploads/: 1 day), other rules kept:\", len(others))
'"
