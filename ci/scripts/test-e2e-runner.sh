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

# 矩阵每行都必须合法。
line_no=0
rows=0
while IFS= read -r line; do
  line_no=$((line_no + 1))
  case "$line" in ''|'#'*) continue ;; esac
  e2e_split_row "$line"
  e2e_valid_row || fail "矩阵第 $line_no 行非法：$E2E_ROW_ERROR"
  rows=$((rows + 1))
done < "$ROOT/ci/e2e/checks.tsv"
[ "$rows" -gt 0 ] || fail "检查矩阵为空"

# 矩阵 L1 container 行必须覆盖全部 compose 服务（container_name）。
services="$(
  for f in "$ROOT"/*/docker-compose.yml; do
    tr -d '\r' < "$f"
  done | awk '/container_name:/ {print $2}' | tr -d '"' | sort -u
)"
declared="$(awk -F'\t' '$1 == "L1" && $3 == "container" {print $4}' "$ROOT/ci/e2e/checks.tsv" | sort -u)"
[ "$services" = "$declared" ] || fail "L1 container 行与 compose 服务不一致"

# 门户发布的宿主端口必须全部被 http/tcp 行覆盖，反之亦然。
portal_ports="$(tr -d '\r' < "$ROOT/portal/docker-compose.yml" | awk -F: '/PORT_BIND_IP/ {print $3}' | sort -nu)"
matrix_ports="$(awk -F'\t' '$3 == "http" || $3 == "tcp" {print $5}' "$ROOT/ci/e2e/checks.tsv" | sort -nu)"
[ "$portal_ports" = "$matrix_ports" ] || fail "检查矩阵端口与门户宿主端口不一致"

# --help 与 --dry-run 在无 Docker、无 .env 档案时仍应成功（dry-run 只打印 DRY 行）。
bash "$ROOT/ci/e2e-test.sh" --help >/dev/null || fail "--help 失败"
dry="$(bash "$ROOT/ci/e2e-test.sh" --profile local --no-docker --dry-run)" || fail "--dry-run 失败"
printf '%s\n' "$dry" | grep -q '^DRY ' || fail "--dry-run 未输出 DRY 行"

# 非法层应返回退出码 2。
if bash "$ROOT/ci/e2e-test.sh" --layer L9 --profile local >/dev/null 2>&1; then
  fail "非法层应失败"
fi

printf 'e2e runner tests: OK\n'
