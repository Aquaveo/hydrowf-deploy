# Local cluster

kind + Argo Workflows v4.1.6 + [RustFS](https://github.com/rustfs/rustfs) as the S3 artifact store,
for running hydrowf pipelines on one machine. Local development only: fixed credentials, no auth.

```sh
./up.sh      # create the cluster (or update it) and wait until it's ready
./down.sh    # delete it, with everything in it
```

| What | Where |
|---|---|
| Argo UI | https://localhost:2746 (self-signed certificate, no login) |
| S3 API | http://localhost:9000, bucket `my-bucket`, `admin` / `password` |
| RustFS console | http://localhost:9001 |
| kubectl / argo context | `kind-hydrowf`, namespace `argo` |

Needs Docker, [kind](https://kind.sigs.k8s.io/), kubectl, curl, and the
[argo CLI](https://github.com/argoproj/argo-workflows/releases/tag/v4.1.6) to submit workflows.

## What's in it

- `kind-config.yaml`: one node (Kubernetes 1.37), with the UI and S3 ports mapped to localhost.
- `kustomization.yaml`: the Argo v4.1.6 quick-start (release asset, by URL; `up.sh` checks its
  sha256) with these changes: its S3 server is removed, the `argo-server` and `minio` Services
  become NodePorts, and workflow pods (service account `default`) may no longer create pods or
  workflows (see [Steps that read in place](#steps-that-read-in-place)), and the controller runs without a
  parallelism limit or retention policy (see [Argo's controller limits](#argos-controller-limits)).
- `argo-offload.yaml`: Argo's controller (service account `argo`) may create ConfigMaps in `argo`, nothing else.
  Argo hands a step its template in one environment variable; past about 128 KiB (a step with a large config) it
  stores the template in a ConfigMap the Workflow owns, deleted with it. Checked on kind: a 200 KB config and a
  60 KB config of `<` ran, and their ConfigMaps went with their workflows.
- `hydrowf-ogc.yaml`: hydrowf-ogc's service account for its step-key vendor: create TokenReviews, get
  pods in `argo`, nothing else.
- `rustfs.yaml`: RustFS on a 50 Gi volume, behind the quick-start's `minio` Service and with its
  credentials, so Argo's artifact repository works unchanged. An init container creates
  `my-bucket` (a folder in the data dir is a bucket). RustFS replaces the quick-start's MinIO
  fork: the MinIO community edition is archived, and RustFS is Apache-2.0.
- `stac-browser.sh`: STAC Browser for hydrowf-ogc's catalog, a container beside kind (see
  [STAC Browser](#stac-browser-the-catalog-ui)).
- `local-registry.sh`: an image registry beside kind on `localhost:5001`, which the nodes pull from (see
  [Local image registry](#local-image-registry-tools-from-your-own-images)).
- `pygeoapi-config.yml`, `run-ogc.sh`: hydrowf-ogc with everything below wired in, a container beside kind (see
  [Run hydrowf-ogc](#run-hydrowf-ogc)).

The bucket is on a volume, so it survives a RustFS pod restart; `down.sh` deletes it.

`up.sh` applies these files over whatever the cluster has. On a cluster it didn't make (or made from older
files), run `kubectl --context kind-hydrowf diff -k .` first: an apply that changes RustFS's volume starts it
on an empty one.

## Argo's controller limits

The quick-start's controller config limits a namespace to 10 running workflows and keeps only the newest 10
completed (3 failed) workflows. Both are wrong for hydrowf, so `kustomization.yaml` sets
`namespaceParallelism: "0"` (no limit) and removes `retentionPolicy`:

- **Kept jobs count as running.** render gives every job `artifactGC: OnWorkflowDeletion`, so a finished job
  keeps Argo's `workflows.argoproj.io/artifact-gc` finalizer until it is deleted. Argo v4.1.6 keeps any
  workflow with that finalizer in its parallelism count (`reconciliationNeeded` in
  workflow/controller/controller.go; the throttler only frees a slot when that is false, or on deletion).
  With a limit of 10, new jobs stay `Pending` ("too many workflows are already running") once 10 finished
  jobs are kept. The global `parallelism` counts the same way.
- **Retention deletes outputs.** Argo deletes workflows past `retentionPolicy`'s counts, and deleting a job
  deletes its outputs (artifact GC). Jobs are kept for render's per-job `ttlStrategy` instead (hydrowf-ogc:
  30 days, `retention`).

On EKS the same holds: leave both unset in the controller config, and limit how much runs at once with the
cluster's capacity (requests, the autoscaler's maximum), not Argo's parallelism. hydrowf-ogc has no per-user
limit on running jobs yet (its docs/ogc.md plans only a storage quota): until it has one, a single caller can
fill the cluster.

A cluster changed with `kubectl patch` before this needs `kubectl apply --server-side --force-conflicts` on the
config map once (the patch owns the field), or `up.sh` stops on a conflict.

## Run hydrowf-ogc

[pygeoapi-config.yml](pygeoapi-config.yml) is hydrowf-ogc's config for this cluster: Argo, the bucket, the
registry on `:8002` (its processes: seed it from hydrowf-tools, hydrowf-registry README "Run it locally"),
`produced_by` publishing, read and upload keys, the step-key vendor and the quota. hydrowf-ogc's own
`pygeoapi-config.yml` stays generic. Once the steps it needs are done (`up.sh`, then the sections below:
`s3-reader.sh`, `s3-writer.sh`, `keycloak-ogc-client.sh`):

```sh
(cd ../../hydrowf-ogc && docker build -t hydrowf-ogc:dev .)
./run-ogc.sh        # == hydrowf-ogc on http://localhost:8010/ogc: 52 processes (from the registry on :8002)
```

It runs the container on the host network, as you (the token `vendor-access.sh` writes is yours alone), with the
kind node's and gateway's addresses in `KIND_NODE` and `KIND_GATEWAY`, which the config's `${...}` read, so a
recreated cluster needs nothing edited. Its keys go to `~/.config/hydrowf/kind-hydrowf/ogc.env` (mode 600),
never on a command line. Run it again after rebuilding the image or recreating the cluster; it replaces the
container. `IMAGE`, `NAME`, `PORT` and `VENDOR_PORT` change the defaults (`hydrowf-ogc:dev`, `hydrowf-ogc`, 8010,
8011). pygeoapi expands `${...}` only in plain (unquoted) values, so keep those unquoted when editing.

## Running hydrowf pipelines

Images that are only local have to be loaded into the node, and pipeline inputs go in the bucket:

```sh
kind load docker-image --name hydrowf hydrowf/ngiab-preprocess:4.9.5.dev2-02c4145 \
  hydrowf/ngiab-calibrate:0.2.0 hydrowf/ngiab-to-cng:0.1.0
export AWS_ACCESS_KEY_ID=admin AWS_SECRET_ACCESS_KEY=password AWS_DEFAULT_REGION=us-east-1
aws --endpoint-url http://localhost:9000 s3 cp conus_nextgen.gpkg s3://my-bucket/hydrofabric/v2.2/
aws --endpoint-url http://localhost:9000 s3 cp conus_igraph_network.gpickle s3://my-bucket/hydrofabric/v2.2/
```

Then render and submit a pipeline with hydrowf-core (`hydrowf_core.adapters.argo.render`,
`ArgoRuntime`, see its README).

### Hosted hydrofabric

Pipelines from `hydrowf/ngiab-simulation@0.12.0` on cut the basin in a cacheable step (`ngiab-subset`): a run reuses
a published basin only when its hydrofabric has a key, which it has as data the platform hosts. Hosted data lives
under `platform/<ns>/<name>/<version>/`, so copy the files there (in the bucket, no download) and seed
[platform-data.yaml](platform-data.yaml) into the registry (as the entries, `python -m hydrowf_registry.seed`). Seed
it after hydrowf-tools' dev seed (its README, "The dev seed"), whose `nextgen/entries.yaml` holds the hydrofabric
datatypes these entries follow:

```sh
aws --endpoint-url http://localhost:9000 s3 cp s3://my-bucket/hydrofabric/v2.2/conus_nextgen.gpkg \
  s3://my-bucket/platform/hydrowf/conus-hydrofabric-gpkg/2.2.0/conus_nextgen.gpkg
aws --endpoint-url http://localhost:9000 s3 cp s3://my-bucket/hydrofabric/v2.2/conus_igraph_network.gpickle \
  s3://my-bucket/platform/hydrowf/conus-hydrofabric-graph/2.2.0/conus_igraph_network.gpickle
```

Then give runs `s3://my-bucket/platform/hydrowf/conus-hydrofabric-gpkg/2.2.0/conus_nextgen.gpkg` (and the graph), or
pick the data in a studio graph. Checked on kind 2026-12-14: a second run with the same feature showed `subset` as
`cached` once the first run's basin was published.

## Smoke test

```sh
argo submit -n argo --watch https://raw.githubusercontent.com/argoproj/argo-workflows/v4.1.6/examples/artifact-passing.yaml
```

## Read keys for job outputs (hydrowf-ogc `GET /ogc/jobs/{id}/credentials`)

hydrowf-ogc hands a job's owner short-lived keys that may only read that job's outputs (S3 STS
`AssumeRole` with a session policy). Their parent must be a read-only identity, never the admin key:

```bash
kubectl --context kind-hydrowf -n argo port-forward svc/minio 9000:9000 &
./s3-reader.sh        # user hydrowf-reader, policy hydrowf-read (s3-reader-policy.json), Secret hydrowf-s3-reader
```

Then run hydrowf-ogc with `HYDROWF_S3_READER_ACCESS_KEY` / `HYDROWF_S3_READER_SECRET_KEY` from the Secret
`hydrowf-s3-reader`, `HYDROWF_STS_ENDPOINT=http://localhost:9000`, and a `credentials: {role_arn:
arn:aws:iam::0:role/hydrowf-reader}` section in its manager config (RustFS takes any ARN). The script is
safe to run again and prints no keys.

**On EKS** there is no reader user: hydrowf-ogc's pod has an IAM role (EKS Pod Identity or IRSA) allowed to
`sts:AssumeRole` a role `hydrowf-reader`, and `credentials.role_arn` names that role.
- `hydrowf-reader`'s permissions: `s3:GetObject` on `arn:aws:s3:::<bucket>/*` and `s3:ListBucket` on the
  bucket, nothing else (as `s3-reader-policy.json`). The session policy hydrowf-ogc adds narrows it to one
  job's outputs.
- Its trust policy names only hydrowf-ogc's role. With EKS Pod Identity the pod's session carries tags;
  check whether chaining into `hydrowf-reader` needs `sts:TagSession` in that trust policy too.
- Role chaining caps a session at 1 hour, so `credentials.duration` is 900 to 3600 (default 900).
- Sessions can't call GetBucketLocation: set `credentials.region` to the bucket's region (readers pass it).
- Not verified on AWS yet: a read of a missing key may answer 403 rather than 404 (hydrowf-ogc docs/ogc.md,
  Known gaps). Test a sparse Zarr before relying on it.

## Upload keys and sealed copies (hydrowf-ogc `POST /ogc/data/uploads`)

hydrowf-ogc hands a user short-lived keys that may only write one upload prefix
(`uploads/<sub>/<upload id>/`), and at the seal copies the upload to `users/<sub>/data/…` or
`platform/…` itself. Both need a writer identity, never the admin key:

```bash
kubectl --context kind-hydrowf -n argo port-forward svc/minio 9000:9000 &
./s3-writer.sh        # user hydrowf-writer, policy hydrowf-write (s3-writer-policy.json), Secret hydrowf-s3-writer,
                      # and my-bucket's uploads expiry rule
```

Then run hydrowf-ogc with `HYDROWF_S3_WRITER_ACCESS_KEY` / `HYDROWF_S3_WRITER_SECRET_KEY` from the Secret
`hydrowf-s3-writer`, `HYDROWF_STS_ENDPOINT=http://localhost:9000` (as for read keys) and an
`uploads: {role_arn: arn:aws:iam::0:role/hydrowf-writer}` section in its manager config (that section comes
with hydrowf-ogc's uploads). The writer may write, read and delete only `uploads/<sub>/…`,
`users/<sub>/data/…` and `platform/…`, and list only there. Job outputs under `users/<sub>/runs/`, which Argo
writes, it may only delete (a withdrawn kept output, or one its owner deletes unpublished): never read, write or
list them; hydrowf-ogc lists them with the reader. An upload key is an STS session of the writer narrowed to its prefix, so what it may do is the
intersection of both policies, and it can't read or write a sealed copy (no key covers `data/` or
`platform/`). Checked on kind: put, multipart, get and list in the upload prefix allowed; another upload,
`data/`, `platform/`, the user's whole space and delete refused; the writer copies a multipart object intact.

- The policy pins `<sub>` to a UUID's shape (`users/????????-????-????-????-????????????/data/*`): IAM's `*`
  spans `/`, so `users/*/data/*` would also match a `data` folder anywhere inside a job output
  (`users/<sub>/runs/<job>/fim/depth/data/x.tif`). Each `?` is one character (`/` too), so `/data/` must
  begin at the key's 42nd character: for a UUID sub that is the third segment, where a run has
  `/runs/`, and no other owner's `runs/` key reaches it while subs carry no `/` and job ids are UUIDs. Keycloak's user ids are UUIDs; a sub of another
  shape simply can't upload. Checked on kind: run outputs with `data` or `uploads` segments, listing a job, and
  a non-UUID sub refused.
- **Uploads expire.** Uploads in progress live outside `users/` so that one prefix rule covers them: the bucket's
  lifecycle rule `uploads-expire` deletes what is under `uploads/` at least a day after it was written (S3
  counts days from the next midnight UTC, so 1 to 2 days), and aborts multipart uploads left incomplete there
  after a day as well. A published upload was copied to `data/` or
  `platform/` already, which no rule touches. (A rule under `users/` would need every upload object tagged, and
  nothing makes an S3 client tag, or a part upload carry, one.) `s3-writer.sh` sets it, keeping any other rule the
  bucket has (rewritten through minio-py 7.2's model: an element it doesn't know would be dropped). Checked on kind (RustFS 1.0.5): it is stored, and objects an upload key writes, multipart
  included, carry its `expiry-date`; a `data/` object doesn't. Expired objects are deleted in the background
  (as on S3), so they may outlive their date a little; the deletion itself hasn't been watched on kind yet.
  A bucket used before this layout may hold uploads under `users/<sub>/uploads/`: the writer may no longer
  delete them and no rule expires them, so delete them once with the admin key.

- **Browser uploads (CORS).** hydrowf-studio's page writes uploads straight to S3 with the keys /ogc hands it, so
  the bucket answers that page's preflights: `s3-writer.sh` sets the CORS rule `studio-uploads` (origins from
  `STUDIO_ORIGINS`, space-separated, default `http://localhost:8000`; PUT, POST, GET, HEAD, and DELETE to abort a
  failed multipart upload; any header; `ETag` exposed, which multipart uploads read), keeping the bucket's other CORS rules. CORS only lets that page ask:
  what a request may do is still the upload keys' policy. Checked on kind (RustFS 1.0.5): the rule is stored with
  its ID; a preflight from a listed origin is 200 with `Access-Control-Allow-Origin`, from another 403.
- **Catalog reads (CORS).** STAC Browser draws a COG asset by reading ranges of it from its own page, through
  /ogc's redirect to a presigned GET. `s3-writer.sh` also sets the CORS rule `catalog-reads`: any origin, GET and
  HEAD only, any header (a `Range`), and `Content-Range`, `Accept-Ranges`, `Content-Length` and `ETag` exposed.
  It lets a page read only what it already holds a presigned URL for; it allows no writes.

`CLUSTER`, `S3` and `STUDIO_ORIGINS` override the cluster name, the S3 address and the studio's origins. The script
is safe to run again and prints no keys.

**On EKS** there is no writer user: hydrowf-ogc's pod role may `sts:AssumeRole` a role `hydrowf-writer`
(permissions as `s3-writer-policy.json`, trust policy naming only hydrowf-ogc's role, `sts:TagSession` if Pod
Identity needs it), and `uploads.role_arn` names it. The sealed copy is made with that role too. Give the bucket the same
expiry rule (prefix `uploads/`, `Expiration` 1 day, `AbortIncompleteMultipartUpload` 1 day), for example with
`aws s3api put-bucket-lifecycle-configuration`, merged with the bucket's other rules: the call replaces them all. The
same for the CORS rule (`aws s3api put-bucket-cors`, the studio portal's origin): S3 takes it as kind does.

## hydrowf-ogc's Keycloak client (`produced_by`)

The registry lets only hydrowf-ogc set `produced_by` on a data source: a token of client `hydrowf-ogc`
(`azp`) carrying the realm role `produced-by-writer`, sent beside the user's (hydrowf-registry README,
"Keycloak"). In the local Keycloak container (default `hydrowf-keycloak`, realm `hydrowf`):

```bash
./keycloak-ogc-client.sh   # client hydrowf-ogc (service account only, hydrowf-api audience), role produced-by-writer
```

It writes the client's secret to `~/.config/hydrowf/keycloak-hydrowf/hydrowf-ogc.secret` (mode 600),
checks one token's `azp`, `aud` and roles, and prints neither. Run the registry with
`HYDROWF_OGC_CLIENT_ID=hydrowf-ogc`, and hydrowf-ogc with `HYDROWF_OGC_CLIENT_SECRET` from that file and
`publish: {client_id: hydrowf-ogc}` in its manager config. `KC_CONTAINER`, `KC_URL`, `REALM`, `AUDIENCE`
and `OUT` override the defaults. The admin password reaches kcadm through its environment
(`KC_CLI_PASSWORD`), never a command line. Safe to run again. On the cluster's Keycloak the same client and role are made in the
realm's configuration; the role must go to that service account only, never to a user or group.

## hydrowf-py's Keycloak client (notebook and script login)

People log in from [hydrowf-py](https://github.com/Aquaveo/hydrowf-py), the Python SDK, with the device
authorization grant: the SDK prints a URL and a code, the person logs in in a browser, and the SDK gets their
tokens. A notebook can't keep a secret, so the client is public.

```bash
./keycloak-sdk-client.sh   # client hydrowf-py (public, device grant only, hydrowf-api audience, groups)
```

The device grant is the client's only flow: no browser redirect, password, implicit or service account flow.
Its access tokens carry `hydrowf-api` in `aud`, which hydrowf-ogc and the registry require, and the user's
groups (full path) in `groups`, which hydrowf-core's namespaces read; no realm or client roles (no service reads
a user's), and no `microprofile-jwt` scope (a second writer of `groups`). A login lasts as long as the realm's
SSO session, whose settings the script prints (Keycloak's defaults: access tokens 5 minutes, the refresh token
until 30 minutes idle or 10 hours after the login). The client asks for consent: the person sees what the SDK
asks for before it gets a token.

Scripts and CI, which nobody watches, use an offline token instead: a person gets one once
(`hydrowf.auth.offline_token`), and the script exchanges it for access tokens. `offline_access` is an optional
scope, never a default one, so only a login that asks for it gets one. The script sets the realm's offline
sessions to end 90 days after their login however often used (`OFFLINE_MAX`, seconds; Keycloak's default
never ends one used every 30 days; realm-wide), and stops if the realm revokes refresh tokens on use, which
would make an offline token kept in a CI secret work only once. A person ends one in Keycloak's account console
(Applications), or with `RefreshToken(...).revoke()`.

The script starts one device authorization to check the grant answers, and prints no code. `KC_CONTAINER`,
`KC_URL`, `REALM`, `CLIENT`, `AUDIENCE` and `OFFLINE_MAX` override the defaults.
Safe to run again. hydrowf-py then logs in with `issuer = "http://localhost:8080/realms/hydrowf"` and
`client_id = "hydrowf-py"` (a profile in `~/.config/hydrowf/config.toml`). On the cluster's Keycloak the same
client is made in the realm's configuration.

## STAC Browser (the catalog UI)

hydrowf-ogc serves a STAC catalog at `/ogc/stac` (its docs/ogc.md, "The STAC catalog"). Radiant Earth's
[STAC Browser](https://github.com/radiantearth/stac-browser) is its UI, a container beside kind as hydrowf-ogc
is:

```bash
./stac-browser.sh                                          # http://localhost:8090, the catalog at :8000/ogc/stac
CATALOG=http://localhost:8010/ogc/stac PORT=8091 ./stac-browser.sh     # hydrowf-ogc elsewhere
```

- The UI runs in your browser, which reads the catalog itself: `CATALOG` is an address your browser reaches, not
  one the container does. hydrowf-ogc answers `/ogc/stac` from any origin (CORS, preflights included).
- Image 5.2.0, pinned by digest. Port 8090 by default: 8080 is the local Keycloak's.
- Anonymous: it shows public data. Signing in isn't wired, so a user's private data stays in `/ogc/data`.
- `down.sh` removes the container with the cluster. The script is safe to run again (it replaces it).

Checked: STAC Browser rendered a catalog seeded from hydrowf-ogc's `entries.yaml` in a headless Chromium
(Playwright): the NWM forcing collection, and its Item with the CONUS footprint, the 1979-2023 period, the S3
asset and the hydrowf properties, with no console errors.

## Local image registry (tools from your own images)

A tool added in the studio from its image (Library → Add a tool) is pinned to its registry's digest. To try one
without pushing anywhere public, run a registry beside kind on `localhost:5001` (kind's
[local-registry setup](https://kind.sigs.k8s.io/docs/user/local-registry/)):

```bash
./local-registry.sh                                                   # registry:2 as container kind-registry
docker tag ngen-owp-only:0.1.1 localhost:5001/ngen-owp-only:0.1.1
docker push localhost:5001/ngen-owp-only:0.1.1
```

- **Pulling:** the cluster's nodes pull `localhost:5001/<name>` from the `kind-registry` container over the kind
  network.
  - `kind-config.yaml` turns on containerd's `config_path`, and the script writes `hosts.toml` for
    `localhost:5001` on each node.
  - On a cluster made before that patch, the script adds `config_path` and restarts containerd once.
  - It stops, without restarting containerd, on a node whose `config.toml` isn't version 2 or already has a
    registry table but no `config_path`: set it by hand there.
- **The studio:** reads the image's label through its dev-only `images_dev_registry` setting (`localhost:5001`),
  the one registry it reads over plain http on a private address. The tool's image is then
  `localhost:5001/<name>@sha256:…`, which hydrowf-core accepts since cd14c20.
- **Running it again** keeps the registry and what was pushed to it, and adds only what's missing. It also
  publishes kind's `local-registry-hosting` ConfigMap. `down.sh` removes the registry with the cluster.
- **No auth:** the host side listens on `127.0.0.1` only, but any pod or container on the kind network can push to
  `kind-registry:5000` and move a tag. A tool's digest pin still names the exact image it ran. Dev only.

Checked:
- **This cluster:** a tool added this way from `ngen-owp-only` ran as an Argo step. Its output equalled the same
  image's run as `hydrowf/ngen-run-owp@0.1.1`.
- **Fresh clusters:** a first pull from `localhost:5001`, both with and without the kind-config patch.

## Steps that read in place (hydrowf-ogc's step-key vendor)

A step whose dataset port reads the bucket in place (a job output or managed data) gets one-hour read keys for
exactly what it reads: its init container sends the pod's projected token (audience `hydrowf-vendor`) to
hydrowf-ogc's internal port 8001, which checks it with a TokenReview and reads the pod (hydrowf-ogc docs/ogc.md,
"Steps that read in place"). `hydrowf-ogc.yaml` gives hydrowf-ogc those two rights. hydrowf-ogc runs in Docker
beside kind, so it takes that account's token from a file:

```bash
./vendor-access.sh    # writes the token and the cluster CA to ~/.config/hydrowf/kind-hydrowf (mode 600), prints no token
```

It prints the rest: run hydrowf-ogc with `--network host --user "$(id -u)"`, that folder mounted, and the
`HYDROWF_K8S_API` / `HYDROWF_K8S_TOKEN_FILE` / `HYDROWF_K8S_CA_FILE` settings; and add `credentials.steps` to
its manager config. Step pods reach it at the kind network's gateway (`http://172.18.0.1:8001/step-keys` on a
default Docker setup); the tools reach RustFS at `http://minio.argo.svc.cluster.local:9000`. The vendor
listens on every interface of this machine, but answers only tokens the cluster signed for a running step.

**What it relies on.** The vendor trusts the workflow's record of what each step reads, and that the pod asking
is the one Argo made for the step. So only hydrowf-ogc may create workflows (through Argo), and nothing in the
workflows' namespace but Argo's controller may create pods, `pods/exec` or service-account tokens. Workflow pods
run as `default`, which the quick-start lets create pods and workflows; `kustomization.yaml` removes those
bindings, and agent's (`up.sh` also deletes them from older clusters). What `default` may still do:

```bash
kubectl --context kind-hydrowf auth can-i --list -n argo --as system:serviceaccount:argo:default
# workflowtaskresults create/patch (executor), workflowartifactgctasks (artifactgc)
```

Executor's task results let a tool write another step's output parameters and artifact keys (Argo's own
limit); that doesn't reach the vendor, whose keys come only from what render recorded at submission.

**On kind the boundary doesn't hold, by design of a development cluster:** argo-server runs in `server` auth
mode, so any pod can submit workflows through `https://argo-server.argo:2746` with no token, and RustFS's admin
key is the published `admin` / `password`. Use it to test the mechanism, not the isolation.

**On EKS** hydrowf-ogc runs in a pod with its own service account and uses its mounted token (no
`HYDROWF_K8S_*`, no token Secret):
- Bind that account the same rights as `hydrowf-ogc.yaml` (create TokenReviews cluster-wide, get pods and
  pods/log in the workflows' namespace); it creates nothing else through the Kubernetes API. Workflows are submitted through
  argo-server with `HYDROWF_ARGO_TOKEN`: the identity behind it is the one that may create workflows, and only
  hydrowf-ogc holds it.
- argo-server runs in `client` or `sso` auth mode (never `server`), and a NetworkPolicy lets only hydrowf-ogc
  reach its port 2746.
- The workflows' service account gets the executor and artifactgc rights only. Check it with
  `kubectl auth can-i --list` as above.
- The artifact repository's S3 credentials are not readable by tools (no `get secrets` in that namespace for
  the workflows' account), and the workflows' service account has no IAM role (IRSA or Pod Identity) that
  reaches the bucket: every container in a pod shares that role, the tool's included. Give Argo's artifact
  repository a key in a Secret instead, which Argo hands only to its own containers.
- `vendor_url` is `http://<hydrowf-ogc Service>.<namespace>.svc:8001/step-keys`. The ingress routes port 8000
  only, and a NetworkPolicy keeps 8001 for the workflows' namespace. With the Amazon VPC CNI, policies are
  enforced only once its network policy support is turned on.
- The port-8000 rule below assumes an in-cluster ingress controller. With the AWS Load Balancer Controller in IP
  target mode, traffic comes from the load balancer's addresses, not from a namespace: allow its subnets with
  an `ipBlock` instead.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: hydrowf-ogc, namespace: <hydrowf-ogc's namespace>}
spec:
  podSelector: {matchLabels: {app: hydrowf-ogc}}
  policyTypes: [Ingress]
  ingress:
    - ports: [{port: 8000}]                      # the public API, through the ingress
      from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: <ingress namespace>}}}]
    - ports: [{port: 8001}]                      # the step-key vendor: step pods only
      from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: argo}}}]
```
