#!/usr/bin/env bash
# e2e 运行器（ci/e2e-test.sh）与检查矩阵（ci/e2e/checks.tsv）的静态测试。
# 不需要 Docker 与凭据档案：只测 source 守卫、行校验、dry-run 与矩阵覆盖。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../ci/e2e-test.sh
source "$ROOT/ci/e2e-test.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
TAB=$'\t'

# source 守卫：只加载函数，不执行 e2e_main。
command -v e2e_main >/dev/null 2>&1 || fail "source 后未定义 e2e_main"

# 逐列拆分必须保留空列（11 列）。
e2e_split_row "L1${TAB}postgres${TAB}container${TAB}postgres${TAB}${TAB}${TAB}healthy${TAB}${TAB}all${TAB}host${TAB}fail"
[ "$E2E_NF" -eq 11 ] || fail "e2e_split_row 应拆出 11 列，实际 $E2E_NF"
[ "${E2E_F[3]}" = "postgres" ] || fail "e2e_split_row 第 4 列错位：${E2E_F[3]}"
[ "${E2E_F[6]}" = "healthy" ] || fail "e2e_split_row 第 7 列错位：${E2E_F[6]}"

# CRLF 行尾（Windows 工作区 core.autocrlf=true）必须剥离，列数/字段不受影响。
e2e_split_row "L1${TAB}postgres${TAB}container${TAB}postgres${TAB}${TAB}${TAB}healthy${TAB}${TAB}all${TAB}host${TAB}fail"$'\r'
[ "$E2E_NF" -eq 11 ] || fail "e2e_split_row 对 CRLF 行应拆出 11 列，实际 $E2E_NF"
[ "${E2E_F[10]}" = "fail" ] || fail "e2e_split_row 未剥离行尾 CR：${E2E_F[10]}"
e2e_valid_row || fail "CRLF 行校验失败：$E2E_ROW_ERROR"

# body 规则：正向匹配、前缀 ! 否定、空规则不校验。
e2e_body_ok 'GlSeven 导航' 'xx GlSeven 导航 yy' || fail "e2e_body_ok 正向匹配失败"
if e2e_body_ok 'GlSeven' 'no match'; then fail "e2e_body_ok 应判不匹配"; fi
e2e_body_ok '!down' 'all up' || fail "e2e_body_ok 否定匹配失败"
if e2e_body_ok '!down' 'target is down'; then fail "e2e_body_ok 否定规则应判不匹配"; fi
e2e_body_ok '' '任意内容' || fail "e2e_body_ok 空规则应通过"

# 回归：大响应（>128KB）匹配在开头时，grep -q 提前退出不得因 pipefail+SIGPIPE 误判。
big_tail="$(awk 'BEGIN { for (i = 0; i < 140000; i++) printf "x" }')"
big_body="<title>OpenMAIC
${big_tail}"
e2e_body_ok '<title>OpenMAIC' "$big_body" || fail "e2e_body_ok 大响应正向匹配失败（疑似 SIGPIPE）"
if e2e_body_ok '!OpenMAIC' "$big_body"; then fail "e2e_body_ok 大响应否定分支误判为通过"; fi
e2e_judge_output "$big_body" 0 '<title>OpenMAIC' || fail "e2e_judge_output 大输出匹配失败"
if e2e_judge_output "$big_body" 0 'NOT_PRESENT'; then fail "e2e_judge_output 大输出应判不匹配"; fi

# 状态码集合匹配。
e2e_allowed_codes 200 200 || fail "e2e_allowed_codes 单值匹配失败"
e2e_allowed_codes 302 '200,302' || fail "e2e_allowed_codes 列表匹配失败"
if e2e_allowed_codes 404 '200,302'; then fail "e2e_allowed_codes 不应匹配 404"; fi

# docker stats 容量换算（MiB/GiB/KiB/B）。
[ "$(e2e_mem_to_mib '123.4MiB')" = "123" ] || fail "e2e_mem_to_mib MiB 失败：$(e2e_mem_to_mib '123.4MiB')"
[ "$(e2e_mem_to_mib '1.5GiB')" = "1536" ] || fail "e2e_mem_to_mib GiB 失败：$(e2e_mem_to_mib '1.5GiB')"
[ "$(e2e_mem_to_mib '2048KiB')" = "2" ] || fail "e2e_mem_to_mib KiB 失败：$(e2e_mem_to_mib '2048KiB')"
[ "$(e2e_mem_to_mib '1048576B')" = "1" ] || fail "e2e_mem_to_mib B 失败：$(e2e_mem_to_mib '1048576B')"

# 矩阵每行都必须合法。
line_no=0
rows=0
while IFS= read -r line; do
  line_no=$((line_no + 1))
  line="${line%$'\r'}"
  case "$line" in ''|'#'*) continue ;; esac
  e2e_split_row "$line"
  e2e_valid_row || fail "矩阵第 $line_no 行非法：$E2E_ROW_ERROR"
  rows=$((rows + 1))
done < "$ROOT/ci/e2e/checks.tsv"
[ "$rows" -gt 0 ] || fail "检查矩阵为空"

# 同一层内 name 唯一（L1/L2 等跨层可复用服务名，如 adminer）。
dup_names="$(tr -d '\r' < "$ROOT/ci/e2e/checks.tsv" | awk -F'\t' '!/^#/ && NF { k = $1 "\t" $2; if (seen[k]++) print k }')"
[ -z "$dup_names" ] || fail "矩阵存在重复 name：$dup_names"

# 矩阵 L1 container 行必须覆盖全部 compose 服务（container_name）。
services="$(
  for f in "$ROOT"/*/docker-compose.yml; do
    tr -d '\r' < "$f"
  done | awk '/container_name:/ {print $2}' | tr -d '"' | sort -u
)"
declared="$(tr -d '\r' < "$ROOT/ci/e2e/checks.tsv" | awk -F'\t' '$1 == "L1" && $3 == "container" {print $4}' | sort -u)"
[ "$services" = "$declared" ] || fail "L1 container 行与 compose 服务不一致"

# 门户发布的宿主端口必须全部被 http/tcp 行覆盖，反之亦然。
portal_ports="$(tr -d '\r' < "$ROOT/portal/docker-compose.yml" | awk -F: '/PORT_BIND_IP/ {print $3}' | sort -nu)"
matrix_ports="$(tr -d '\r' < "$ROOT/ci/e2e/checks.tsv" | awk -F'\t' '$3 == "http" || $3 == "tcp" {print $5}' | sort -nu)"
[ "$portal_ports" = "$matrix_ports" ] || fail "检查矩阵端口与门户宿主端口不一致"

# --help 与 --dry-run（含 --no-docker 组合）在无 Docker、无 .env 档案时仍应成功。
bash "$ROOT/ci/e2e-test.sh" --help >/dev/null || fail "--help 失败"
dry="$(bash "$ROOT/ci/e2e-test.sh" --profile local --no-docker --dry-run)" || fail "--dry-run 失败"
grep -q '^DRY ' <<< "$dry" || fail "--dry-run 未输出 DRY 行"

# 非法层应返回退出码 2。
rc=0
bash "$ROOT/ci/e2e-test.sh" --layer L9 --profile local >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "非法层应返回退出码 2，实际 $rc"

printf 'e2e runner tests: OK\n'
