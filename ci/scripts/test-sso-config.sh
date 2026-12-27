#!/usr/bin/env bash
# SSO 配置一致性测试：realm 模板 ↔ 各应用配置。
# 仅依赖 bash/grep/awk，兼容 macOS Bash 3.2（CI 与本地等价）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/glseven-sso-config-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

REALM="$ROOT/security/keycloak/import/glseven-realm.json.tmpl"
LDIF="$ROOT/security/openldap/bootstrap/10-base-structure.ldif"
ADMIN_LDIF="$ROOT/security/openldap/bootstrap/admin-entry.ldif"
OPENLDAP_ENV="$ROOT/security/env/openldap.env"
GRAFANA_INI="$ROOT/observability/grafana/conf/config/grafana.ini"
GITLAB_RB="$ROOT/platform/gitlab/gitlab.rb"
GITLAB_ENV="$ROOT/platform/env/gitlab.env"
OBSERVABILITY_COMPOSE="$ROOT/observability/docker-compose.yml"
PLATFORM_COMPOSE="$ROOT/platform/docker-compose.yml"
SECURITY_COMPOSE="$ROOT/security/docker-compose.yml"
RABBIT_COMPOSE="$ROOT/infra/docker-compose.yml"
RABBIT_PLUGINS="$ROOT/infra/rabbitmq/enabled_plugins"
RABBIT_LDAP="$ROOT/infra/rabbitmq/conf.d/10-ldap.conf.tmpl"
RABBIT_ADVANCED="$ROOT/infra/rabbitmq/advanced.config"
README="$ROOT/README.md"

# 从 realm 模板提取指定 client 的 secret（占位符）。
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
  placeholder="$2"
  grep -q "\"clientId\"[[:space:]]*:[[:space:]]*\"$client\"" "$REALM" ||
    fail "realm missing client $client"
  secret="$(realm_secret "$client")"
  [ -n "$secret" ] || fail "realm client $client has no secret"
  [ "$secret" = "\${$placeholder}" ] ||
    fail "realm client $client secret must be \${$placeholder}, got $secret"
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
# v2 bootstrap 已建 base 与 rootDN；10-base-structure 只保留非重复的用户/组条目。
grep -q '^userPassword: {SSHA}PFBxcH6Ja8qp2fNzOZvAxB/gXx+kFzLf$' "$LDIF" ||
  fail "LDIF must preserve demo user SSHA password hash"
! grep -q 'admin123\|Demo@2026' "$LDIF" || fail "10-base-structure.ldif must not contain plaintext default passwords"
! grep -q '^dn: dc=glseven,dc=com$' "$LDIF" || fail "LDIF must not duplicate base entry"
! grep -q '^dn: cn=admin,dc=glseven,dc=com$' "$LDIF" || fail "LDIF must not duplicate rootDN entry"
# phpLDAPadmin 默认 uid 登录：admin 条目仍保留（哈希口令），使其 bind rootDN cn=admin 并具备管理权限。
[ -f "$ADMIN_LDIF" ] || fail "missing $ADMIN_LDIF"
grep -q '^dn: cn=admin,dc=glseven,dc=com$' "$ADMIN_LDIF" || fail "admin-entry.ldif must define rootDN entry"
grep -q '^uid: admin$' "$ADMIN_LDIF" || fail "admin-entry.ldif must include uid=admin for PLA uid login"
grep -qE '^userPassword: \{SSHA\}[A-Za-z0-9+/=]+$' "$ADMIN_LDIF" ||
  fail "admin-entry.ldif userPassword must be an SSHA hash"
! grep -qE '^userPassword: [^{[:space:]]' "$ADMIN_LDIF" ||
  fail "admin-entry.ldif must not contain plaintext userPassword"
! grep -q 'admin123\|Demo@2026' "$ADMIN_LDIF" || fail "admin-entry.ldif must not contain plaintext default passwords"
pass "LDAP structure"

# ---- OpenLDAP v2 compose ----
[ -f "$SECURITY_COMPOSE" ] || fail "missing $SECURITY_COMPOSE"
grep -Fq '/openldap/data:/var/lib/openldap/openldap-data' "$SECURITY_COMPOSE" ||
  fail "openldap data volume target must be /var/lib/openldap/openldap-data"
grep -Fq '/openldap/config:/etc/openldap/slapd.d' "$SECURITY_COMPOSE" ||
  fail "openldap config volume target must be /etc/openldap/slapd.d"
grep -Fq '/openldap/certs:/container/services/openldap/assets/certs:ro' "$SECURITY_COMPOSE" ||
  fail "openldap TLS certs mount missing"
grep -Fq './openldap/bootstrap:/container/services/openldap-bootstrap/assets/ldif/data/custom:ro' "$SECURITY_COMPOSE" ||
  fail "openldap custom LDIF mount missing"
grep -Fq 'OPENLDAP_BOOTSTRAP_ORGANIZATION: "glseven"' "$SECURITY_COMPOSE" ||
  fail "openldap must set OPENLDAP_BOOTSTRAP_ORGANIZATION"
grep -Fq 'OPENLDAP_BOOTSTRAP_SUFFIX: "dc=glseven,dc=com"' "$SECURITY_COMPOSE" ||
  fail "openldap must set OPENLDAP_BOOTSTRAP_SUFFIX"
grep -Fq 'OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?' "$SECURITY_COMPOSE" ||
  fail "openldap must inject data root password hash from profile"
grep -Fq 'OPENLDAP_BOOTSTRAP_CONFIG_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?' "$SECURITY_COMPOSE" ||
  fail "openldap must inject config root password hash from profile"
grep -Fq 'OPENLDAP_URLS: "ldap://:389 ldaps://:636 ldapi:///"' "$SECURITY_COMPOSE" ||
  fail "openldap must keep explicit 389/636 listener URLs"
grep -Fq 'ipv4_address: 172.18.3.1' "$SECURITY_COMPOSE" ||
  fail "openldap fixed IP missing"
for old in \
  'LDAP_SEED_INTERNAL_LDIF_PATH' \
  'LDAP_REMOVE_CONFIG_AFTER_SETUP' \
  '/var/lib/ldap' \
  '/etc/ldap/slapd.d' \
  'LDAP_ADMIN_PASSWORD: ${LDAP_ADMIN_PASSWORD:?'; do
  ! grep -Fq -- "$old" "$SECURITY_COMPOSE" || fail "openldap compose still references v1 setting: $old"
done
[ -f "$OPENLDAP_ENV" ] || fail "missing $OPENLDAP_ENV"
grep -q '^OPENLDAP_BOOTSTRAP_TLS=true$' "$OPENLDAP_ENV" ||
  fail "openldap.env must enable OPENLDAP_BOOTSTRAP_TLS for ldaps 636"
if grep -qE '^[[:space:]]*(export[[:space:]]+)?(LDAP_ORGANISATION|LDAP_DOMAIN|LDAP_ADMIN_PASSWORD)=' "$OPENLDAP_ENV"; then
  fail "openldap.env must not contain v1 or credential variables"
fi
grep -q 'ensure_openldap_tls_certs' "$ROOT/startup.sh" ||
  fail "startup.sh must generate OpenLDAP v2 self-signed TLS certs"
grep -q '"openldap/data 911"' "$ROOT/startup.sh" ||
  fail "DIR_SPECS must own openldap/data as uid 911 (v2 runs as ldap)"
grep -q '"openldap/config 911"' "$ROOT/startup.sh" ||
  fail "DIR_SPECS must own openldap/config as uid 911 (v2 runs as ldap)"
pass "openldap v2 compose"

# ---- OpenLDAP v2 TLS 自签证书生成（startup 调用，幂等） ----
mkdir -p "$tmp/bin" "$tmp/certs-vol"
cat > "$tmp/bin/openssl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_OPENSSL_LOG:?}"
out=""; key=""
while [ $# -gt 0 ]; do
  case "$1" in
    -out) out="$2"; shift 2 ;;
    -keyout) key="$2"; shift 2 ;;
    -config) cat "$2" >> "${FAKE_OPENSSL_LOG:?}"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'FAKE CERT\n' > "$out"
printf 'FAKE KEY\n' > "$key"
EOF
cat > "$tmp/bin/chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/bin/openssl" "$tmp/bin/chown"
(
  export PATH="$tmp/bin:$PATH"
  export DOCKER_VOLUME="$tmp/certs-vol"
  export FAKE_OPENSSL_LOG="$tmp/openssl.args"
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  ensure_openldap_tls_certs >/dev/null
) || fail "ensure_openldap_tls_certs must generate self-signed certs"
certs_dir="$tmp/certs-vol/openldap/certs"
for f in tls.crt tls.key ca.crt; do
  [ -s "$certs_dir/$f" ] || fail "ensure_openldap_tls_certs missing $f"
done
grep -q 'CN = openldap' "$tmp/openssl.args" ||
  fail "self-signed cert CN must be openldap"
grep -q 'FAKE CERT' "$certs_dir/ca.crt" || fail "ca.crt must copy the self-signed cert"
# 幂等：已有证书不重新生成，缺失的 ca.crt 从 tls.crt 补回
printf 'KEEP\n' > "$certs_dir/tls.crt"
rm -f "$certs_dir/ca.crt"
(
  export PATH="$tmp/bin:$PATH"
  export DOCKER_VOLUME="$tmp/certs-vol"
  export FAKE_OPENSSL_LOG="$tmp/openssl.args.second"
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  ensure_openldap_tls_certs >/dev/null
) || fail "ensure_openldap_tls_certs must be idempotent"
[ "$(cat "$certs_dir/tls.crt")" = "KEEP" ] || fail "existing OpenLDAP TLS cert must not be overwritten"
grep -q 'KEEP' "$certs_dir/ca.crt" || fail "missing ca.crt must be restored from tls.crt"
[ ! -e "$tmp/openssl.args.second" ] || fail "existing OpenLDAP TLS cert must not invoke openssl"
pass "openldap v2 TLS certs"

# ---- Keycloak realm / compose ----
[ -f "$REALM" ] || fail "missing $REALM"
grep -q '"realm"[[:space:]]*:[[:space:]]*"glseven"' "$REALM" || fail "realm name must be glseven"
! grep -q '"parentId"' "$REALM" || fail "realm components must not contain parentId (Keycloak 26 rejects it)"
grep -q '"name": "profile"' "$REALM" || fail "realm missing profile client scope"
grep -q '"name": "email"' "$REALM" || fail "realm missing email client scope"
! grep -q '"web-origins"' "$REALM" || fail "realm references undefined web-origins scope"
! grep -q '"microprofile-jwt"' "$REALM" || fail "realm references undefined microprofile-jwt scope"
[ "$(grep -c '"defaultClientScopes": \["profile", "email", "groups"\]' "$REALM")" -eq 3 ] ||
  fail "each client must default to profile/email/groups scopes"
for pair in \
  grafana:KEYCLOAK_CLIENT_SECRET_GRAFANA \
  gitlab:KEYCLOAK_CLIENT_SECRET_GITLAB \
  portainer:KEYCLOAK_CLIENT_SECRET_PORTAINER; do
  assert_client "${pair%%:*}" "${pair#*:}"
done
grep -Fq 'command: ["start-dev", "--import-realm"]' "$SECURITY_COMPOSE" ||
  fail "keycloak must start with start-dev --import-realm"
grep -q 'keycloak.glseven.local' "$SECURITY_COMPOSE" || fail "keycloak network alias missing"
grep -q 'runtime/keycloak/glseven-realm.json:/opt/keycloak/data/import/glseven-realm.json:ro' "$SECURITY_COMPOSE" || fail "realm import mount missing"
grep -q 'partial import' "$ROOT/security/keycloak/README.md" || fail "keycloak README missing partial import note"
pass "keycloak realm"

# ---- Grafana ----
grep -q '^\[server\]$' "$GRAFANA_INI" || fail "grafana [server] section missing"
grep -q '^root_url = http://grafana.glseven.local:3000/$' "$GRAFANA_INI" || fail "grafana root_url missing"
grep -q '^\[auth.generic_oauth\]$' "$GRAFANA_INI" || fail "grafana generic_oauth section missing"
grep -q '^enabled = true$' "$GRAFANA_INI" || fail "grafana generic_oauth not enabled"
grep -q '^client_id = grafana$' "$GRAFANA_INI" || fail "grafana client_id must be grafana"
grafana_secret="$(realm_secret grafana)"
! grep -q '^client_secret[[:space:]]*=' "$GRAFANA_INI" || fail "grafana.ini must not contain plaintext client_secret"
! grep -Fq "$grafana_secret" "$GRAFANA_INI" || fail "grafana.ini must not contain realm secret"
grep -Fq 'GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET: ${KEYCLOAK_CLIENT_SECRET_GRAFANA:?' "$OBSERVABILITY_COMPOSE" ||
  fail "grafana must inject OAuth client secret from profile"
grep -q '^auth_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth$' "$GRAFANA_INI" || fail "grafana auth_url"
grep -q '^token_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/token$' "$GRAFANA_INI" || fail "grafana token_url"
grep -q '^api_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/userinfo$' "$GRAFANA_INI" || fail "grafana api_url"
grep -q '^login_attribute_path = email$' "$GRAFANA_INI" || fail "grafana login_attribute_path must be email (avoid local admin collision)"
grep -q "role_attribute_path = .*glseven-admins.*GrafanaAdmin" "$GRAFANA_INI" || fail "grafana role mapping"
pass "grafana OIDC"

# ---- GitLab ----
grep -q 'omniauth_providers' "$GITLAB_RB" || fail "gitlab omniauth missing"
grep -q 'openid_connect' "$GITLAB_RB" || fail "gitlab openid_connect missing"
grep -q 'issuer: "http://keycloak.glseven.local:8080/realms/glseven"' "$GITLAB_RB" || fail "gitlab issuer"
grep -q 'identifier: "gitlab"' "$GITLAB_RB" || fail "gitlab client id"
grep -q 'scheme: "http"' "$GITLAB_RB" || fail "gitlab client scheme must be http"
grep -q 'discovery: false' "$GITLAB_RB" || fail "gitlab discovery must be false (SWD forces https)"
grep -q 'jwks_uri: "http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/certs"' "$GITLAB_RB" || fail "gitlab jwks_uri"
grep -q "secret: ENV\['GITLAB_OIDC_SECRET'\]" "$GITLAB_RB" || fail "gitlab secret 应来自 env"
gitlab_secret="$(realm_secret gitlab)"
! grep -q '^GITLAB_OIDC_SECRET=' "$GITLAB_ENV" || fail "gitlab.env must not contain plaintext GITLAB_OIDC_SECRET"
! grep -Fq "$gitlab_secret" "$GITLAB_ENV" || fail "gitlab.env must not contain realm secret"
grep -Fq 'GITLAB_OIDC_SECRET: ${KEYCLOAK_CLIENT_SECRET_GITLAB:?' "$PLATFORM_COMPOSE" ||
  fail "gitlab must inject OIDC secret from profile"
grep -q 'http://gitlab.glseven.local:8080/users/auth/openid_connect/callback' "$GITLAB_RB" || fail "gitlab redirect uri (rb)"
grep -q 'http://gitlab.glseven.local:8080/users/auth/openid_connect/callback' "$REALM" || fail "gitlab redirect uri (realm)"
pass "gitlab OIDC"

# ---- RabbitMQ ----
grep -q 'rabbitmq_auth_backend_ldap' "$RABBIT_PLUGINS" || fail "rabbitmq ldap plugin not enabled"
grep -q 'runtime/rabbitmq/10-ldap.conf:/etc/rabbitmq/conf.d/10-ldap.conf:ro' "$RABBIT_COMPOSE" || fail "rabbitmq ldap mount missing"
[ -f "$RABBIT_LDAP" ] || fail "missing $RABBIT_LDAP"
grep -q '^auth_backends\.1 = ldap$' "$RABBIT_LDAP" || fail "rabbitmq ldap must be first"
grep -q '^auth_backends\.2 = internal$' "$RABBIT_LDAP" || fail "rabbitmq internal fallback"
grep -q '^auth_ldap\.servers\.1 = openldap$' "$RABBIT_LDAP" || fail "rabbitmq ldap server"
grep -qF 'auth_ldap.user_dn_pattern = uid=${username},ou=people,dc=glseven,dc=com' "$RABBIT_LDAP" || fail "rabbitmq user dn pattern"
grep -q '^auth_ldap\.other_bind\.user_dn = cn=admin,dc=glseven,dc=com$' "$RABBIT_LDAP" || fail "rabbitmq other_bind user"
grep -Fq 'auth_ldap.other_bind.password = ${LDAP_ADMIN_PASSWORD}' "$RABBIT_LDAP" || fail "rabbitmq other_bind password must use profile placeholder"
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
grep -q '同名' "$README" || fail "README missing admin name-collision note"
pass "README runbook"

printf 'sso config tests: OK\n'
