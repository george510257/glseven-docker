#!/usr/bin/env bash
# 凭据收口测试：tracked 文件无明文、compose 从 profile 注入、RabbitMQ LDAP 运行时渲染。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/glseven-credential-config-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# ---- env 文件不含明文凭据，WARNING 指向 profile ----
for rel in infra/env/mysql.env infra/env/mongo.env infra/env/rabbitmq.env; do
  [ -f "$ROOT/$rel" ] || fail "missing $rel"
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_]*(PASSWORD|PASS)[A-Za-z0-9_]*=[[:space:]]*[^[:space:]]' "$ROOT/$rel"; then
    fail "$rel must not contain plaintext credentials"
  fi
  grep -qE '^# WARNING.*profile' "$ROOT/$rel" || fail "$rel WARNING must point to profile"
done

# ---- MySQL init：SQL 脚本化，不再有 init.sql ----
INIT_DIR="$ROOT/infra/mysql/docker-entrypoint-initdb.d"
[ ! -e "$INIT_DIR/init.sql" ] || fail "init.sql must be removed"
[ -f "$INIT_DIR/10-create-users.sh" ] || fail "missing 10-create-users.sh"
[ -x "$INIT_DIR/10-create-users.sh" ] || fail "10-create-users.sh must be executable"

mkdir -p "$tmp/bin"
cat > "$tmp/bin/mysql" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_MYSQL_LOG"
cat >> "$FAKE_MYSQL_SQL"
EOF
chmod +x "$tmp/bin/mysql"

mysql_root='root&p@ss/1'
mysql_xxl="xxl'secret&1"
mysql_nacos='nacos\secret@1'
mysql_keycloak='keycloak#secret%1'
mysql_exporter='exporter$secret1'
(
  export PATH="$tmp/bin:$PATH"
  export FAKE_MYSQL_LOG="$tmp/mysql.args" FAKE_MYSQL_SQL="$tmp/mysql.sql"
  export MYSQL_ROOT_PASSWORD="$mysql_root"
  export MYSQL_XXL_PASSWORD="$mysql_xxl"
  export MYSQL_NACOS_PASSWORD="$mysql_nacos"
  export MYSQL_KEYCLOAK_PASSWORD="$mysql_keycloak"
  export MYSQL_EXPORTER_PASSWORD="$mysql_exporter"
  bash "$INIT_DIR/10-create-users.sh"
) || fail "10-create-users.sh failed with fake mysql"

mysql_args="$(cat "$tmp/mysql.args")"
mysql_sql="$(cat "$tmp/mysql.sql")"
assert_contains "$mysql_args" "-uroot" "10-create-users.sh must connect as root"
assert_contains "$mysql_args" "-p$mysql_root" "10-create-users.sh must use MYSQL_ROOT_PASSWORD"
assert_contains "$mysql_sql" "create database \`xxl_job\` character set 'utf8mb4' collate 'utf8mb4_general_ci'" "xxl_job database"
assert_contains "$mysql_sql" "create user \`xxl_job\`@\`%\` identified with caching_sha2_password by 'xxl''secret&1'" "xxl_job user"
assert_contains "$mysql_sql" "grant all privileges on \`xxl_job\`.* to \`xxl_job\`@\`%\`;" "xxl_job grant"
assert_contains "$mysql_sql" "create database \`nacos_devtest\` character set 'utf8mb4' collate 'utf8mb4_general_ci'" "nacos database"
backslash='\'
assert_contains "$mysql_sql" "create user \`nacos\`@\`%\` identified with caching_sha2_password by 'nacos${backslash}${backslash}secret@1'" "nacos user"
assert_contains "$mysql_sql" "grant all privileges on \`nacos_devtest\`.* to \`nacos\`@\`%\`;" "nacos grant"
assert_contains "$mysql_sql" "create database \`keycloak\` character set 'utf8mb4' collate 'utf8mb4_unicode_ci'" "keycloak database"
assert_contains "$mysql_sql" "create user \`keycloak\`@\`%\` identified with caching_sha2_password by '$mysql_keycloak'" "keycloak user"
assert_contains "$mysql_sql" "grant all privileges on \`keycloak\`.* to \`keycloak\`@\`%\`;" "keycloak grant"
assert_contains "$mysql_sql" "create user \`exporter\`@\`%\` identified with caching_sha2_password by '$mysql_exporter'" "exporter user"
assert_contains "$mysql_sql" "grant process, replication client, select on *.* to \`exporter\`@\`%\`;" "exporter grant"
assert_contains "$mysql_sql" "flush privileges;" "flush privileges"

if (
  export PATH="$tmp/bin:$PATH"
  export FAKE_MYSQL_LOG="$tmp/mysql-missing.args" FAKE_MYSQL_SQL="$tmp/mysql-missing.sql"
  export MYSQL_ROOT_PASSWORD="$mysql_root"
  export MYSQL_XXL_PASSWORD="$mysql_xxl"
  export MYSQL_NACOS_PASSWORD="$mysql_nacos"
  export MYSQL_KEYCLOAK_PASSWORD="$mysql_keycloak"
  unset MYSQL_EXPORTER_PASSWORD
  bash "$INIT_DIR/10-create-users.sh"
) >/dev/null 2>&1; then
  fail "10-create-users.sh must fail when MYSQL_EXPORTER_PASSWORD is missing"
fi

# ---- RabbitMQ LDAP 模板 ----
[ ! -e "$ROOT/infra/rabbitmq/conf.d/10-ldap.conf" ] ||
  fail "10-ldap.conf must be replaced by 10-ldap.conf.tmpl"
tmpl="$ROOT/infra/rabbitmq/conf.d/10-ldap.conf.tmpl"
[ -f "$tmpl" ] || fail "missing 10-ldap.conf.tmpl"
tmpl_content="$(cat "$tmpl")"
assert_contains "$tmpl_content" '${LDAP_ADMIN_PASSWORD}' "LDAP template missing profile placeholder"
assert_contains "$tmpl_content" 'auth_ldap.user_dn_pattern = uid=${username},ou=people,dc=glseven,dc=com' \
  "LDAP template must keep RabbitMQ runtime username placeholder"
assert_not_contains "$tmpl_content" 'admin/admin123' "LDAP template must not mention default credential"
assert_not_contains "$tmpl_content" 'other_bind.password = admin' "LDAP template must not contain default bind password"

# ---- compose 注入与 redis healthcheck ----
compose="$(cat "$ROOT/infra/docker-compose.yml")"
for needle in \
  'MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD:?' \
  'MYSQL_XXL_PASSWORD: ${MYSQL_XXL_PASSWORD:?' \
  'MYSQL_NACOS_PASSWORD: ${MYSQL_NACOS_PASSWORD:?' \
  'MYSQL_KEYCLOAK_PASSWORD: ${MYSQL_KEYCLOAK_PASSWORD:?' \
  'MYSQL_EXPORTER_PASSWORD: ${MYSQL_EXPORTER_PASSWORD:?' \
  'MONGO_INITDB_ROOT_USERNAME: ${MONGO_ROOT_USERNAME:?' \
  'MONGO_INITDB_ROOT_PASSWORD: ${MONGO_ROOT_PASSWORD:?' \
  'RABBITMQ_DEFAULT_USER: ${RABBITMQ_DEFAULT_USER:?' \
  'RABBITMQ_DEFAULT_PASS: ${RABBITMQ_DEFAULT_PASS:?'; do
  assert_contains "$compose" "$needle" "infra compose must inject $needle"
done
assert_contains "$compose" 'REDISCLI_AUTH: ${REDIS_PASSWORD:-glseven_redis_2024}' \
  "redis must expose REDISCLI_AUTH"
assert_not_contains "$compose" 'redis-cli -a' "redis healthcheck must not pass password via -a"
assert_contains "$compose" 'redis-cli ping | grep -q PONG' "redis healthcheck must rely on REDISCLI_AUTH"
assert_contains "$compose" 'runtime/rabbitmq/10-ldap.conf:/etc/rabbitmq/conf.d/10-ldap.conf:ro' \
  "rabbitmq must mount rendered runtime LDAP config"
assert_not_contains "$compose" './rabbitmq/conf.d:/etc/rabbitmq/conf.d' \
  "rabbitmq must not mount tracked conf.d directory"

# ---- 渲染冒烟：profile → runtime/rabbitmq/10-ldap.conf ----
# shellcheck source=../../common/preflight.sh
source "$ROOT/common/preflight.sh"
SCRIPT_DIR="$ROOT"
DOCKER_VOLUME="$tmp/vol"
export SCRIPT_DIR DOCKER_VOLUME
# shellcheck source=../../common/runtime-config.sh
source "$ROOT/common/runtime-config.sh"

expected_item="infra/rabbitmq/conf.d/10-ldap.conf.tmpl|${DOCKER_VOLUME}/runtime/rabbitmq/10-ldap.conf|999:999"
item_found=0
for item in ${RUNTIME_RENDER_ITEMS[@]+"${RUNTIME_RENDER_ITEMS[@]}"}; do
  [ "$item" = "$expected_item" ] && item_found=1
done
[ "$item_found" -eq 1 ] || fail "RUNTIME_RENDER_ITEMS missing $expected_item"

profile="$tmp/.env.test"
ldap_password='Ld4p&s3cr3t/x@z:w#1%2$9'
{
  for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
    case "$key" in
      LDAP_ADMIN_PASSWORD) printf 'LDAP_ADMIN_PASSWORD=%s\n' "$ldap_password" ;;
      *) printf '%s=test-%s\n' "$key" "$key" ;;
    esac
  done
} > "$profile"
export PROFILE_FILE="$profile"

render_runtime_config || fail "render_runtime_config must render rabbitmq LDAP config"
rendered_file="$DOCKER_VOLUME/runtime/rabbitmq/10-ldap.conf"
[ -f "$rendered_file" ] || fail "missing rendered LDAP config $rendered_file"
rendered="$(cat "$rendered_file")"
assert_contains "$rendered" "auth_ldap.other_bind.password = $ldap_password" \
  "rendered LDAP config must contain LDAP_ADMIN_PASSWORD"
assert_contains "$rendered" 'auth_ldap.user_dn_pattern = uid=${username},ou=people,dc=glseven,dc=com' \
  "rendered LDAP config must preserve RabbitMQ username placeholder"
stripped="$(sed -e 's/\${username}//g' "$rendered_file")"
case "$stripped" in
  *'${'*) fail "rendered LDAP config contains unresolved placeholders" ;;
esac

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
probe="$tmp/.mode-probe"
: > "$probe"
chmod 600 "$probe" 2>/dev/null || true
if [ "$(file_mode "$probe")" = "600" ]; then
  [ "$(file_mode "$rendered_file")" = "600" ] ||
    fail "rendered LDAP config mode must be 600, got $(file_mode "$rendered_file")"
else
  printf 'NOTE: chmod is a no-op on this filesystem; skipping mode assertion\n'
fi

printf 'credential config tests: OK\n'
