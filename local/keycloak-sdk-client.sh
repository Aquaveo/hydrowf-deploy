#!/usr/bin/env bash
# The Keycloak client people log in through from hydrowf-py (the Python SDK: notebooks, scripts), in realm $REALM
# of the local Keycloak container $KC_CONTAINER:
#   - client hydrowf-py: public (a notebook can't keep a secret), the device authorization grant only (the SDK
#     prints a URL and a code; the person logs in in a browser), no redirect, password, implicit or service
#     account flow;
#   - an audience mapper adding hydrowf-api to its access tokens, which hydrowf-ogc and the registry require, and
#     a group membership mapper (full group path) for the `groups` claim, which hydrowf-core's namespaces read;
#   - no realm or client roles in its tokens (full scope off: no service reads a user's roles), no offline tokens
#     (offline_access removed: a login lasts as long as the realm's SSO session), no microprofile-jwt (a second
#     writer of `groups`), no redirect URIs or web origins.
# It then starts one device authorization to check the grant answers; nobody completes it, and it prints no code.
# Safe to run again: the client is made only when missing; its settings and mappers are set every time.
#
# Needs Docker and the Keycloak container running. kcadm.sh runs inside it, logged in with the container's own
# KC_BOOTSTRAP_ADMIN_USERNAME / _PASSWORD; the password reaches kcadm as KC_CLI_PASSWORD (its environment), so
# it is on no command line, here or in the container.
set -euo pipefail
KC_CONTAINER=${KC_CONTAINER:-hydrowf-keycloak}
KC_URL=${KC_URL:-http://localhost:8080}            # Keycloak as this machine reaches it
REALM=${REALM:-hydrowf}
CLIENT=${CLIENT:-hydrowf-py}
AUDIENCE=${AUDIENCE:-hydrowf-api}

kc() { docker exec "$KC_CONTAINER" /opt/keycloak/bin/kcadm.sh "$@"; }

docker exec "$KC_CONTAINER" sh -c 'KC_CLI_PASSWORD="$KC_BOOTSTRAP_ADMIN_PASSWORD" exec /opt/keycloak/bin/kcadm.sh \
  config credentials --server http://localhost:8080 --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" </dev/null' \
  >/dev/null
kc get "realms/$REALM" --fields realm >/dev/null \
  || { echo "keycloak-sdk-client.sh: no realm $REALM in $KC_CONTAINER" >&2; exit 1; }

flows=(-s publicClient=true -s serviceAccountsEnabled=false -s standardFlowEnabled=false
       -s directAccessGrantsEnabled=false -s implicitFlowEnabled=false -s fullScopeAllowed=false
       -s 'redirectUris=[]' -s 'webOrigins=[]'
       -s 'attributes."oauth2.device.authorization.grant.enabled"=true'
       -s 'attributes."oidc.ciba.grant.enabled"=false')
id=$(kc get clients -r "$REALM" -q "clientId=$CLIENT" --fields id --format csv --noquotes)
if [ -z "$id" ]; then
  kc create clients -r "$REALM" -s "clientId=$CLIENT" -s "name=hydrowf Python SDK" "${flows[@]}" >/dev/null
  id=$(kc get clients -r "$REALM" -q "clientId=$CLIENT" --fields id --format csv --noquotes)
  echo "== client $CLIENT: created"
else
  kc update "clients/$id" -r "$REALM" "${flows[@]}"
  echo "== client $CLIENT: flows set (public, device grant only)"
fi

set_mapper() {                 # set_mapper NAME -s ...: made when missing, set again otherwise (a hand edit undone)
  local name=$1 mid; shift
  mid=$(kc get "clients/$id/protocol-mappers/models" -r "$REALM" --fields id,name --format csv --noquotes \
        | awk -F, -v n="$name" '$2 == n {print $1}')
  if [ -z "$mid" ]; then
    kc create "clients/$id/protocol-mappers/models" -r "$REALM" -s "name=$name" -s protocol=openid-connect "$@" >/dev/null
    echo "== mapper $name: created"
  else
    kc update "clients/$id/protocol-mappers/models/$mid" -r "$REALM" -s "id=$mid" -s "name=$name" \
      -s protocol=openid-connect "$@"
    echo "== mapper $name: set"
  fi
}
set_mapper "$AUDIENCE-audience" -s protocolMapper=oidc-audience-mapper \
  -s "config.\"included.client.audience\"=$AUDIENCE" -s 'config."access.token.claim"=true' \
  -s 'config."id.token.claim"=false'
set_mapper groups -s protocolMapper=oidc-group-membership-mapper -s 'config."claim.name"=groups' \
  -s 'config."full.path"=true' -s 'config."multivalued"=true' -s 'config."access.token.claim"=true' \
  -s 'config."id.token.claim"=false' -s 'config."userinfo.token.claim"=false' \
  -s 'config."introspection.token.claim"=true'

# Scopes it must not have, default or optional: offline_access (offline tokens outlive the SSO session and logout:
# 30 days unused, by Keycloak's defaults) and microprofile-jwt (it writes realm roles into `groups` too)
for kind in default optional; do
  kc get "clients/$id/$kind-client-scopes" -r "$REALM" --fields id,name --format csv --noquotes \
    | awk -F, '$2 == "offline_access" || $2 == "microprofile-jwt" {print $1 "," $2}' \
    | while IFS=, read -r sid sname; do
        kc delete "clients/$id/$kind-client-scopes/$sid" -r "$REALM"
        echo "== $kind scope $sname: removed"
      done
done

# The grant answers: a verification URL and a user code (neither printed; the device code is a polling secret)
curl -sSf "$KC_URL/realms/$REALM/protocol/openid-connect/auth/device" -d "client_id=$CLIENT" \
  | python3 -I -c '
import json, sys
answer = json.load(sys.stdin)
if not all(answer.get(k) for k in ("device_code", "user_code", "verification_uri")):
    sys.exit("keycloak-sdk-client.sh: the device grant answered without codes")
print("== device grant: answers, codes valid", answer.get("expires_in"), "s, poll every", answer.get("interval"), "s")'

# How long a login lasts: this realm's settings, as they are
kc get "realms/$REALM" --fields accessTokenLifespan,ssoSessionIdleTimeout,ssoSessionMaxLifespan --format csv \
    --noquotes | awk -F, '{printf "== a login lasts: access token %ss; refresh until %ss idle or %ss after login\n", $1, $2, $3}'

cat <<EOF
== done. hydrowf-py logs in with issuer $KC_URL/realms/$REALM and client_id $CLIENT, e.g. in
   ~/.config/hydrowf/config.toml:  issuer = "$KC_URL/realms/$REALM"  client_id = "$CLIENT"
EOF
