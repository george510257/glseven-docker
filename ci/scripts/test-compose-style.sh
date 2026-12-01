#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BASE="$ROOT/common/base-service.yml"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# Task 2-4 逐步追加已转换的域，保证每个中间提交都是绿的。
DOMAINS=(infra observability security platform apps portal)

check_base() {
  [ -f "$BASE" ] || fail "缺少 common/base-service.yml"
  [ -f "$ROOT/platform/gitlab/gitlab.rb" ] || fail "缺少 platform/gitlab/gitlab.rb"
  ! grep -q 'GITLAB_OMNIBUS_CONFIG' "$ROOT/platform/docker-compose.yml" ||
    fail "GitLab 配置应外置到 gitlab.rb，不应留在 compose"
  grep -q '^  service-base:$' "$BASE" || fail "base 缺少 service-base"
  grep -q '^  service-common:$' "$BASE" || fail "base 缺少 service-common"
  grep -q '^  service-healthy:$' "$BASE" || fail "base 缺少 service-healthy"
  grep -A2 '^  service-common:$' "$BASE" | grep -q 'extends: service-base' ||
    fail "service-common 必须继承 service-base"
  grep -A2 '^  service-healthy:$' "$BASE" | grep -q 'extends: service-common' ||
    fail "service-healthy 必须继承 service-common"
  grep -A2 '^  service-base:$' "$BASE" | grep -q 'restart: always' ||
    fail "service-base 必须提供 restart: always"
  grep -A4 '^  service-common:$' "$BASE" | grep -q 'env/common.env' ||
    fail "service-common 必须提供 env/common.env"
  for key in 'interval: 10s' 'timeout: 5s' 'retries: 10' 'start_period: 30s'; do
    grep -q "^      $key$" "$BASE" || fail "service-healthy 缺少 $key"
  done
}

check_header() {
  local file="$1" domain="$2" header
  header=$(grep -E '^# [A-Z][A-Za-z]+ 172\.18\.[1-7]\.x =+$' "$file" | head -1 || true)
  [ -n "$header" ] || fail "$domain: 域名标题注释格式不正确"
  [ "${#header}" -eq 100 ] || fail "$domain: 域名标题注释应为 100 列（当前 ${#header}）"
}

check_services() {
  local file="$1" domain="$2" svc ext ref name line
  ! grep -q '^    restart:' "$file" || fail "$domain: 不应再出现 restart:"
  ! grep -q 'common/env/common.env' "$file" || fail "$domain: 不应再引用 common.env"

  for ref in $(grep -hoE '^[[:space:]]+extends: \*[a-z-]+' "$file" | awk '{print $2}' | sort -u || true); do
    name="${ref#\*}"
    grep -q "^x-${name}: &${name}$" "$file" ||
      fail "$domain: 使用了未定义的锚点 $ref"
    grep -A2 "^x-${name}: &${name}$" "$file" | grep -q 'file: ../common/base-service.yml' ||
      fail "$domain: 锚点 $ref 未指向 common/base-service.yml"
    grep -A2 "^x-${name}: &${name}$" "$file" | grep -q "service: service-${name}" ||
      fail "$domain: 锚点 $ref 的 service 必须是 service-${name}"
  done

  while IFS= read -r line; do
    [ -z "$line" ] || fail "${line#FAIL: }"
  done < <(awk -v domain="$domain" '
    function flush() {
      if (svc == "") return
      if (ext == "") print "FAIL: " domain ": " svc " 缺少 extends"
      if (cn == "" || hn == "") print "FAIL: " domain ": " svc " 缺少 container_name/hostname"
      else if (cn != hn) print "FAIL: " domain ": " svc " container_name 与 hostname 不一致"
      if (hc && !test) print "FAIL: " domain ": " svc " healthcheck 缺少 test"
      if (test && test !~ /\["(CMD|CMD-SHELL|NONE)"/)
        print "FAIL: " domain ": " svc " test 数组格式不符合规范"
      svc = ""; ext = ""; cn = ""; hn = ""; hc = 0; test = ""
    }
    /^services:$/ { in_services = 1; next }
    in_services && /^  [a-z0-9-]+:$/ { flush(); svc = $1; sub(/:$/, "", svc); first = 1; next }
    in_services && /^    [a-z_]+:/ && first {
      if ($1 != "extends:") print "FAIL: " domain ": " svc " 首字段必须是 extends"
      first = 0
    }
    in_services && /^    extends:/ { ext = $2; next }
    in_services && /^    container_name:/ { cn = $2; next }
    in_services && /^    hostname:/ { hn = $2; next }
    in_services && /^    healthcheck:/ { hc = 1; next }
    in_services && /^      test:/ { test = $0; next }
    END { flush() }
  ' "$file")

  for svc in $(awk '/^services:$/ { in_services = 1; next } in_services && /^  [a-z0-9-]+:$/ { n=$1; sub(/:$/, "", n); print n }' "$file"); do
    ext=$(awk -v s="$svc" '
      $0 == "services:" { in_services = 1; next }
      in_services && $0 == "  " s ":" { in_svc = 1; next }
      in_svc && /^  [a-z0-9-]+:$/ { exit }
      in_svc && /^    extends:/ { print $2; exit }
    ' "$file")
    case "$svc" in
      gitlab|gitlab-runner) [ "$ext" = "*base" ] || fail "$domain: $svc 必须使用 *base" ;;
      portainer) [ "$ext" = "*common" ] || fail "$domain: $svc 必须使用 *common" ;;
      *) [ "$ext" = "*healthy" ] || fail "$domain: $svc 必须使用 *healthy" ;;
    esac
  done
}

# YAML 重复键在 Compose 里是解析错误，但本机无 Docker 时 `compose config` 跑不到，
# 合并冲突解决时最容易漏；这里静态兜底顶层键与每个服务的字段键。
check_duplicate_keys() {
  local file="$1" domain="$2" dups
  dups=$(awk '
    /^[a-zA-Z_][a-zA-Z0-9_-]*:/ {
      key = $1; sub(/:$/, "", key)
      if (top[key]++) print "顶层 " key
    }
    /^services:$/ { in_services = 1; next }
    in_services && /^  [a-z0-9-]+:$/ {
      svc = $1; sub(/:$/, "", svc)
      split("", seen)
      next
    }
    in_services && /^    [a-zA-Z_][a-zA-Z0-9_-]*:/ {
      key = $1; sub(/:$/, "", key)
      if (seen[key]++) print svc ":" key
    }
  ' "$file")
  [ -z "$dups" ] || fail "$domain: 存在重复键（$(echo "$dups" | tr '\n' ' ')）"
}

check_base
for domain in "${DOMAINS[@]}"; do
  file="$ROOT/$domain/docker-compose.yml"
  [ -f "$file" ] || fail "缺少 $domain/docker-compose.yml"
  check_header "$file" "$domain"
  check_services "$file" "$domain"
  check_duplicate_keys "$file" "$domain"
done

printf 'compose style tests: OK\n'
