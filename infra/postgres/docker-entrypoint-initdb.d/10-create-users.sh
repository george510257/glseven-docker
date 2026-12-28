#!/usr/bin/env bash
# PostgreSQL 空数据卷首次初始化时由官方镜像执行（/docker-entrypoint-initdb.d/*.sh）。
# 只在数据目录为空时首次初始化执行；已存在的数据目录不会重跑。
# 后续新增应用需要独立库/角色时，在此目录追加脚本。
# 各库/用户口令从容器环境变量读取，值由 compose environment 从 gitignored profile 注入。
set -euo pipefail

: "${OPENMAIC_POSTGRES_PASSWORD:?OPENMAIC_POSTGRES_PASSWORD is required}"

# 通过 :'role_pw' 由 psql 做 SQL 字面量转义，不手工拼接口令。
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" -v role_pw="$OPENMAIC_POSTGRES_PASSWORD" <<'SQL'
CREATE ROLE openmaic LOGIN PASSWORD :'role_pw';
CREATE DATABASE openmaic OWNER openmaic;
SQL
