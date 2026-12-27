#!/usr/bin/env bash
# MySQL 空数据卷首次初始化时由官方镜像执行（/docker-entrypoint-initdb.d/*.sh）。
# 各库/用户口令从容器环境变量读取，值由 compose environment 从 gitignored profile 注入。
set -euo pipefail

: "${MYSQL_ROOT_PASSWORD:?MYSQL_ROOT_PASSWORD is required}"
: "${MYSQL_XXL_PASSWORD:?MYSQL_XXL_PASSWORD is required}"
: "${MYSQL_NACOS_PASSWORD:?MYSQL_NACOS_PASSWORD is required}"
: "${MYSQL_KEYCLOAK_PASSWORD:?MYSQL_KEYCLOAK_PASSWORD is required}"
: "${MYSQL_EXPORTER_PASSWORD:?MYSQL_EXPORTER_PASSWORD is required}"

# SQL 单引号字符串转义：\ -> \\，' -> ''。
sql_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\'/\'\'}"
  printf '%s' "$value"
}

xxl_password="$(sql_escape "$MYSQL_XXL_PASSWORD")"
nacos_password="$(sql_escape "$MYSQL_NACOS_PASSWORD")"
keycloak_password="$(sql_escape "$MYSQL_KEYCLOAK_PASSWORD")"
exporter_password="$(sql_escape "$MYSQL_EXPORTER_PASSWORD")"

MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot <<SQL
SET NAMES utf8mb4;

-- 创建数据库 xxl_job
create database \`xxl_job\` character set 'utf8mb4' collate 'utf8mb4_general_ci';
-- 创建普通用户 xxl_job
create user \`xxl_job\`@\`%\` identified with caching_sha2_password by '${xxl_password}';
grant all privileges on \`xxl_job\`.* to \`xxl_job\`@\`%\`;

-- 创建数据库 nacos_devtest
create database \`nacos_devtest\` character set 'utf8mb4' collate 'utf8mb4_general_ci';
-- 创建普通用户 nacos
create user \`nacos\`@\`%\` identified with caching_sha2_password by '${nacos_password}';
grant all privileges on \`nacos_devtest\`.* to \`nacos\`@\`%\`;

-- 创建数据库 keycloak
create database \`keycloak\` character set 'utf8mb4' collate 'utf8mb4_unicode_ci';
-- 创建普通用户 keycloak
create user \`keycloak\`@\`%\` identified with caching_sha2_password by '${keycloak_password}';
grant all privileges on \`keycloak\`.* to \`keycloak\`@\`%\`;

-- Prometheus mysqld-exporter
create user \`exporter\`@\`%\` identified with caching_sha2_password by '${exporter_password}';
grant process, replication client, select on *.* to \`exporter\`@\`%\`;

flush privileges;
SQL
