#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 期望镜像全量表：compose_path|service|expected_image，每个服务一行。
# 后续升级任务先改这里的期望，再改对应 compose 的 image 行。
expected_images() {
  cat <<'EOF'
apps/docker-compose.yml|moontv|ghcr.io/moontechlab/lunatv:v100.1.3
apps/docker-compose.yml|iptv|akiralereal/iptv:5.30.0
apps/docker-compose.yml|openmaic|openmaic:1.7.1
infra/docker-compose.yml|mysql|mysql:26.10.0
infra/docker-compose.yml|postgres|postgres:19.0
infra/docker-compose.yml|redis|redis:8.12.2
infra/docker-compose.yml|mongo|mongo:9.0.9
infra/docker-compose.yml|rabbitmq|rabbitmq:4.4.2-management
infra/docker-compose.yml|kafka|apache/kafka:4.4.0
infra/docker-compose.yml|minio|minio/minio:RELEASE.2025-04-22T22-12-26Z
observability/docker-compose.yml|prometheus|prom/prometheus:v3.17.0
observability/docker-compose.yml|grafana|grafana/grafana:13.4.1
observability/docker-compose.yml|node-exporter|prom/node-exporter:v1.13.1
observability/docker-compose.yml|cadvisor|ghcr.io/google/cadvisor:v0.62.0
observability/docker-compose.yml|mysqld-exporter|prom/mysqld-exporter:v0.21.0
observability/docker-compose.yml|redis-exporter|oliver006/redis_exporter:v1.100.0
observability/docker-compose.yml|mongodb-exporter|percona/mongodb_exporter:0.56.0
observability/docker-compose.yml|blackbox-exporter|prom/blackbox-exporter:v0.30.0
observability/docker-compose.yml|filebeat|docker.elastic.co/beats/filebeat:9.6.0
observability/docker-compose.yml|elk|sebp/elk:9.5.9
platform/docker-compose.yml|nacos|nacos/nacos-server:v3.3.1
platform/docker-compose.yml|xxl-job-admin|xuxueli/xxl-job-admin:3.5.0
platform/docker-compose.yml|nexus3|sonatype/nexus3:3.99.2
platform/docker-compose.yml|portainer|portainer/portainer-ce:2.45.6
platform/docker-compose.yml|adminer|adminer:6.3.2
platform/docker-compose.yml|mongo-express|mongo-express:1.0.2
platform/docker-compose.yml|gitlab|gitlab/gitlab-ce:19.7.0-ce.0
platform/docker-compose.yml|gitlab-runner|gitlab/gitlab-runner:v19.7.0
portal/docker-compose.yml|nginx|nginx:1.30.9
security/docker-compose.yml|openldap|osixia/openldap:2.6.15
security/docker-compose.yml|php-ldap-admin|phpldapadmin/phpldapadmin:2.3.13
security/docker-compose.yml|keycloak|keycloak/keycloak:26.8.4
EOF
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/glseven-image-version-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
errors="$tmp/errors"
: > "$errors"

add_error() { printf '%s\n' "$*" >> "$errors"; }

expected_images | sed '/^[[:space:]]*$/d' > "$tmp/expected"
: > "$tmp/actual"

# 提取六个 compose 文件中所有 image: 行及其所属服务。
for full_path in "$ROOT"/*/docker-compose.yml; do
  [ -f "$full_path" ] || fail "缺少 $full_path"
  path="${full_path#"$ROOT"/}"
  awk -v file="$path" -v sq="'" '
    /^services:[[:space:]]*(#.*)?$/ { in_services = 1; svc = ""; next }
    in_services && /^[A-Za-z_][A-Za-z0-9_.-]*:/ { in_services = 0; svc = ""; next }
    in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ {
      svc = $1
      sub(/:$/, "", svc)
      next
    }
    /^[[:space:]]+image:[[:space:]]*/ {
      val = $0
      sub(/^[[:space:]]+image:[[:space:]]*/, "", val)
      sub(/[[:space:]]+$/, "", val)
      if (substr(val, 1, 1) == "\"" && substr(val, length(val)) == "\"")
        val = substr(val, 2, length(val) - 2)
      if (substr(val, 1, 1) == sq && substr(val, length(val)) == sq)
        val = substr(val, 2, length(val) - 2)
      print file "|" svc "|" val
    }
  ' "$full_path" >> "$tmp/actual"
done

# 期望表与 compose 中均不得出现重复的服务键（YAML 重复键 / 表格重复行）。
dup_keys="$(cut -d'|' -f1,2 "$tmp/expected" | sort | uniq -d)"
[ -z "$dup_keys" ] || fail "期望表存在重复条目：$(printf '%s' "$dup_keys" | tr '\n' ' ')"
dup_keys="$(cut -d'|' -f1,2 "$tmp/actual" | sort | uniq -d)"
[ -z "$dup_keys" ] || fail "compose 存在重复 image: 键：$(printf '%s' "$dup_keys" | tr '\n' ' ')"

# 每个期望服务都必须存在且 image 完全一致。
while IFS='|' read -r file svc expected; do
  actual_line="$(grep -F -- "$file|$svc|" "$tmp/actual" || true)"
  if [ -z "$actual_line" ]; then
    add_error "$file $svc: 缺少 image（期望 $expected）"
    continue
  fi
  actual="${actual_line#*|*|}"
  if [ "$actual" != "$expected" ]; then
    add_error "$file $svc: 期望 $expected，实际 $actual"
  fi
done < "$tmp/expected"

# compose 中每个 image: 都必须登记在期望表里。
cut -d'|' -f1,2 "$tmp/expected" > "$tmp/expected-keys"
while IFS='|' read -r file svc actual; do
  if ! grep -Fqx -- "$file|$svc" "$tmp/expected-keys"; then
    add_error "$file ${svc:-?}: 未登记的 image（$actual）"
  fi
done < "$tmp/actual"

# 每个 image 都必须带显式 tag，且不得为 :latest。
while IFS='|' read -r file svc actual; do
  ref="${actual##*/}"
  tag=""
  case "$ref" in
    *:*) tag="${ref##*:}" ;;
  esac
  if [ -z "$actual" ]; then
    add_error "$file ${svc:-?}: image 为空"
  elif [ -z "$tag" ]; then
    add_error "$file ${svc:-?}: image 缺少显式 tag（$actual）"
  elif [ "$tag" = "latest" ]; then
    add_error "$file ${svc:-?}: 不得使用 :latest（$actual）"
  fi
done < "$tmp/actual"

if [ -s "$errors" ]; then
  while IFS= read -r line; do
    printf 'MISMATCH: %s\n' "$line" >&2
  done < "$errors"
  fail "$(wc -l < "$errors" | tr -d ' ') image version error(s)"
fi

printf 'image version tests: OK\n'
