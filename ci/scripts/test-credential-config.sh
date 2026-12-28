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
for rel in infra/env/mysql.env infra/env/postgres.env infra/env/mongo.env infra/env/rabbitmq.env; do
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
for sql_file in tables_xxl_job.sql nacos-mysql.sql; do
  [ -f "$INIT_DIR/$sql_file" ] || fail "missing $sql_file"
  assert_contains "$(cat "$INIT_DIR/$sql_file")" "SET NAMES utf8mb4;" \
    "$sql_file must force utf8mb4 client charset before SQL"
done

mkdir -p "$tmp/bin"
cat > "$tmp/bin/mysql" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_MYSQL_LOG"
printf '%s\n' "${MYSQL_PWD:-}" >> "$FAKE_MYSQL_ENV"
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
  export FAKE_MYSQL_ENV="$tmp/mysql.env"
  export MYSQL_ROOT_PASSWORD="$mysql_root"
  export MYSQL_XXL_PASSWORD="$mysql_xxl"
  export MYSQL_NACOS_PASSWORD="$mysql_nacos"
  export MYSQL_KEYCLOAK_PASSWORD="$mysql_keycloak"
  export MYSQL_EXPORTER_PASSWORD="$mysql_exporter"
  bash "$INIT_DIR/10-create-users.sh"
) || fail "10-create-users.sh failed with fake mysql"

mysql_args="$(cat "$tmp/mysql.args")"
mysql_env="$(cat "$tmp/mysql.env")"
mysql_sql="$(cat "$tmp/mysql.sql")"
assert_contains "$mysql_args" "-uroot" "10-create-users.sh must connect as root"
assert_not_contains "$mysql_args" "-p" "10-create-users.sh must not pass root password in argv"
assert_contains "$mysql_env" "$mysql_root" "10-create-users.sh must pass MYSQL_ROOT_PASSWORD via MYSQL_PWD"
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
assert_contains "$mysql_sql" "SET NAMES utf8mb4;" "10-create-users.sh heredoc must force utf8mb4 client charset"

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

# ---- observability / platform compose 注入与 env 收口 ----
obs_compose="$(cat "$ROOT/observability/docker-compose.yml")"
assert_contains "$obs_compose" 'GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET: ${KEYCLOAK_CLIENT_SECRET_GRAFANA:?' \
  "grafana must inject OAuth client secret from profile"
assert_not_contains "$obs_compose" 'root:root' \
  "observability compose must not contain default root:root credential"
assert_contains "$obs_compose" 'MONGODB_URI: "mongodb://${MONGO_ROOT_USERNAME:?' \
  "mongodb-exporter URI must use MONGO_ROOT_USERNAME"
assert_contains "$obs_compose" ':${MONGO_ROOT_PASSWORD:?' \
  "mongodb-exporter URI must use MONGO_ROOT_PASSWORD"
assert_contains "$obs_compose" '@mongo:27017"' \
  "mongodb-exporter URI must target mongo:27017"
assert_contains "$obs_compose" 'runtime/mysqld-exporter/my.cnf:/etc/mysqld-exporter/my.cnf:ro' \
  "mysqld-exporter must mount rendered runtime my.cnf"
assert_not_contains "$obs_compose" './mysqld-exporter/conf/my.cnf:/etc/mysqld-exporter/my.cnf:ro' \
  "mysqld-exporter must not mount tracked template"

grafana_ini="$(cat "$ROOT/observability/grafana/conf/config/grafana.ini")"
assert_not_contains "$grafana_ini" 'client_secret' \
  "grafana.ini must not contain plaintext client_secret"
assert_not_contains "$grafana_ini" 'd348f0c97b724c003df3d8cf565c846c' \
  "grafana.ini must not contain default OAuth secret"

[ ! -e "$ROOT/observability/mysqld-exporter/conf/my.cnf" ] ||
  fail "mysqld-exporter my.cnf must be replaced by my.cnf.tmpl"
mycnf_tmpl="$ROOT/observability/mysqld-exporter/conf/my.cnf.tmpl"
[ -f "$mycnf_tmpl" ] || fail "missing my.cnf.tmpl"
mycnf_content="$(cat "$mycnf_tmpl")"
assert_contains "$mycnf_content" 'password=${MYSQL_EXPORTER_PASSWORD}' \
  "my.cnf.tmpl must use MYSQL_EXPORTER_PASSWORD placeholder"
assert_not_contains "$mycnf_content" 'password=exporter' \
  "my.cnf.tmpl must not contain default password"

platform_compose="$(cat "$ROOT/platform/docker-compose.yml")"
for needle in \
  'ME_CONFIG_BASICAUTH_USERNAME: ${MONGO_EXPRESS_USERNAME:?' \
  'ME_CONFIG_BASICAUTH_PASSWORD: ${MONGO_EXPRESS_PASSWORD:?' \
  'ME_CONFIG_MONGODB_ADMINUSERNAME: ${MONGO_ROOT_USERNAME:?' \
  'ME_CONFIG_MONGODB_ADMINPASSWORD: ${MONGO_ROOT_PASSWORD:?'; do
  assert_contains "$platform_compose" "$needle" "platform compose must inject $needle"
done
for needle in \
  'MYSQL_SERVICE_PASSWORD: ${NACOS_SERVICE_PASSWORD:?' \
  'NACOS_AUTH_TOKEN: ${NACOS_AUTH_TOKEN:?' \
  'NACOS_AUTH_IDENTITY_KEY: ${NACOS_AUTH_IDENTITY_KEY:?' \
  'NACOS_AUTH_IDENTITY_VALUE: ${NACOS_AUTH_IDENTITY_VALUE:?'; do
  assert_contains "$platform_compose" "$needle" "platform compose must inject $needle"
done
assert_contains "$platform_compose" 'GITLAB_OIDC_SECRET: ${KEYCLOAK_CLIENT_SECRET_GITLAB:?' \
  "gitlab must inject OIDC secret from profile"
assert_contains "$platform_compose" 'XXL_DB_PASSWORD: ${MYSQL_XXL_PASSWORD:?' \
  "xxl-job-admin must inject DB password from profile"
assert_not_contains "$platform_compose" 'XXL_JOB_ACCESS_TOKEN' \
  "xxl-job-admin must not inject retired XXL_JOB_ACCESS_TOKEN"

no_plaintext_env_key() {
  local file="$1" key="$2"
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$ROOT/$file"; then
    fail "$file must not define plaintext $key"
  fi
}
for key in ME_CONFIG_BASICAUTH_USERNAME ME_CONFIG_BASICAUTH_PASSWORD \
  ME_CONFIG_MONGODB_ADMINUSERNAME ME_CONFIG_MONGODB_ADMINPASSWORD; do
  no_plaintext_env_key platform/env/mongo-express.env "$key"
done
for key in MYSQL_SERVICE_PASSWORD NACOS_AUTH_IDENTITY_KEY NACOS_AUTH_IDENTITY_VALUE NACOS_AUTH_TOKEN; do
  no_plaintext_env_key platform/env/nacos.env "$key"
done
no_plaintext_env_key platform/env/gitlab.env GITLAB_OIDC_SECRET

xxl_props="$(cat "$ROOT/platform/xxl-job-admin/application.properties")"
assert_contains "$xxl_props" 'spring.datasource.password=${XXL_DB_PASSWORD}' \
  "xxl-job properties must use XXL_DB_PASSWORD placeholder"
assert_not_contains "$xxl_props" 'spring.datasource.password=xxl_job' \
  "xxl-job properties must not contain default DB password"
assert_not_contains "$xxl_props" 'xxl.job.accessToken' \
  "xxl-job properties must not contain retired global access token"
assert_not_contains "$xxl_props" 'XXL_JOB_ACCESS_TOKEN' \
  "xxl-job properties must not reference retired XXL_JOB_ACCESS_TOKEN"

# ---- security 域：openldap v2 bootstrap / phpLDAPadmin / keycloak 凭据收口 ----
security_compose="$(cat "$ROOT/security/docker-compose.yml")"
no_plaintext_env_key security/env/openldap.env LDAP_ADMIN_PASSWORD
no_plaintext_env_key security/env/openldap.env LDAP_ADMIN_PASSWORD_HASH
no_plaintext_env_key security/env/phpldapadmin.env LDAP_PASSWORD
no_plaintext_env_key security/env/phpldapadmin.env APP_KEY
no_plaintext_env_key security/env/keycloak.env KC_DB_PASSWORD
[ -f "$ROOT/security/openldap/bootstrap/admin-entry.ldif" ] ||
  fail "missing security/openldap/bootstrap/admin-entry.ldif (PLA rootDN login entry)"
assert_contains "$security_compose" 'OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?' \
  "openldap must inject data root password hash from profile"
assert_contains "$security_compose" 'OPENLDAP_BOOTSTRAP_CONFIG_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?' \
  "openldap must inject config root password hash from profile"
assert_not_contains "$security_compose" 'LDAP_ADMIN_PASSWORD: ${LDAP_ADMIN_PASSWORD:?' \
  "openldap must not use v1 LDAP_ADMIN_PASSWORD env"
assert_contains "$security_compose" 'LDAP_PASSWORD: ${LDAP_ADMIN_PASSWORD:?' \
  "php-ldap-admin must inject LDAP_PASSWORD from profile"
assert_contains "$security_compose" 'APP_KEY: ${PHPLDAPADMIN_APP_KEY:?' \
  "php-ldap-admin must inject APP_KEY from profile"
assert_contains "$security_compose" 'KC_DB_PASSWORD: ${MYSQL_KEYCLOAK_PASSWORD:?' \
  "keycloak must inject KC_DB_PASSWORD from profile"
assert_contains "$security_compose" 'runtime/keycloak/glseven-realm.json:/opt/keycloak/data/import/glseven-realm.json:ro' \
  "keycloak must mount rendered runtime realm"
assert_not_contains "$security_compose" './keycloak/import:/opt/keycloak/data/import' \
  "keycloak must not mount tracked import directory"

[ ! -e "$ROOT/security/keycloak/import/glseven-realm.json" ] ||
  fail "glseven-realm.json must be replaced by glseven-realm.json.tmpl"
realm_tmpl="$ROOT/security/keycloak/import/glseven-realm.json.tmpl"
[ -f "$realm_tmpl" ] || fail "missing glseven-realm.json.tmpl"
realm_content="$(cat "$realm_tmpl")"
assert_contains "$realm_content" '"secret": "${KEYCLOAK_CLIENT_SECRET_GRAFANA}"' \
  "realm template must use KEYCLOAK_CLIENT_SECRET_GRAFANA placeholder"
assert_contains "$realm_content" '"secret": "${KEYCLOAK_CLIENT_SECRET_GITLAB}"' \
  "realm template must use KEYCLOAK_CLIENT_SECRET_GITLAB placeholder"
assert_contains "$realm_content" '"secret": "${KEYCLOAK_CLIENT_SECRET_PORTAINER}"' \
  "realm template must use KEYCLOAK_CLIENT_SECRET_PORTAINER placeholder"
assert_contains "$realm_content" '"bindCredential": ["${LDAP_ADMIN_PASSWORD}"]' \
  "realm template must use LDAP_ADMIN_PASSWORD placeholder for bindCredential"
for leaked in \
  d348f0c97b724c003df3d8cf565c846c \
  6c1af1f290c7b3747c0589a64759fe27 \
  6ea86a3e30bf75fdabab1f8a6e3447d0; do
  assert_not_contains "$realm_content" "$leaked" \
    "realm template must not contain plaintext client secret"
done
assert_not_contains "$realm_content" '"bindCredential": ["admin"]' \
  "realm template must not contain default bind password"

# ---- 渲染冒烟：profile → runtime/{rabbitmq,mysqld-exporter,keycloak} ----
# shellcheck source=../../common/preflight.sh
source "$ROOT/common/preflight.sh"
SCRIPT_DIR="$ROOT"
DOCKER_VOLUME="$tmp/vol"
export SCRIPT_DIR DOCKER_VOLUME
# shellcheck source=../../common/runtime-config.sh
source "$ROOT/common/runtime-config.sh"

expected_item="infra/rabbitmq/conf.d/10-ldap.conf.tmpl|${DOCKER_VOLUME}/runtime/rabbitmq/10-ldap.conf|999:999"
expected_mycnf_item="observability/mysqld-exporter/conf/my.cnf.tmpl|${DOCKER_VOLUME}/runtime/mysqld-exporter/my.cnf|65534:65534"
expected_realm_item="security/keycloak/import/glseven-realm.json.tmpl|${DOCKER_VOLUME}/runtime/keycloak/glseven-realm.json|1000:1000"
item_found=0
mycnf_item_found=0
realm_item_found=0
for item in ${RUNTIME_RENDER_ITEMS[@]+"${RUNTIME_RENDER_ITEMS[@]}"}; do
  [ "$item" = "$expected_item" ] && item_found=1
  [ "$item" = "$expected_mycnf_item" ] && mycnf_item_found=1
  [ "$item" = "$expected_realm_item" ] && realm_item_found=1
done
[ "$item_found" -eq 1 ] || fail "RUNTIME_RENDER_ITEMS missing $expected_item"
[ "$mycnf_item_found" -eq 1 ] || fail "RUNTIME_RENDER_ITEMS missing $expected_mycnf_item"
[ "$realm_item_found" -eq 1 ] || fail "RUNTIME_RENDER_ITEMS missing $expected_realm_item"

profile="$tmp/.env.test"
ldap_password='Ld4p&s3cr3t/x@z:w#1%2$9'
exporter_password='exporter&s3cr3t/x@z:w#1%2$9'
grafana_secret='graf&s3cr3t/x@z:w#1%2$9'
gitlab_secret='gitlab&s3cr3t/x@z:w#1%2$9'
portainer_secret='portainer&s3cr3t/x@z:w#1%2$9'
{
  for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
    case "$key" in
      LDAP_ADMIN_PASSWORD) printf 'LDAP_ADMIN_PASSWORD=%s\n' "$ldap_password" ;;
      MYSQL_EXPORTER_PASSWORD) printf 'MYSQL_EXPORTER_PASSWORD=%s\n' "$exporter_password" ;;
      KEYCLOAK_CLIENT_SECRET_GRAFANA) printf 'KEYCLOAK_CLIENT_SECRET_GRAFANA=%s\n' "$grafana_secret" ;;
      KEYCLOAK_CLIENT_SECRET_GITLAB) printf 'KEYCLOAK_CLIENT_SECRET_GITLAB=%s\n' "$gitlab_secret" ;;
      KEYCLOAK_CLIENT_SECRET_PORTAINER) printf 'KEYCLOAK_CLIENT_SECRET_PORTAINER=%s\n' "$portainer_secret" ;;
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

mysqld_cnf="$DOCKER_VOLUME/runtime/mysqld-exporter/my.cnf"
[ -f "$mysqld_cnf" ] || fail "missing rendered mysqld-exporter config $mysqld_cnf"
mysqld_rendered="$(cat "$mysqld_cnf")"
assert_contains "$mysqld_rendered" "password=$exporter_password" \
  "rendered mysqld-exporter config must contain MYSQL_EXPORTER_PASSWORD"
assert_contains "$mysqld_rendered" 'user=exporter' \
  "rendered mysqld-exporter config must keep exporter user"
assert_contains "$mysqld_rendered" 'host=mysql' \
  "rendered mysqld-exporter config must keep mysql host"
assert_contains "$mysqld_rendered" 'port=3306' \
  "rendered mysqld-exporter config must keep 3306 port"
case "$mysqld_rendered" in
  *'${'*) fail "rendered mysqld-exporter config contains unresolved placeholders" ;;
esac

realm_file="$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json"
[ -f "$realm_file" ] || fail "missing rendered keycloak realm $realm_file"
realm_rendered="$(cat "$realm_file")"
assert_contains "$realm_rendered" "\"secret\": \"$grafana_secret\"" \
  "rendered realm must contain KEYCLOAK_CLIENT_SECRET_GRAFANA"
assert_contains "$realm_rendered" "\"secret\": \"$gitlab_secret\"" \
  "rendered realm must contain KEYCLOAK_CLIENT_SECRET_GITLAB"
assert_contains "$realm_rendered" "\"secret\": \"$portainer_secret\"" \
  "rendered realm must contain KEYCLOAK_CLIENT_SECRET_PORTAINER"
assert_contains "$realm_rendered" "\"bindCredential\": [\"$ldap_password\"]" \
  "rendered realm must contain LDAP_ADMIN_PASSWORD"
assert_contains "$realm_rendered" '"realm": "glseven"' \
  "rendered realm must keep JSON structure"
case "$realm_rendered" in
  *'${'*) fail "rendered keycloak realm contains unresolved placeholders" ;;
esac

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
probe="$tmp/.mode-probe"
: > "$probe"
chmod 600 "$probe" 2>/dev/null || true
if [ "$(file_mode "$probe")" = "600" ]; then
  [ "$(file_mode "$rendered_file")" = "600" ] ||
    fail "rendered LDAP config mode must be 600, got $(file_mode "$rendered_file")"
  [ "$(file_mode "$mysqld_cnf")" = "600" ] ||
    fail "rendered mysqld-exporter config mode must be 600, got $(file_mode "$mysqld_cnf")"
  [ "$(file_mode "$realm_file")" = "600" ] ||
    fail "rendered keycloak realm mode must be 600, got $(file_mode "$realm_file")"
else
  printf 'NOTE: chmod is a no-op on this filesystem; skipping mode assertion\n'
fi

# ---- apps：moontv 凭据收口 ----
[ -f "$ROOT/apps/env/moontv.env" ] || fail "missing apps/env/moontv.env"
if grep -qE '^[[:space:]]*(export[[:space:]]+)?(USERNAME|PASSWORD)=' "$ROOT/apps/env/moontv.env"; then
  fail "apps/env/moontv.env must not define plaintext USERNAME/PASSWORD"
fi
assert_contains "$(cat "$ROOT/apps/env/moontv.env")" 'NEXT_PUBLIC_STORAGE_TYPE=redis' \
  "apps/env/moontv.env must keep non-secret config"
apps_compose="$(cat "$ROOT/apps/docker-compose.yml")"
assert_contains "$apps_compose" 'USERNAME: ${MOONTV_USERNAME:?' \
  "moontv must inject USERNAME from profile"
assert_contains "$apps_compose" 'PASSWORD: ${MOONTV_PASSWORD:?' \
  "moontv must inject PASSWORD from profile"

# ---- infra：共享 postgres 凭据收口 ----
postgres_env="$ROOT/infra/env/postgres.env"
[ -f "$postgres_env" ] || fail "missing infra/env/postgres.env"
for key in POSTGRES_ROOT_PASSWORD OPENMAIC_POSTGRES_PASSWORD; do
  no_plaintext_env_key infra/env/postgres.env "$key"
done
grep -qE '^# WARNING.*profile' "$postgres_env" || fail "infra/env/postgres.env WARNING must point to profile"
postgres_init="$ROOT/infra/postgres/docker-entrypoint-initdb.d/10-create-users.sh"
[ -f "$postgres_init" ] || fail "missing postgres 10-create-users.sh"
[ -x "$postgres_init" ] || fail "postgres 10-create-users.sh must be executable"
assert_contains "$(cat "$postgres_init")" "CREATE ROLE openmaic LOGIN PASSWORD :'role_pw';" \
  "postgres init must create openmaic role via psql variable"
assert_contains "$(cat "$postgres_init")" "CREATE DATABASE openmaic OWNER openmaic;" \
  "postgres init must create openmaic database"
infra_compose="$(cat "$ROOT/infra/docker-compose.yml")"
assert_contains "$infra_compose" 'POSTGRES_PASSWORD: ${POSTGRES_ROOT_PASSWORD:?' \
  "postgres must inject POSTGRES_PASSWORD from POSTGRES_ROOT_PASSWORD"
assert_contains "$infra_compose" 'OPENMAIC_POSTGRES_PASSWORD: ${OPENMAIC_POSTGRES_PASSWORD:?' \
  "postgres must inject OPENMAIC_POSTGRES_PASSWORD for initdb script"

# ---- apps：openmaic 凭据收口 ----
[ -f "$ROOT/apps/env/openmaic.env" ] || fail "missing apps/env/openmaic.env"
for key in OPENMAIC_POSTGRES_PASSWORD OPENMAIC_ACCESS_CODE; do
  no_plaintext_env_key apps/env/openmaic.env "$key"
done
assert_contains "$(cat "$ROOT/apps/env/openmaic.env")" 'OWNER_SINGLE_USER=true' \
  "apps/env/openmaic.env must keep non-secret config"
assert_contains "$(cat "$ROOT/apps/env/openmaic.env")" 'COOKIE_SECURE=0' \
  "apps/env/openmaic.env must disable Secure cookie for pure HTTP portal"
assert_contains "$apps_compose" 'DATABASE_URL: "postgres://openmaic:${OPENMAIC_POSTGRES_PASSWORD:?' \
  "openmaic must inject DATABASE_URL from profile"
assert_contains "$apps_compose" '@postgres:5432/openmaic"' \
  "openmaic must use shared postgres service"
! printf '%s' "$apps_compose" | grep -q 'openmaic-postgres' || fail "apps compose must not define openmaic-postgres"
assert_contains "$apps_compose" 'ACCESS_CODE: ${OPENMAIC_ACCESS_CODE:?' \
  "openmaic must inject ACCESS_CODE from profile"

# ---- skills / .omc：凭据位置约定 ----
env_skill="$(cat "$ROOT/skills/glseven-env/SKILL.md")"
assert_not_contains "$env_skill" '默认凭据在 glseven-docker' \
  "glseven-env SKILL.md must not point default credentials at tracked env"
assert_not_contains "$env_skill" '只有默认值' \
  "glseven-env SKILL.md must not claim tracked env carries default credentials"
assert_contains "$env_skill" 'gitignored profile' \
  "glseven-env SKILL.md must document reading credentials from gitignored profile"
assert_contains "$env_skill" '.env.<profile>' \
  "glseven-env SKILL.md must document profile file naming"

endpoints="$(cat "$ROOT/skills/glseven-env/references/endpoints.md")"
for tracked_ref in infra/env/mysql.env infra/env/mongo.env infra/env/rabbitmq.env platform/env/nacos.env security/env/openldap.env; do
  assert_not_contains "$endpoints" "$tracked_ref" \
    "endpoints.md must not point credentials at tracked $tracked_ref"
done
assert_contains "$endpoints" '.env.<profile>' \
  "endpoints.md must point credentials at profile"

omc_skill="$(cat "$ROOT/.omc/skills/glseven-docker-ops/SKILL.md")"
assert_not_contains "$omc_skill" 'APISIX_ADMIN_KEY' \
  ".omc glseven-docker-ops SKILL.md must not mention retired APISIX_ADMIN_KEY"

# ---- total scan：tracked env/模板/配置/技能/文档不再残留明文凭据 ----
# compose 中允许保留 ${VAR:-弱默认} fallback；这里只拦截非 fallback 的已知明文。
secret_assign_re='^[[:space:]]*(export[[:space:]]+)?["]?[A-Za-z0-9_.-]*(PASSWORD|PASS|SECRET|TOKEN|APP_KEY|BINDCREDENTIAL)[A-Za-z0-9_.-]*["]?[[:space:]]*=[[:space:]]*[^[:space:]]'
scan_list="$tmp/total-scan-files"
: > "$scan_list"
env_count=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  [ -f "$ROOT/$rel" ] || fail "total scan: missing tracked env file $rel"
  if grep -qiE "$secret_assign_re" "$ROOT/$rel"; then
    fail "total scan: $rel must not contain plaintext credentials"
  fi
  printf '%s\n' "$rel" >> "$scan_list"
  env_count=$((env_count + 1))
done < <(cd "$ROOT" && git ls-files '*/env/*.env')
[ "$env_count" -gt 0 ] || fail "total scan: no tracked */env/*.env files found"

# OpenLDAP bootstrap LDIF（含未来新增）：userPassword 只允许 {SSHA} 等哈希格式，拒绝明文。
ldif_hash_re='^[[:space:]]*userPassword:[[:space:]]*\{(SSHA|SSHA256|SSHA512|SHA|SHA256|SHA512|MD5|SMD5|ARGON2|PBKDF2|PBKDF2-SHA256|PBKDF2-SHA512|CRYPT)\}[A-Za-z0-9+/=._-]+[[:space:]]*$'
ldif_count=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  [ -f "$ROOT/$rel" ] || fail "total scan: missing tracked LDIF $rel"
  if [ -n "$(grep -iE '^[[:space:]]*userPassword:' "$ROOT/$rel" | grep -vE "$ldif_hash_re" || true)" ]; then
    fail "total scan: $rel must not contain plaintext userPassword"
  fi
  printf '%s\n' "$rel" >> "$scan_list"
  ldif_count=$((ldif_count + 1))
done < <(cd "$ROOT" && git ls-files 'security/openldap/bootstrap/*.ldif')
[ "$ldif_count" -gt 0 ] || fail "total scan: no tracked openldap bootstrap LDIF files found"

for rel in \
  infra/rabbitmq/conf.d/10-ldap.conf.tmpl \
  observability/grafana/conf/config/grafana.ini \
  observability/mysqld-exporter/conf/my.cnf.tmpl \
  platform/xxl-job-admin/application.properties \
  security/keycloak/import/glseven-realm.json.tmpl \
  skills/glseven-env/SKILL.md \
  skills/glseven-env/references/endpoints.md \
  skills/glseven-env/references/connect-recipes.md \
  skills/glseven-env/references/troubleshooting.md \
  .omc/skills/glseven-docker-ops/SKILL.md \
  README.md \
  AGENTS.md \
  CLAUDE.md \
  security/keycloak/README.md \
  docs/superpowers/plans/2026-12-27-upgrade-latest.md \
  docs/superpowers/specs/2026-12-27-upgrade-latest-design.md; do
  [ -f "$ROOT/$rel" ] || fail "total scan: missing $rel"
  printf '%s\n' "$rel" >> "$scan_list"
done

for literal in \
  'root:root' \
  'password=exporter' \
  'password: admin' \
  'other_bind.password = admin' \
  '"bindCredential": ["admin"]' \
  '"bindCredential":["admin"]' \
  'ADMIN_PASSWORD: "${XXL_JOB_ACCESS_TOKEN' \
  'd348f0c97b724c003df3d8cf565c846c' \
  '6c1af1f290c7b3747c0589a64759fe27' \
  '6ea86a3e30bf75fdabab1f8a6e3447d0' \
  'glseven_redis_2024' \
  'glseven_keycloak_2026' \
  'admin123' \
  'Demo@2026' \
  'exporter:exporter' \
  "by 'exporter'" \
  "by 'keycloak'" \
  'pwd:"root"' \
  'Kx7Qm2Wv9Rn4Tz' \
  'PjCn1tcCtrAV+m1Xx2f5abJ5IW1phjZumvLqXaDDTKq4RqLUGV8ab7PnoSkwKfFp' \
  'JuwqTpSGIF7MzSy8IZTR1mElOXV4tSGZfyQiX44Rb88=' \
  'LDAP_PASSWORD=admin' \
  'LDAP_ADMIN_PASSWORD=admin' \
  'userPassword: admin' \
  'KC_DB_PASSWORD=keycloak' \
  'ME_CONFIG_BASICAUTH_PASSWORD=admin' \
  'ME_CONFIG_MONGODB_ADMINPASSWORD=root' \
  'MYSQL_SERVICE_PASSWORD=nacos' \
  'MYSQL_ROOT_PASSWORD=root' \
  'MONGO_INITDB_ROOT_PASSWORD=root' \
  'spring.datasource.password=xxl_job'; do
  while IFS= read -r rel; do
    if grep -F -q -- "$literal" "$ROOT/$rel"; then
      fail "total scan: $rel contains known plaintext credential: $literal"
    fi
  done < "$scan_list"
done

for rel in \
  apps/docker-compose.yml \
  infra/docker-compose.yml \
  observability/docker-compose.yml \
  platform/docker-compose.yml \
  security/docker-compose.yml; do
  [ -f "$ROOT/$rel" ] || fail "total scan: missing $rel"
  for literal in \
    'root:root' \
    'password=exporter' \
    'password: admin' \
    '"bindCredential": ["admin"]' \
    'd348f0c97b724c003df3d8cf565c846c' \
    '6c1af1f290c7b3747c0589a64759fe27' \
    '6ea86a3e30bf75fdabab1f8a6e3447d0'; do
    if grep -F -q -- "$literal" "$ROOT/$rel"; then
      fail "total scan: $rel contains known plaintext credential: $literal"
    fi
  done
done

printf 'credential config tests: OK\n'
