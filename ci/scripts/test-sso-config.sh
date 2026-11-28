#!/usr/bin/env bash
# SSO 配置一致性测试：realm JSON ↔ 各应用配置。
# 仅依赖 bash/grep/awk，兼容 macOS Bash 3.2（CI 与本地等价）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

REALM="$ROOT/security/keycloak/import/glseven-realm.json"
LDIF="$ROOT/security/openldap/bootstrap/10-base-structure.ldif"
GRAFANA_INI="$ROOT/observability/grafana/conf/config/grafana.ini"
WEBUI_ENV="$ROOT/apps/env/open-webui.env"
GITLAB_COMPOSE="$ROOT/devops/docker-compose.yml"
KEYCLOAK_COMPOSE="$ROOT/security/docker-compose.yml"
RABBIT_COMPOSE="$ROOT/infra/docker-compose.yml"
RABBIT_PLUGINS="$ROOT/infra/rabbitmq/enabled_plugins"
RABBIT_LDAP="$ROOT/infra/rabbitmq/conf.d/10-ldap.conf"
RABBIT_ADVANCED="$ROOT/infra/rabbitmq/advanced.config"
README="$ROOT/README.md"

# 从 realm JSON 提取指定 client 的 secret。
# 依赖排版约定：clients 数组内每个对象的 "clientId" 与 "secret" 各占一行，且 clientId 在前。
realm_secret() {
  awk -v want="$1" '
    /"clientId"[[:space:]]*:/ {
      line=$0
      sub(/.*"clientId"[[:space:]]*:[[:space:]]*"/, "", line)
      sub(/".*/, "", line)
      cid=line
    }
    /"secret"[[:space:]]*:/ && cid==want {
      line=$0
      sub(/.*"secret"[[:space:]]*:[[:space:]]*"/, "", line)
      sub(/".*/, "", line)
      print line
      exit
    }
  ' "$REALM"
}

assert_client() {
  client="$1"
  grep -q "\"clientId\"[[:space:]]*:[[:space:]]*\"$client\"" "$REALM" ||
    fail "realm missing client $client"
  secret="$(realm_secret "$client")"
  [ -n "$secret" ] || fail "realm client $client has no secret"
  [ "${#secret}" -ge 16 ] || fail "realm client $client secret too short"
  pass "realm client $client"
}

# ---- LDAP ----
[ -f "$LDIF" ] || fail "missing $LDIF"
for dn in "ou=people,dc=glseven,dc=com" "ou=groups,dc=glseven,dc=com" \
          "uid=admin,ou=people,dc=glseven,dc=com" "uid=demo,ou=people,dc=glseven,dc=com" \
          "cn=glseven-admins,ou=groups,dc=glseven,dc=com" "cn=glseven-users,ou=groups,dc=glseven,dc=com"; do
  grep -q "^dn: $dn$" "$LDIF" || fail "LDIF missing dn: $dn"
done
grep -q '^member: uid=admin,ou=people,dc=glseven,dc=com$' "$LDIF" || fail "LDIF missing admin membership"
pass "LDAP structure"

# ---- Keycloak realm / compose ----
[ -f "$REALM" ] || fail "missing $REALM"
grep -q '"realm"[[:space:]]*:[[:space:]]*"glseven"' "$REALM" || fail "realm name must be glseven"
! grep -q '"parentId"' "$REALM" || fail "realm components must not contain parentId (Keycloak 26 rejects it)"
grep -q '"name": "profile"' "$REALM" || fail "realm missing profile client scope"
grep -q '"name": "email"' "$REALM" || fail "realm missing email client scope"
! grep -q '"web-origins"' "$REALM" || fail "realm references undefined web-origins scope"
! grep -q '"microprofile-jwt"' "$REALM" || fail "realm references undefined microprofile-jwt scope"
[ "$(grep -c '"defaultClientScopes": \["profile", "email", "groups"\]' "$REALM")" -eq 4 ] ||
  fail "each client must default to profile/email/groups scopes"
for client in grafana open-webui gitlab portainer; do
  assert_client "$client"
done
grep -q -- '--import-realm' "$KEYCLOAK_COMPOSE" || fail "keycloak must import realm"
grep -q 'keycloak.glseven.local' "$KEYCLOAK_COMPOSE" || fail "keycloak network alias missing"
grep -q '/opt/keycloak/data/import' "$KEYCLOAK_COMPOSE" || fail "realm import mount missing"
grep -q 'partial import' "$ROOT/security/keycloak/README.md" || fail "keycloak README missing partial import note"
pass "keycloak realm"

# ---- Grafana ----
grep -q '^\[server\]$' "$GRAFANA_INI" || fail "grafana [server] section missing"
grep -q '^root_url = http://grafana.glseven.local:3000/$' "$GRAFANA_INI" || fail "grafana root_url missing"
grep -q '^\[auth.generic_oauth\]$' "$GRAFANA_INI" || fail "grafana generic_oauth section missing"
grep -q '^enabled = true$' "$GRAFANA_INI" || fail "grafana generic_oauth not enabled"
grep -q '^client_id = grafana$' "$GRAFANA_INI" || fail "grafana client_id must be grafana"
grep -q "^client_secret = $(realm_secret grafana)$" "$GRAFANA_INI" || fail "grafana client_secret mismatch"
grep -q '^auth_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth$' "$GRAFANA_INI" || fail "grafana auth_url"
grep -q '^token_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/token$' "$GRAFANA_INI" || fail "grafana token_url"
grep -q '^api_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/userinfo$' "$GRAFANA_INI" || fail "grafana api_url"
grep -q '^login_attribute_path = email$' "$GRAFANA_INI" || fail "grafana login_attribute_path must be email (avoid local admin collision)"
grep -q "role_attribute_path = .*glseven-admins.*GrafanaAdmin" "$GRAFANA_INI" || fail "grafana role mapping"
pass "grafana OIDC"

# ---- Open WebUI ----
grep -q '^ENABLE_SIGNUP=false$' "$WEBUI_ENV" || fail "open-webui ENABLE_SIGNUP must be false"
grep -q '^ENABLE_OAUTH_SIGNUP=true$' "$WEBUI_ENV" || fail "open-webui ENABLE_OAUTH_SIGNUP must be true"
grep -q '^OAUTH_CLIENT_ID=open-webui$' "$WEBUI_ENV" || fail "open-webui client id"
grep -q "^OAUTH_CLIENT_SECRET=$(realm_secret open-webui)$" "$WEBUI_ENV" || fail "open-webui secret mismatch"
grep -q '^OPENID_PROVIDER_URL=http://keycloak.glseven.local:8080/realms/glseven/.well-known/openid-configuration$' "$WEBUI_ENV" || fail "open-webui discovery url"
grep -q '^OPENID_REDIRECT_URI=http://open-webui.glseven.local:8080/oauth/oidc/callback$' "$WEBUI_ENV" || fail "open-webui redirect uri"
grep -q '^WEBUI_URL=http://open-webui.glseven.local:8080$' "$WEBUI_ENV" || fail "open-webui WEBUI_URL missing"
pass "open-webui OIDC"

# ---- GitLab ----
grep -q 'omniauth_providers' "$GITLAB_COMPOSE" || fail "gitlab omniauth missing"
grep -q 'openid_connect' "$GITLAB_COMPOSE" || fail "gitlab openid_connect missing"
grep -q 'issuer: "http://keycloak.glseven.local:8080/realms/glseven"' "$GITLAB_COMPOSE" || fail "gitlab issuer"
grep -q 'identifier: "gitlab"' "$GITLAB_COMPOSE" || fail "gitlab client id"
grep -q 'scheme: "http"' "$GITLAB_COMPOSE" || fail "gitlab client scheme must be http"
grep -q 'discovery: false' "$GITLAB_COMPOSE" || fail "gitlab discovery must be false (SWD forces https)"
grep -q 'jwks_uri: "http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/certs"' "$GITLAB_COMPOSE" || fail "gitlab jwks_uri"
grep -q "secret: \"$(realm_secret gitlab)\"" "$GITLAB_COMPOSE" || fail "gitlab secret mismatch"
grep -q 'http://gitlab.glseven.local:8080/users/auth/openid_connect/callback' "$GITLAB_COMPOSE" || fail "gitlab redirect uri (compose)"
grep -q 'http://gitlab.glseven.local:8080/users/auth/openid_connect/callback' "$REALM" || fail "gitlab redirect uri (realm)"
pass "gitlab OIDC"

# ---- RabbitMQ ----
grep -q 'rabbitmq_auth_backend_ldap' "$RABBIT_PLUGINS" || fail "rabbitmq ldap plugin not enabled"
grep -q './rabbitmq/conf.d:/etc/rabbitmq/conf.d' "$RABBIT_COMPOSE" || fail "rabbitmq conf.d mount missing"
[ -f "$RABBIT_LDAP" ] || fail "missing $RABBIT_LDAP"
grep -q '^auth_backends\.1 = ldap$' "$RABBIT_LDAP" || fail "rabbitmq ldap must be first"
grep -q '^auth_backends\.2 = internal$' "$RABBIT_LDAP" || fail "rabbitmq internal fallback"
grep -q '^auth_ldap\.servers\.1 = openldap$' "$RABBIT_LDAP" || fail "rabbitmq ldap server"
grep -qF 'auth_ldap.user_dn_pattern = uid=${username},ou=people,dc=glseven,dc=com' "$RABBIT_LDAP" || fail "rabbitmq user dn pattern"
grep -q '^auth_ldap\.other_bind\.user_dn = cn=admin,dc=glseven,dc=com$' "$RABBIT_LDAP" || fail "rabbitmq other_bind user"
grep -q '^auth_ldap\.other_bind\.password = .\+$' "$RABBIT_LDAP" || fail "rabbitmq other_bind password"
[ -f "$RABBIT_ADVANCED" ] || fail "missing $RABBIT_ADVANCED"
grep -q 'tag_queries' "$RABBIT_ADVANCED" || fail "rabbitmq tag_queries missing"
grep -q 'cn=glseven-admins,ou=groups,dc=glseven,dc=com' "$RABBIT_ADVANCED" || fail "rabbitmq administrator tag group"
grep -q 'cn=glseven-users,ou=groups,dc=glseven,dc=com' "$RABBIT_ADVANCED" || fail "rabbitmq management tag group"
grep -q './rabbitmq/advanced.config:/etc/rabbitmq/advanced.config' "$RABBIT_COMPOSE" || fail "rabbitmq advanced.config mount missing"
pass "rabbitmq LDAP"

# ---- README / runbook ----
grep -q '^### 统一账号（SSO）$' "$README" || fail "README missing SSO section"
grep -q '31.100' "$README" || fail "README missing wildcard DNS note"
grep -q '^#### Portainer OAuth 配置' "$README" || fail "README missing Portainer OAuth runbook"
grep -q '^#### Nexus LDAP 配置' "$README" || fail "README missing Nexus LDAP runbook"
grep -q '提权' "$README" || fail "README missing open-webui admin promotion note"
grep -q '同名' "$README" || fail "README missing admin name-collision note"
pass "README runbook"

printf 'sso config tests: OK\n'
