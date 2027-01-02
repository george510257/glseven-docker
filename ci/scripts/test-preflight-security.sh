#!/usr/bin/env bash
# preflight 安全告警测试：必填 profile 键、弱口令/全网卡告警、SECURITY_STRICT 与 tracked 明文扫描。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../common/preflight.sh
source "$ROOT/common/preflight.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/glseven-preflight-security-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

assert_contains() {
  case "$1" in
    *"$2"*) ;;
    *) fail "$3 (missing: $2)" ;;
  esac
}

assert_not_contains() {
  case "$1" in
    *"$2"*) fail "$3 (unexpected: $2)" ;;
    *) ;;
  esac
}

required_new_keys=(
  MYSQL_ROOT_PASSWORD
  MYSQL_XXL_PASSWORD
  MYSQL_NACOS_PASSWORD
  MYSQL_KEYCLOAK_PASSWORD
  MYSQL_EXPORTER_PASSWORD
  POSTGRES_ROOT_PASSWORD
  MINIO_ROOT_USER
  MINIO_ROOT_PASSWORD
  MINIO_ATHENA_ACCESS_KEY
  MINIO_ATHENA_SECRET_KEY
  MONGO_ROOT_USERNAME
  MONGO_ROOT_PASSWORD
  MONGO_EXPRESS_USERNAME
  MONGO_EXPRESS_PASSWORD
  RABBITMQ_DEFAULT_USER
  RABBITMQ_DEFAULT_PASS
  LDAP_ADMIN_PASSWORD
  LDAP_ADMIN_PASSWORD_HASH
  NACOS_SERVICE_PASSWORD
  NACOS_AUTH_TOKEN
  NACOS_AUTH_IDENTITY_KEY
  NACOS_AUTH_IDENTITY_VALUE
  PHPLDAPADMIN_APP_KEY
  MOONTV_USERNAME
  MOONTV_PASSWORD
  OPENMAIC_POSTGRES_PASSWORD
  OPENMAIC_ACCESS_CODE
  KEYCLOAK_CLIENT_SECRET_GRAFANA
  KEYCLOAK_CLIENT_SECRET_GITLAB
  KEYCLOAK_CLIENT_SECRET_PORTAINER
  XXL_JOB_GROUP_ACCESS_TOKEN
)

assert_required_key() {
  local wanted="$1" key
  for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
    [ "$key" = "$wanted" ] && return 0
  done
  return 1
}

for key in "${required_new_keys[@]}"; do
  assert_required_key "$key" || fail "PROFILE_REQUIRED_KEYS missing $key"
done
for key in DOCKER_VOLUME DOCKER_ROOT_DIR REDIS_PASSWORD PORT_BIND_IP GRAFANA_ADMIN_PASSWORD KEYCLOAK_ADMIN_PASSWORD; do
  assert_required_key "$key" || fail "PROFILE_REQUIRED_KEYS must retain $key"
done
if assert_required_key XXL_JOB_ACCESS_TOKEN; then
  fail "PROFILE_REQUIRED_KEYS must not contain retired XXL_JOB_ACCESS_TOKEN"
fi

empty_root="$tmp/empty-root"
mkdir -p "$empty_root"

weak_profile="$tmp/.env.sit"
printf 'PORT_BIND_IP=0.0.0.0\nREDIS_PASSWORD=glseven_redis_2024\nMYSQL_ROOT_PASSWORD=root\nPOSTGRES_ROOT_PASSWORD=postgres\nOPENMAIC_POSTGRES_PASSWORD=openmaic-dev\n' > "$weak_profile"

weak_out="$(
  PROFILE_FILE="$weak_profile"
  SCRIPT_DIR="$empty_root"
  SECURITY_STRICT=0
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
)"
assert_contains "$weak_out" "WARN:" "weak profile must emit WARN"
assert_contains "$weak_out" "PORT_BIND_IP" "all-interface bind must warn on PORT_BIND_IP"
assert_contains "$weak_out" "27 个宿主端口" "all-interface bind warning must mention 27 host ports"
assert_contains "$weak_out" "REDIS_PASSWORD" "weak REDIS_PASSWORD must warn"
assert_contains "$weak_out" "MYSQL_ROOT_PASSWORD" "weak MYSQL_ROOT_PASSWORD must warn"
assert_contains "$weak_out" "POSTGRES_ROOT_PASSWORD" "weak POSTGRES_ROOT_PASSWORD must warn"
assert_contains "$weak_out" "OPENMAIC_POSTGRES_PASSWORD" "weak OPENMAIC_POSTGRES_PASSWORD must warn"
assert_contains "$weak_out" "WARN: REDIS_PASSWORD uses an insecure default value in $weak_profile" "weak warning must name key and profile"
assert_contains "$weak_out" "WARN: MYSQL_ROOT_PASSWORD uses an insecure default value in $weak_profile" "weak warning must name key and profile"
assert_not_contains "$weak_out" "glseven_redis_2024" "warning must not print REDIS_PASSWORD value"
assert_not_contains "$weak_out" "=root" "warning must not print MYSQL_ROOT_PASSWORD value"
assert_not_contains "$weak_out" "=postgres" "warning must not print POSTGRES_ROOT_PASSWORD value"
assert_not_contains "$weak_out" "openmaic-dev" "warning must not print OPENMAIC_POSTGRES_PASSWORD value"

if (
  PROFILE_FILE="$weak_profile"
  SCRIPT_DIR="$empty_root"
  SECURITY_STRICT=1
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
) >/dev/null 2>&1; then
  fail "SECURITY_STRICT=1 must fail on insecure profile"
fi

strong_profile="$tmp/.env.strong"
cat > "$strong_profile" <<'EOF'
PORT_BIND_IP=127.0.0.1
REDIS_PASSWORD=StR0ng-Red1s-Value
GRAFANA_ADMIN_PASSWORD=StR0ng-Gr4fana-Value
XXL_JOB_GROUP_ACCESS_TOKEN=StR0ng-Xxl-T0ken
KEYCLOAK_ADMIN_PASSWORD=StR0ng-Keycloak-Value
MYSQL_ROOT_PASSWORD=StR0ng-Mysql-Value
EOF

strong_out="$(
  PROFILE_FILE="$strong_profile"
  SCRIPT_DIR="$empty_root"
  SECURITY_STRICT=0
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
)"
assert_not_contains "$strong_out" "WARN:" "strong profile on loopback must not warn"
(
  PROFILE_FILE="$strong_profile"
  SCRIPT_DIR="$empty_root"
  SECURITY_STRICT=1
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
) >/dev/null || fail "SECURITY_STRICT=1 must pass on strong profile"

complete_weak="$tmp/.env.complete-weak"
{
  for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
    case "$key" in
      REDIS_PASSWORD) printf 'REDIS_PASSWORD=glseven_redis_2024\n' ;;
      *) printf '%s=nondefault-%s\n' "$key" "$key" ;;
    esac
  done
} > "$complete_weak"

complete_out="$(
  PROFILE_FILE="$complete_weak"
  SCRIPT_DIR="$empty_root"
  SECURITY_STRICT=0
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  ensure_profile_file
)" || fail "ensure_profile_file must not block weak-but-complete profile"
assert_contains "$complete_out" "WARN: REDIS_PASSWORD" "ensure_profile_file must still warn on weak password"

# tracked 明文扫描：注释行与非凭据赋值不告警；真实明文按文件告警且不打印值。
# OpenLDAP bootstrap LDIF 动态扫描：{SSHA} 哈希不误报，明文（含未来新增 LDIF）仍告警。
scan_root="$tmp/scan-root"
mkdir -p \
  "$scan_root/infra/env" \
  "$scan_root/security/env" \
  "$scan_root/platform/env" \
  "$scan_root/observability/grafana/conf/config" \
  "$scan_root/security/openldap/bootstrap"
cat > "$scan_root/infra/env/mysql.env" <<'EOF'
# WARNING: MYSQL_ROOT_PASSWORD=root
MYSQL_ROOT_PASSWORD=root
; PASSWORD=admin
EOF
cat > "$scan_root/security/env/openldap.env" <<'EOF'
LDAP_ADMIN_PASSWORD=admin
EOF
cat > "$scan_root/observability/grafana/conf/config/grafana.ini" <<'EOF'
# client_secret = dummy
client_secret = dummy-secret-value
EOF
cat > "$scan_root/platform/env/mongo-express.env" <<'EOF'
ME_CONFIG_BASICAUTH_PASSWORD=admin
EOF
cat > "$scan_root/security/openldap/bootstrap/admin-entry.ldif" <<'EOF'
userPassword: admin
# userPassword: admin
EOF
cat > "$scan_root/security/openldap/bootstrap/10-base-structure.ldif" <<'EOF'
userPassword: {SSHA}PFBxcH6Ja8qp2fNzOZvAxB/gXx+kFzLf
EOF
cat > "$scan_root/security/openldap/bootstrap/20-extra.ldif" <<'EOF'
userPassword: PlaintextFuture
EOF

scan_out="$(
  PROFILE_FILE="$strong_profile"
  SCRIPT_DIR="$scan_root"
  SECURITY_STRICT=0
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
)"
for rel in \
  infra/env/mysql.env \
  security/env/openldap.env \
  observability/grafana/conf/config/grafana.ini \
  platform/env/mongo-express.env \
  security/openldap/bootstrap/admin-entry.ldif \
  security/openldap/bootstrap/20-extra.ldif; do
  assert_contains "$scan_out" "$rel" "tracked plaintext scan must warn for $rel"
done
assert_not_contains "$scan_out" "10-base-structure.ldif" "hashed LDIF userPassword must not warn"
assert_not_contains "$scan_out" "dummy-secret-value" "tracked scan must not print values"
assert_not_contains "$scan_out" "userPassword: admin" "tracked scan must not print values"
assert_not_contains "$scan_out" "PlaintextFuture" "tracked scan must not print values"
if (
  PROFILE_FILE="$strong_profile"
  SCRIPT_DIR="$scan_root"
  SECURITY_STRICT=1
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
) >/dev/null 2>&1; then
  fail "SECURITY_STRICT=1 must fail when tracked plaintext remains"
fi

# 模拟 Task 3-6 收口后的状态：敏感文件已改名移除，保留文件只含注释/非凭据赋值
rm -f \
  "$scan_root/security/env/openldap.env" \
  "$scan_root/platform/env/mongo-express.env" \
  "$scan_root/security/openldap/bootstrap/20-extra.ldif"
cat > "$scan_root/security/openldap/bootstrap/admin-entry.ldif" <<'EOF'
# userPassword: admin
userPassword: {SSHA}T6FuVSyIUfnk3oGuDQwpTmHztqlalVa4
EOF
cat > "$scan_root/infra/env/mysql.env" <<'EOF'
# WARNING: 凭据已迁移到 profile。
# MYSQL_ROOT_PASSWORD=root
; PASSWORD=admin
EOF
cat > "$scan_root/infra/env/mongo.env" <<'EOF'
MONGO_INITDB_ROOT_USERNAME=root
EOF
mkdir -p "$scan_root/platform/env"
cat > "$scan_root/platform/env/nacos.env" <<'EOF'
NACOS_AUTH_IDENTITY_KEY=glseven-nacos-identity
MYSQL_SERVICE_DB_PARAM=characterEncoding=utf8&allowPublicKeyRetrieval=true
# NACOS_AUTH_TOKEN=old
EOF
cat > "$scan_root/observability/grafana/conf/config/grafana.ini" <<'EOF'
# client_secret = dummy
enabled = true
client_id = grafana
role_attribute_strict = false
EOF

clean_out="$(
  PROFILE_FILE="$strong_profile"
  SCRIPT_DIR="$scan_root"
  SECURITY_STRICT=0
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
)"
assert_not_contains "$clean_out" "WARN:" "clean tracked state must not warn"
(
  PROFILE_FILE="$strong_profile"
  SCRIPT_DIR="$scan_root"
  SECURITY_STRICT=1
  # shellcheck source=../../common/preflight.sh
  source "$ROOT/common/preflight.sh"
  warn_insecure_profile
) >/dev/null || fail "SECURITY_STRICT=1 must pass on clean tracked state"

printf 'preflight security tests: OK\n'
