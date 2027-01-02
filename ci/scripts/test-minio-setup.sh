#!/usr/bin/env bash
# MinIO setup-minio.sh 静态测试：脚本存在/可执行/语法、初始化步骤、无占位符与默认口令，
# 以及仓库各接入点（compose、portal stream、DIR_SPECS、一致性清单、profile 示例、README）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

SETUP="$ROOT/common/setup-minio.sh"
[ -s "$SETUP" ] || fail "缺少 common/setup-minio.sh"
[ -x "$SETUP" ] || fail "common/setup-minio.sh 必须可执行"
bash -n "$SETUP" || fail "common/setup-minio.sh 语法错误"

for needle in \
  MINIO_ROOT_USER MINIO_ROOT_PASSWORD MINIO_ATHENA_ACCESS_KEY MINIO_ATHENA_SECRET_KEY \
  'docker exec' '/minio/health/live' 'athena-files' 'athena-files-rw' \
  'mc mb --ignore-existing' 'admin user add' 'admin policy create' 'admin policy attach' \
  'MC_HOST_check' 'minio setup: OK' \
  's3:GetBucketLocation' 's3:ListBucket' 's3:GetObject' 's3:PutObject' 's3:DeleteObject' \
  's3:AbortMultipartUpload' 's3:ListMultipartUploadParts' 's3:ListBucketMultipartUploads'; do
  grep -Fq -- "$needle" "$SETUP" || fail "setup-minio.sh 缺少关键片段: $needle"
done

# 不得含占位符或默认/明文口令
! grep -Fq 'CHANGE_ME' "$SETUP" || fail "setup-minio.sh 不应包含占位符 CHANGE_ME"
! grep -Eq 'minioadmin|admin123|Demo@2026' "$SETUP" || fail "setup-minio.sh 不应包含默认口令"

# 仓库接入点
grep -Fq 'minio/minio:RELEASE.2025-04-22T22-12-26Z' "$ROOT/infra/docker-compose.yml" ||
  fail "infra compose 缺少 minio 镜像"
grep -Fq 'ipv4_address: 172.18.1.7' "$ROOT/infra/docker-compose.yml" ||
  fail "infra compose minio 固定 IP 缺失"
grep -Fq '"minio/data 0"' "$ROOT/startup.sh" || fail "startup.sh DIR_SPECS 缺少 minio/data 0"
grep -Eq '^PROTOCOL_ONLY=.* minio' "$ROOT/common/check-consistency.sh" ||
  fail "check-consistency PROTOCOL_ONLY 缺少 minio"
grep -Fq 'listen 9002; proxy_pass minio:9000;' "$ROOT/portal/conf/stream-conf.d/minio.conf" ||
  fail "portal 缺少 minio S3 API stream"
grep -Fq 'listen 9001; proxy_pass minio:9001;' "$ROOT/portal/conf/stream-conf.d/minio.conf" ||
  fail "portal 缺少 minio Console stream"
grep -Fq ':9002:9002' "$ROOT/portal/docker-compose.yml" || fail "portal 未发布 9002"
grep -Fq ':9001:9001' "$ROOT/portal/docker-compose.yml" || fail "portal 未发布 9001"
for key in MINIO_ROOT_USER MINIO_ROOT_PASSWORD MINIO_ATHENA_ACCESS_KEY MINIO_ATHENA_SECRET_KEY; do
  grep -q "^${key}=CHANGE_ME$" "$ROOT/.env.local.example" || fail "local 示例缺少 $key=CHANGE_ME"
  grep -q "^${key}=CHANGE_ME$" "$ROOT/.env.sit.example" || fail "sit 示例缺少 $key=CHANGE_ME"
done
grep -Fq 'setup-minio.sh' "$ROOT/README.md" || fail "README 缺少 setup-minio.sh 说明"

printf 'minio setup tests: OK\n'
