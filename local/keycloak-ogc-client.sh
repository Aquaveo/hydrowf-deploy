#!/usr/bin/env bash
# hydrowf-ogc's own Keycloak identity, which the registry trusts to set `produced_by` (hydrowf-registry README,
# "Keycloak"): in realm $REALM of the local Keycloak container $KC_CONTAINER,
#   - client hydrowf-ogc: confidential, service account only (no browser, password or implicit flow, so nobody
#     logs in through it), with an audience mapper adding hydrowf-api to its access tokens;
#   - realm role produced-by-writer, given to its service account (service-account-hydrowf-ogc) only.
# Its secret is written to $OUT/hydrowf-ogc.secret (mode 600); the script prints no secret and no token.
# Safe to run again: each part is made only when missing, and the client's flows and the audience mapper are set every time.
#
# Needs Docker and the Keycloak container running. kcadm.sh runs inside it, logged in with the container's own
# KC_BOOTSTRAP_ADMIN_USERNAME / _PASSWORD; the password reaches kcadm as KC_CLI_PASSWORD (its environment), so
# it is on no command line, here or in the container.
set -euo pipefail
KC_CONTAINER=${KC_CONTAINER:-hydrowf-keycloak}
KC_URL=${KC_URL:-http://localhost:8080}            # Keycloak as this machine reaches it
REALM=${REALM:-hydrowf}
CLIENT=hydrowf-ogc
AUDIENCE=${AUDIENCE:-hydrowf-api}
ROLE=produced-by-writer
OUT=${OUT:-$HOME/.config/hydrowf/keycloak-$REALM}

kc() { docker exec "$KC_CONTAINER" /opt/keycloak/bin/kcadm.sh "$@"; }

docker exec "$KC_CONTAINER" sh -c 'KC_CLI_PASSWORD="$KC_BOOTSTRAP_ADMIN_PASSWORD" exec /opt/keycloak/bin/kcadm.sh \
  config credentials --server http://localhost:8080 --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" </dev/null' \
  >/dev/null
kc get "realms/$REALM" --fields realm >/dev/null \
  || { echo "keycloak-ogc-client.sh: no realm $REALM in $KC_CONTAINER" >&2; exit 1; }

flows=(-s publicClient=false -s clientAuthenticatorType=client-secret -s serviceAccountsEnabled=true
       -s standardFlowEnabled=false -s directAccessGrantsEnabled=false -s implicitFlowEnabled=false
       -s 'attributes."oauth2.device.authorization.grant.enabled"=false'
       -s 'attributes."oidc.ciba.grant.enabled"=false')
id=$(kc get clients -r "$REALM" -q "clientId=$CLIENT" --fields id --format csv --noquotes)
if [ -z "$id" ]; then
  kc create clients -r "$REALM" -s "clientId=$CLIENT" "${flows[@]}" >/dev/null
  id=$(kc get clients -r "$REALM" -q "clientId=$CLIENT" --fields id --format csv --noquotes)
  echo "== client $CLIENT: created"
else
  kc update "clients/$id" -r "$REALM" "${flows[@]}"
  echo "== client $CLIENT: flows set (service account only)"
fi

mapper=(-s "name=$AUDIENCE-audience" -s protocol=openid-connect -s protocolMapper=oidc-audience-mapper
        -s "config.\"included.client.audience\"=$AUDIENCE" -s 'config."access.token.claim"=true'
        -s 'config."id.token.claim"=false')
mid=$(kc get "clients/$id/protocol-mappers/models" -r "$REALM" --fields id,name --format csv --noquotes \
      | awk -F, -v n="$AUDIENCE-audience" '$2 == n {print $1}')
if [ -z "$mid" ]; then
  kc create "clients/$id/protocol-mappers/models" -r "$REALM" "${mapper[@]}" >/dev/null
  echo "== audience mapper $AUDIENCE-audience: created"
else                           # set again: a mapper edited by hand gets its audience and claim back
  kc update "clients/$id/protocol-mappers/models/$mid" -r "$REALM" -s "id=$mid" "${mapper[@]}"
  echo "== audience mapper $AUDIENCE-audience: set"
fi

if ! kc get "roles/$ROLE" -r "$REALM" >/dev/null 2>&1; then
  kc create roles -r "$REALM" -s "name=$ROLE" -s "description=Sets produced_by on data sources ($CLIENT only)" >/dev/null
  echo "== realm role $ROLE: created"
fi
kc add-roles -r "$REALM" --uusername "service-account-$CLIENT" --rolename "$ROLE"
echo "== $ROLE given to service-account-$CLIENT"

mkdir -p "$OUT" && chmod 700 "$OUT"
( umask 077; kc get "clients/$id/client-secret" -r "$REALM" --fields value --format csv --noquotes \
    | tr -d '\r\n' > "$OUT/$CLIENT.secret" )
chmod 600 "$OUT/$CLIENT.secret"     # umask only applies to a new file
[ -s "$OUT/$CLIENT.secret" ] || { echo "keycloak-ogc-client.sh: no secret for $CLIENT" >&2; exit 1; }

# What the registry checks (azp, aud, realm_access.roles), from one token: the claims are printed, not the token
curl -sSf "$KC_URL/realms/$REALM/protocol/openid-connect/token" -d grant_type=client_credentials \
  -d "client_id=$CLIENT" --data-urlencode "client_secret@$OUT/$CLIENT.secret" \
  | AUDIENCE="$AUDIENCE" ROLE="$ROLE" CLIENT="$CLIENT" python3 -I -c '
import base64, json, os, sys
part = json.load(sys.stdin)["access_token"].split(".")[1]
claims = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
aud = claims.get("aud") if isinstance(claims.get("aud"), list) else [claims.get("aud")]
roles = claims.get("realm_access", {}).get("roles", [])
ok = claims.get("azp") == os.environ["CLIENT"] and os.environ["AUDIENCE"] in aud and os.environ["ROLE"] in roles
print("== token: azp", claims.get("azp"), "| aud", aud, "| role", os.environ["ROLE"] in roles)
sys.exit(0 if ok else "keycloak-ogc-client.sh: the token lacks azp, audience or role")'

cat <<EOF
== done. Secret in $OUT/$CLIENT.secret (mode 600). Run
   hydrowf-registry with HYDROWF_OGC_CLIENT_ID=$CLIENT
   hydrowf-ogc with HYDROWF_OGC_CLIENT_SECRET from that file and, in its manager config, publish: {client_id: $CLIENT}
EOF
