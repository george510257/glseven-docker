#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

grep -Fq '6 个职能域、32 个容器' "$ROOT/README.md" || fail "README 域/容器数量未更新"
grep -Fq '六域结构与启动时序' "$ROOT/README.md" || fail "README 结构标题未更新"
grep -Fq '23 个主机名' "$ROOT/README.md" || fail "README hosts 数量未更新"
grep -Fq -- '--env-file .env.local' "$ROOT/README.md" || fail "README 命令迁移仍指向旧 .env"
! grep -Fq 'MySQL/Mongo' "$ROOT/README.md" || fail "README 仍称 Adminer 支持 MongoDB"
grep -Fq 'MySQL 管理' "$ROOT/README.md" || fail "README Adminer 描述未更新"
! grep -Fq 'MySQL / MongoDB' "$ROOT/portal/html/index.html" || fail "门户仍称 Adminer 支持 MongoDB"
grep -Fq 'MySQL 数据库管理' "$ROOT/portal/html/index.html" || fail "门户 Adminer 描述未更新"

! grep -q '四个脚本' "$ROOT/CLAUDE.md" || fail "CLAUDE.md 仍写四个脚本"
grep -Fq 'test-*.sh' "$ROOT/CLAUDE.md" || fail "CLAUDE.md 未改为所有 test-*.sh"

! grep -q 'docker-compose-devops.yml' "$ROOT/docs/runbooks/sit-cicd-bootstrap.md" ||
  fail "runbook 仍引用旧文件名"
grep -Fq 'platform/docker-compose.yml' "$ROOT/docs/runbooks/sit-cicd-bootstrap.md" ||
  fail "runbook 未指向新路径"

! grep -Fq '35672' "$ROOT/portal/conf/stream-conf.d/rabbitmq.conf" ||
  fail "RabbitMQ stream 注释仍有 35672 笔误"
! grep -Fq '见 infra/env/kafka.env' "$ROOT/portal/conf/stream-conf.d/kafka.conf" ||
  fail "Kafka stream 注释仍指向错误文件"
grep -Fq 'KAFKA_EXTERNAL_HOST' "$ROOT/portal/conf/stream-conf.d/kafka.conf" ||
  fail "Kafka stream 注释未说明 advertised 来源"

server_count=0
for f in "$ROOT"/portal/conf/conf.d/*.conf; do
  case "$f" in *.local.conf) continue ;; esac
  count=$(grep -Fc 'server {' "$f" || true)
  server_count=$((server_count + count))
done
grep -Eq "(^|[^0-9])${server_count} 个 server 块" "$ROOT/portal/docker-compose.yml" ||
  fail "portal compose 的 server 块计数与实际 ${server_count} 不一致"

grep -Fq -- '--drop' "$ROOT/README.md" || fail "README Mongo 恢复缺少 --drop 提示"
grep -Fq '未导出' "$ROOT/README.md" || fail "README 恢复命令缺少 DOCKER_VOLUME 提示"

# stream 转发条数注释（与 portal compose 的 18 条 stream 一致）
grep -Fq '18 条转发' "$ROOT/portal/conf/nginx.conf" || fail "nginx.conf stream 注释未更新为 18 条"
! grep -Fq '16 条转发' "$ROOT/portal/conf/nginx.conf" || fail "nginx.conf stream 注释仍有旧计数 16 条"

# 凭据 / 版本文档漂移
grep -Fq '2.6.15' "$ROOT/README.md" || fail "README 未说明 OpenLDAP 2.6.15"
! grep -Fq 'security/env/openldap.env' "$ROOT/README.md" || fail "README 仍把凭据指向 security/env/openldap.env"
grep -Fq 'runtime/keycloak/glseven-realm.json' "$ROOT/README.md" || fail "README 未说明 Keycloak realm 渲染位置"
grep -Fq 'runtime/mysqld-exporter/my.cnf' "$ROOT/README.md" || fail "README 未说明 mysqld-exporter 运行时配置来源"
! grep -Eq 'admin123|Demo@2026' "$ROOT/README.md" || fail "README 仍含明文默认口令示例"
for key in MYSQL_ROOT_PASSWORD MYSQL_XXL_PASSWORD MYSQL_NACOS_PASSWORD MYSQL_KEYCLOAK_PASSWORD \
  MYSQL_EXPORTER_PASSWORD POSTGRES_ROOT_PASSWORD MONGO_ROOT_USERNAME MONGO_ROOT_PASSWORD MONGO_EXPRESS_PASSWORD \
  RABBITMQ_DEFAULT_PASS NACOS_SERVICE_PASSWORD NACOS_AUTH_TOKEN \
  XXL_JOB_GROUP_ACCESS_TOKEN GRAFANA_ADMIN_PASSWORD KEYCLOAK_ADMIN_PASSWORD \
  KEYCLOAK_CLIENT_SECRET_GRAFANA KEYCLOAK_CLIENT_SECRET_GITLAB KEYCLOAK_CLIENT_SECRET_PORTAINER \
  LDAP_ADMIN_PASSWORD OPENMAIC_POSTGRES_PASSWORD OPENMAIC_ACCESS_CODE \
  MINIO_ROOT_USER MINIO_ROOT_PASSWORD MINIO_ATHENA_ACCESS_KEY MINIO_ATHENA_SECRET_KEY; do
  grep -Fq "$key" "$ROOT/README.md" || fail "README 轮换清单缺少 $key"
done

grep -Fq 'COOKIE_SECURE=0' "$ROOT/README.md" || fail "README OpenMAIC 章节未说明纯 HTTP 需 COOKIE_SECURE=0"

for doc in AGENTS.md CLAUDE.md .omc/skills/glseven-docker-ops/SKILL.md; do
  grep -Fq 'XXL_JOB_GROUP_ACCESS_TOKEN' "$ROOT/$doc" || fail "$doc 未更新为 profile 键 XXL_JOB_GROUP_ACCESS_TOKEN"
  ! grep -Fq 'XXL_JOB_ACCESS_TOKEN' "$ROOT/$doc" || fail "$doc 仍引用退役键 XXL_JOB_ACCESS_TOKEN"
done
! grep -Fq 'XXL_JOB_ACCESS_TOKEN' "$ROOT/README.md" || fail "README 仍引用退役键 XXL_JOB_ACCESS_TOKEN"

keycloak_readme="$ROOT/security/keycloak/README.md"
grep -Fq 'KEYCLOAK_ADMIN_PASSWORD' "$keycloak_readme" || fail "keycloak README 未说明 bootstrap 口令来自 profile"
grep -Fq -- '--password "$KEYCLOAK_ADMIN_PASSWORD"' "$keycloak_readme" || fail "keycloak README kcadm 示例未使用 profile 变量"
grep -Fq 'KEYCLOAK_CLIENT_SECRET_GRAFANA' "$keycloak_readme" || fail "keycloak README 未说明 client secret profile 键"
! grep -Eq 'glseven_keycloak_2026|d348f0c97b724c003df3d8cf565c846c|6c1af1f290c7b3747c0589a64759fe27|6ea86a3e30bf75fdabab1f8a6e3447d0' "$keycloak_readme" ||
  fail "keycloak README 仍含明文凭据"

printf 'doc consistency tests: OK\n'
