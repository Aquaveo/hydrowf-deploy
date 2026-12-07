#!/usr/bin/env bash
# The Keycloak client people log in through from hydrowf-py (the Python SDK: notebooks, scripts), in realm $REALM
# of the local Keycloak container $KC_CONTAINER:
#   - client hydrowf-py: public (a notebook can't keep a secret), the device authorization grant only (the SDK
#     prints a URL and a code; the person logs in in a browser), no redirect, password, implicit or service
#     account flow;
#   - an audience mapper adding hydrowf-api to its access tokens, which hydrowf-ogc and the registry require, and
#     a group membership mapper (full group path) for the `groups` claim, which hydrowf-core's namespaces read;
#   - no realm or client roles in its tokens (full scope off: no service reads a user's roles), no microprofile-jwt
#     (a second writer of `groups`), no redirect URIs or web origins;
#   - offline tokens only when asked for (offline_access an optional scope, never a default one: a normal login
#     lasts as long as the realm's SSO session), for scripts and CI (hydrowf.auth.offline_token); the realm's
#     offline sessions end $OFFLINE_MAX s after the login however often used (90 days), and refresh tokens must
#     stay reusable (Revoke Refresh Token off), or an offline token kept in a CI secret would work only once;
#   - a consent screen: the person sees what the SDK asks for (offline access too) before it gets a token.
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
OFFLINE_MAX=${OFFLINE_MAX:-7776000}                # 90 days

kc() { docker exec "$KC_CONTAINER" /opt/keycloak/bin/kcadm.sh "$@"; }

docker exec "$KC_CONTAINER" sh -c 'KC_CLI_PASSWORD="$KC_BOOTSTRAP_ADMIN_PASSWORD" exec /opt/keycloak/bin/kcadm.sh \
  config credentials --server http://localhost:8080 --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" </dev/null' \
  >/dev/null
kc get "realms/$REALM" --fields realm >/dev/null \
  || { echo "keycloak-sdk-client.sh: no realm $REALM in $KC_CONTAINER" >&2; exit 1; }

flows=(-s publicClient=true -s consentRequired=true -s serviceAccountsEnabled=false -s standardFlowEnabled=false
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

# Scopes it must not have: microprofile-jwt (it writes realm roles into `groups` too), and offline_access as a
# default one (every login would get a token that outlives the SSO session and logout)
for kind in default optional; do
  kc get "clients/$id/$kind-client-scopes" -r "$REALM" --fields id,name --format csv --noquotes \
    | awk -F, -v kind="$kind" '$2 == "microprofile-jwt" || ($2 == "offline_access" && kind == "default") {print $1 "," $2}' \
    | while IFS=, read -r sid sname; do
        kc delete "clients/$id/$kind-client-scopes/$sid" -r "$REALM"
        echo "== $kind scope $sname: removed"
      done
done
# offline_access as an optional scope: only a login that asks for it gets an offline token
offline=$(kc get client-scopes -r "$REALM" --fields id,name --format csv --noquotes | awk -F, '$2 == "offline_access" {print $1}')
[ -n "$offline" ] || { echo "keycloak-sdk-client.sh: realm $REALM has no client scope offline_access" >&2; exit 1; }
# full scope is off: the offline_access role reaches a token only through this scope's role mapping
mapped=$(kc get "client-scopes/$offline/scope-mappings/realm" -r "$REALM" --fields name --format csv --noquotes)
grep -x offline_access >/dev/null <<<"$mapped" || {
  echo "keycloak-sdk-client.sh: scope offline_access in $REALM doesn't map the offline_access role" >&2; exit 1; }
optional=$(kc get "clients/$id/optional-client-scopes" -r "$REALM" --fields name --format csv --noquotes)
if grep -x offline_access >/dev/null <<<"$optional"; then
  echo "== optional scope offline_access: there"
else
  kc update "clients/$id/optional-client-scopes/$offline" -r "$REALM"
  echo "== optional scope offline_access: added"
fi

# Offline sessions (realm-wide): ended OFFLINE_MAX s after the login however often used (Keycloak's default: never,
# while used every 30 days); refresh tokens reusable, or a token kept in a CI secret stops after one use
kc update "realms/$REALM" -s offlineSessionMaxLifespanEnabled=true -s "offlineSessionMaxLifespan=$OFFLINE_MAX"
revoking=$(kc get "realms/$REALM" --fields revokeRefreshToken --format csv --noquotes)
[ "$revoking" = false ] || {
  echo "keycloak-sdk-client.sh: realm $REALM has Revoke Refresh Token on: an offline token would work only once" >&2
  exit 1; }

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
kc get "realms/$REALM" --fields offlineSessionIdleTimeout,offlineSessionMaxLifespan --format csv --noquotes \
  | awk -F, '{printf "== an offline token lasts: until %ss unused or %ss after its login\n", $1, $2}'

cat <<EOF
== done. hydrowf-py logs in with issuer $KC_URL/realms/$REALM and client_id $CLIENT, e.g. in
   ~/.config/hydrowf/config.toml:  issuer = "$KC_URL/realms/$REALM"  client_id = "$CLIENT"
EOF
