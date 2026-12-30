#!/usr/bin/env bash
# glseven 端到端运行器：读取 ci/e2e/checks.tsv，按档案/模式/层执行探测并汇总。
#
# 退出码：0 全部通过；1 存在 FAIL；2 参数/档案/矩阵错误。SKIP 与 WARN 不影响退出码。
# 运行模式：--no-docker 或 docker info 失败时为外部模式（external），
# container/exec/exec-direct/mem 行记 SKIP；http/tcp 探针照常。
#
# 本脚本同时可被 source（ci/scripts/test-e2e-runner.sh）：
# 底部守卫保证只有直接执行时才运行 e2e_main。
set -uo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
E2E_MATRIX="${E2E_MATRIX:-$E2E_ROOT/ci/e2e/checks.tsv}"
E2E_HOST="${E2E_HOST:-127.0.0.1}"
E2E_TIMEOUT="${E2E_TIMEOUT:-8}"
E2E_LAYERS="" E2E_BUDGET=0 E2E_VERBOSE=0 E2E_REPORT="" E2E_DRY_RUN=0 E2E_NO_DOCKER=0
E2E_TOTAL=0 E2E_PASS=0 E2E_FAIL=0 E2E_SKIP=0 E2E_WARN=0
E2E_PROFILE="" E2E_MODE="" E2E_HELP=0
E2E_ACTUAL="" E2E_ROW_ERROR="" E2E_F=() E2E_NF=0 E2E_LINE=0

e2e_usage() {
  cat <<'EOF'
用法：bash ci/e2e-test.sh [选项]
  --profile P   档案（local|sit）；缺省读取 .glseven-profile
  --layer L     只跑指定层（L1..L5，可逗号分隔或重复指定）
  --no-docker   强制外部模式（跳过 container/exec/exec-direct/mem）
  --budget      启用 L5 内存预算断言（不加时 mem 行记 SKIP）
  --verbose     输出运行环境摘要
  --report PATH 追加纯文本报告到文件
  --dry-run     只打印将执行的 DRY 行，不执行探测
  --help        显示本帮助
环境变量：E2E_HOST（默认 127.0.0.1）、E2E_TIMEOUT（默认 8）、E2E_MATRIX（矩阵路径）
EOF
}

e2e_die() {
  printf 'Error: %s\n' "$*" >&2
  exit 2
}

# 所有输出同时追加到 --report 指定的文件。
e2e_out() {
  printf '%s\n' "$*"
  if [ -n "$E2E_REPORT" ]; then
    printf '%s\n' "$*" >> "$E2E_REPORT"
  fi
}

# TAB 分隔行的拆分器。不用 `IFS=$'\t' read`：TAB 属于 IFS 空白字符，连续 TAB 会被
# 折叠，空列（target/arg/body 等）会整体错位。这里逐列截取以保留空列。
# 末尾的 \r 来自 CRLF 检出（Windows core.autocrlf=true），先剥离。
e2e_split_row() {
  local rest="${1%$'\r'}" i=0
  E2E_F=()
  while :; do
    case "$rest" in
      *$'\t'*)
        E2E_F[$i]="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
        i=$((i + 1))
        ;;
      *)
        E2E_F[$i]="$rest"
        break
        ;;
    esac
  done
  E2E_NF=${#E2E_F[@]}
}

# 逗号列表 $1 是否包含 $2（不依赖 IFS，空元素自然不匹配）。
e2e_list_has() {
  case ",$1," in
    *",$2,"*) return 0 ;;
  esac
  return 1
}

# 逗号列表的每个非空元素是否都在允许集合 $2 内。
e2e_list_allowed() {
  local rest="$1" item
  [ -n "$rest" ] || return 1
  while :; do
    case "$rest" in
      *,*) item="${rest%%,*}"; rest="${rest#*,}" ;;
      *) item="$rest"; rest="" ;;
    esac
    [ -n "$item" ] || return 1
    e2e_list_has "$2" "$item" || return 1
    [ -n "$rest" ] || break
  done
  return 0
}

e2e_valid_layer_list() {
  e2e_list_allowed "$1" "L1,L2,L3,L4,L5"
}

e2e_parse_args() {
  E2E_HELP=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --profile)
        [ "$#" -ge 2 ] && [ -n "$2" ] || { e2e_usage >&2; return 2; }
        E2E_PROFILE="$2"
        shift 2
        ;;
      --profile=*)
        E2E_PROFILE="${1#*=}"
        [ -n "$E2E_PROFILE" ] || { e2e_usage >&2; return 2; }
        shift
        ;;
      --layer)
        [ "$#" -ge 2 ] || { e2e_usage >&2; return 2; }
        e2e_valid_layer_list "$2" || { printf 'Error: 非法层：%s\n' "$2" >&2; e2e_usage >&2; return 2; }
        E2E_LAYERS="${E2E_LAYERS:+$E2E_LAYERS,}$2"
        shift 2
        ;;
      --layer=*)
        e2e_valid_layer_list "${1#*=}" || { printf 'Error: 非法层：%s\n' "${1#*=}" >&2; e2e_usage >&2; return 2; }
        E2E_LAYERS="${E2E_LAYERS:+$E2E_LAYERS,}${1#*=}"
        shift
        ;;
      --no-docker) E2E_NO_DOCKER=1; shift ;;
      --budget) E2E_BUDGET=1; shift ;;
      --verbose) E2E_VERBOSE=1; shift ;;
      --report)
        [ "$#" -ge 2 ] && [ -n "$2" ] || { e2e_usage >&2; return 2; }
        E2E_REPORT="$2"
        shift 2
        ;;
      --report=*)
        E2E_REPORT="${1#*=}"
        [ -n "$E2E_REPORT" ] || { e2e_usage >&2; return 2; }
        shift
        ;;
      --dry-run) E2E_DRY_RUN=1; shift ;;
      --help|-h) E2E_HELP=1; shift ;;
      *) e2e_usage >&2; return 2 ;;
    esac
  done
  return 0
}

# --profile > .glseven-profile；两者都没有时报错（退出码 2）。
# 档案文件缺失只 WARN 并继续：CI 检出里没有私密 .env.*，缺凭据的检查会自然失败或 SKIP。
e2e_load_profile() {
  local profile="${E2E_PROFILE:-}" saved="" env_file
  if [ -z "$profile" ] && [ -f "$E2E_ROOT/.glseven-profile" ]; then
    saved="$(tr -d '[:space:]' < "$E2E_ROOT/.glseven-profile")"
    profile="$saved"
  fi
  if [ -z "$profile" ]; then
    printf 'Error: no profile selected; use --profile local|sit\n' >&2
    return 2
  fi
  case "$profile" in
    *[!a-z0-9_-]*)
      printf 'Error: invalid profile name: %s\n' "$profile" >&2
      return 2
      ;;
  esac
  E2E_PROFILE="$profile"
  env_file="$E2E_ROOT/.env.$profile"
  if [ -f "$env_file" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  else
    e2e_out "WARN 档案文件 .env.$profile 不存在，跳过环境变量加载（CI 无私密档案）"
  fi
  return 0
}

e2e_detect_mode() {
  if [ "$E2E_NO_DOCKER" = 1 ]; then
    E2E_MODE="external"
    return 0
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    E2E_MODE="host"
  else
    E2E_MODE="external"
    e2e_out "WARN Docker 不可用，按外部模式运行（container/exec/exec-direct/mem 行将 SKIP）"
  fi
}

# 与 common/compose-list.sh 的 is_apple_silicon 规则一致：amd64 ELK 无法在 Rosetta 下运行。
e2e_apple_silicon_skip() {
  [ "$(uname -s)" = "Darwin" ] && [ "$(uname -m)" = "arm64" ] || return 1
  case ",elk,filebeat," in
    *",$1,"*) return 0 ;;
  esac
  return 1
}

e2e_row_in_profile_layer() {
  local profiles="$1" layer="$2"
  if [ "$profiles" != "all" ]; then
    e2e_list_has "$profiles" "${E2E_PROFILE:-}" || return 1
  fi
  if [ -n "${E2E_LAYERS:-}" ]; then
    e2e_list_has "$E2E_LAYERS" "$layer" || return 1
  fi
  return 0
}

# e2e_row_applies <type> <profiles> <modes> <layer>
e2e_row_applies() {
  local type="$1" profiles="$2" modes="$3" layer="$4"
  e2e_row_in_profile_layer "$profiles" "$layer" || return 1
  case "$modes" in
    both) ;;
    host) [ "$E2E_MODE" = "host" ] || return 1 ;;
    external) [ "$E2E_MODE" = "external" ] || return 1 ;;
    *) return 1 ;;
  esac
  if [ "$type" = "mem" ] && [ "$E2E_BUDGET" != 1 ]; then
    return 1
  fi
  return 0
}

e2e_allowed_codes() {
  local actual="$1" want="$2" code
  local IFS=,
  for code in $want; do
    [ "$code" = "$actual" ] && return 0
  done
  return 1
}

# body 规则为空表示不校验；前缀 ! 表示否定匹配（必须不匹配）。
# 用 here-string 而不是 printf | grep -q：大响应在首行命中后 grep 提前退出，
# pipefail 下上游 printf 会因 SIGPIPE(141) 使整条管道失败。
e2e_body_ok() {
  local re="$1" body="$2"
  [ -n "$re" ] || return 0
  case "$re" in
    '!'*)
      if grep -qE -- "${re#!}" <<< "$body"; then
        return 1
      fi
      return 0
      ;;
  esac
  grep -qE -- "$re" <<< "$body"
}

e2e_redact() {
  printf '%s\n' "$1" | sed -E 's/glrt-[A-Za-z0-9_.-]+/glrt-***/g'
}

e2e_valid_row() {
  local layer name type target port arg expect body profiles modes severity
  E2E_ROW_ERROR=""
  # 矩阵行 11 或 12 列：11 列表示省略尾部空 note（Task 1 的矩阵约定）。
  if [ "$E2E_NF" -lt 11 ] || [ "$E2E_NF" -gt 12 ]; then
    E2E_ROW_ERROR="列数应为 11/12，实际 $E2E_NF"
    return 1
  fi
  layer="${E2E_F[0]}"
  name="${E2E_F[1]}"
  type="${E2E_F[2]}"
  target="${E2E_F[3]}"
  port="${E2E_F[4]}"
  arg="${E2E_F[5]}"
  expect="${E2E_F[6]}"
  body="${E2E_F[7]}"
  profiles="${E2E_F[8]}"
  modes="${E2E_F[9]}"
  severity="${E2E_F[10]}"

  case "$layer" in
    L[1-5]) ;;
    *) E2E_ROW_ERROR="layer 非法：$layer"; return 1 ;;
  esac
  [ -n "$name" ] || { E2E_ROW_ERROR="name 为空"; return 1; }
  case "$type" in
    container|http|tcp|exec|exec-direct|mem) ;;
    *) E2E_ROW_ERROR="type 非法：$type"; return 1 ;;
  esac
  if [ "$profiles" != "all" ]; then
    e2e_list_allowed "$profiles" "local,sit" || { E2E_ROW_ERROR="profiles 非法：$profiles"; return 1; }
  fi
  case "$modes" in
    both|host|external) ;;
    *) E2E_ROW_ERROR="modes 非法：$modes"; return 1 ;;
  esac
  case "$severity" in
    fail|warn) ;;
    *) E2E_ROW_ERROR="severity 非法：$severity"; return 1 ;;
  esac

  case "$type" in
    container)
      [ -n "$target" ] || { E2E_ROW_ERROR="container 行缺少 target"; return 1; }
      case "$expect" in
        healthy|running) ;;
        *) E2E_ROW_ERROR="container 的 expect 必须是 healthy|running：$expect"; return 1 ;;
      esac
      ;;
    http)
      case "$port" in
        ''|*[!0-9]*) E2E_ROW_ERROR="http 行 port 非法：$port"; return 1 ;;
      esac
      [ -n "$expect" ] || { E2E_ROW_ERROR="http 行缺少 expect"; return 1; }
      ;;
    tcp)
      case "$port" in
        ''|*[!0-9]*) E2E_ROW_ERROR="tcp 行 port 非法：$port"; return 1 ;;
      esac
      ;;
    exec|exec-direct)
      [ -n "$target" ] && [ -n "$arg" ] || { E2E_ROW_ERROR="$type 行缺少 target/arg"; return 1; }
      [ -n "$expect" ] || { E2E_ROW_ERROR="$type 行缺少 expect"; return 1; }
      ;;
    mem)
      case "$expect" in
        ''|*[!0-9]*) E2E_ROW_ERROR="mem 的预算必须是 MiB 整数：$expect"; return 1 ;;
      esac
      ;;
  esac
  return 0
}

e2e_probe_container() {
  local target="$1" expect="$2" status health
  if e2e_apple_silicon_skip "$target"; then
    E2E_ACTUAL="Apple Silicon 无法运行该镜像"
    return 77
  fi
  status="$(docker inspect -f '{{.State.Status}}' "$target" 2>/dev/null)" || {
    E2E_ACTUAL="expected=$expect actual=missing"
    return 1
  }
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$target" 2>/dev/null || printf 'none')"
  if [ "$expect" = "running" ]; then
    if [ "$status" = "running" ]; then
      E2E_ACTUAL="running"
      return 0
    fi
    E2E_ACTUAL="expected=running actual=${status:-unknown}"
    return 1
  fi
  if [ "$health" = "healthy" ]; then
    E2E_ACTUAL="healthy"
    return 0
  fi
  if [ "$health" = "none" ]; then
    E2E_ACTUAL="expected=healthy actual=no-healthcheck(${status:-unknown})"
  else
    E2E_ACTUAL="expected=healthy actual=${health}"
  fi
  return 1
}

e2e_probe_http() {
  local target="$1" port="$2" path="$3" expect="$4" bodyre="$5"
  local bodyfile code body attempt snippet
  if ! command -v curl >/dev/null 2>&1; then
    E2E_ACTUAL="(缺少 curl)"
    return 1
  fi
  bodyfile="$(mktemp "${TMPDIR:-/tmp}/e2e-http.XXXXXX")" || {
    E2E_ACTUAL="(mktemp 失败)"
    return 1
  }
  attempt=1
  while [ "$attempt" -le 2 ]; do
    if [ "$target" = "_" ]; then
      code="$(curl -sS -m "$E2E_TIMEOUT" -o "$bodyfile" -w '%{http_code}' \
        "http://$E2E_HOST:$port$path" 2>/dev/null)" || true
    else
      code="$(curl -sS -m "$E2E_TIMEOUT" -o "$bodyfile" -w '%{http_code}' \
        -H "Host: $target" "http://$E2E_HOST:$port$path" 2>/dev/null)" || true
    fi
    [ -n "$code" ] || code="000"
    body="$(cat "$bodyfile" 2>/dev/null || true)"
    if e2e_allowed_codes "$code" "$expect" && e2e_body_ok "$bodyre" "$body"; then
      rm -f "$bodyfile"
      E2E_ACTUAL="$code"
      return 0
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -le 2 ] && sleep 1
  done
  rm -f "$bodyfile"
  if ! e2e_allowed_codes "$code" "$expect"; then
    E2E_ACTUAL="expected=$expect actual=$code"
  else
    snippet="${body%%$'\n'*}"
    snippet="${snippet:0:160}"
    [ -n "$snippet" ] || snippet="(空响应)"
    E2E_ACTUAL="expected=body:$bodyre actual=$snippet"
  fi
  return 1
}

e2e_probe_tcp() {
  local target="$1" port="$2" expect="$3" host
  host="${target:-$E2E_HOST}"
  if command -v nc >/dev/null 2>&1; then
    if nc -z -w 3 "$host" "$port" >/dev/null 2>&1; then
      E2E_ACTUAL="open"
      return 0
    fi
  elif bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1; then
    E2E_ACTUAL="open"
    return 0
  fi
  E2E_ACTUAL="expected=$expect actual=closed"
  return 1
}

# 命令失败不直接判 FAIL：只比较合并输出的 ERE（与设计 §6.3 一致）。
# 同样用 here-string，避免大输出下 grep -q 早退触发 pipefail+SIGPIPE。
e2e_judge_output() {
  local out="$1" rc="$2" expect="$3" snippet
  if grep -qE -- "$expect" <<< "$out"; then
    E2E_ACTUAL="rc=$rc"
    return 0
  fi
  snippet="${out%%$'\n'*}"
  snippet="${snippet:0:160}"
  [ -n "$snippet" ] || snippet="(无输出)"
  E2E_ACTUAL="expected=$expect actual=$snippet"
  return 1
}

# 功能检查需要的 profile 凭据变量：只对本进程已设置的变量追加 `-e VAR`（不带值），
# 值由 docker CLI 从运行器环境继承，不出现在命令行参数或输出里。
e2e_probe_exec() {
  local target="$1" arg="$2" expect="$3" out rc
  local env_args=()
  if e2e_apple_silicon_skip "$target"; then
    E2E_ACTUAL="Apple Silicon 无法运行该镜像"
    return 77
  fi
  if [ "${LDAP_ADMIN_PASSWORD+x}" = "x" ]; then env_args+=(-e LDAP_ADMIN_PASSWORD); fi
  if [ "${MYSQL_ROOT_PASSWORD+x}" = "x" ]; then env_args+=(-e MYSQL_ROOT_PASSWORD); fi
  if [ "${POSTGRES_ROOT_PASSWORD+x}" = "x" ]; then env_args+=(-e POSTGRES_ROOT_PASSWORD); fi
  if [ "${MONGO_ROOT_USERNAME+x}" = "x" ]; then env_args+=(-e MONGO_ROOT_USERNAME); fi
  if [ "${MONGO_ROOT_PASSWORD+x}" = "x" ]; then env_args+=(-e MONGO_ROOT_PASSWORD); fi
  if [ "${RABBITMQ_DEFAULT_USER+x}" = "x" ]; then env_args+=(-e RABBITMQ_DEFAULT_USER); fi
  if [ "${RABBITMQ_DEFAULT_PASS+x}" = "x" ]; then env_args+=(-e RABBITMQ_DEFAULT_PASS); fi
  if [ "${REDIS_PASSWORD+x}" = "x" ]; then env_args+=(-e REDIS_PASSWORD); fi
  if [ "${#env_args[@]}" -gt 0 ]; then
    out="$(docker exec "${env_args[@]}" "$target" sh -c "$arg" 2>&1)"
  else
    out="$(docker exec "$target" sh -c "$arg" 2>&1)"
  fi
  rc=$?
  e2e_judge_output "$out" "$rc" "$expect"
}

e2e_probe_exec_direct() {
  local target="$1" arg="$2" expect="$3" out rc
  set -f
  out="$(docker exec "$target" $arg 2>&1)"
  rc=$?
  set +f
  e2e_judge_output "$out" "$rc" "$expect"
}

# docker stats 的 "123.4MiB" / "1.234GiB" / "0B" → MiB 整数。
e2e_mem_to_mib() {
  printf '%s\n' "$1" | awk '
    {
      if (match($0, /^[0-9]+([.][0-9]+)?/)) {
        n = substr($0, 1, RLENGTH) + 0
        u = substr($0, RLENGTH + 1)
      } else {
        print 0
        exit
      }
      if (u == "GiB") n *= 1024
      else if (u == "TiB") n *= 1048576
      else if (u == "KiB") n /= 1024
      else if (u == "B") n /= 1048576
      printf "%.0f\n", n
    }
  '
}

# mem 行 target 为空时，对矩阵内当前档案适用的全部 container 行求和。
e2e_mem_targets() {
  local line seen=" " target
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    e2e_split_row "$line"
    [ "$E2E_NF" -ge 11 ] || continue
    [ "${E2E_F[2]}" = "container" ] || continue
    if [ "${E2E_F[8]}" != "all" ] && ! e2e_list_has "${E2E_F[8]}" "${E2E_PROFILE:-}"; then
      continue
    fi
    target="${E2E_F[3]}"
    [ -n "$target" ] || continue
    # Apple Silicon 上无法运行的镜像不计入合计，否则预算断言在本机永远失败。
    e2e_apple_silicon_skip "$target" && continue
    case "$seen" in
      *" $target "*) continue ;;
    esac
    seen="$seen$target "
    printf '%s\n' "$target"
  done < "$E2E_MATRIX"
}

e2e_probe_mem() {
  local target="$1" budget="$2" names usage name used
  local sum=0 found=0 expected_count=0 mib
  if [ -n "$target" ] && e2e_apple_silicon_skip "$target"; then
    E2E_ACTUAL="Apple Silicon 无法运行该镜像"
    return 77
  fi
  if [ -n "$target" ]; then
    names="$target"
    expected_count=1
  else
    names="$(e2e_mem_targets)"
    expected_count="$(printf '%s\n' "$names" | awk 'NF { c++ } END { print c + 0 }')"
  fi
  if [ "$expected_count" -eq 0 ] || [ -z "$names" ]; then
    E2E_ACTUAL="expected=<=${budget}MiB actual=(无容器可统计)"
    return 1
  fi
  # shellcheck disable=SC2086
  usage="$(docker stats --no-stream --format '{{.Name}}|{{.MemUsage}}' $names 2>/dev/null || true)"
  while IFS='|' read -r name used; do
    [ -n "$name" ] || continue
    mib="$(e2e_mem_to_mib "${used%% *}")"
    sum=$((sum + mib))
    found=$((found + 1))
  done <<< "$usage"
  if [ "$found" -eq 0 ]; then
    if [ "$expected_count" -eq 1 ]; then
      E2E_ACTUAL="expected=<=${budget}MiB actual=missing"
    else
      E2E_ACTUAL="expected=<=${budget}MiB actual=(无统计数据)"
    fi
    return 1
  fi
  if [ "$found" -ne "$expected_count" ]; then
    E2E_ACTUAL="expected=<=${budget}MiB actual=${sum}MiB（仅 ${found}/${expected_count} 个容器）"
    return 1
  fi
  if [ "$sum" -le "$budget" ]; then
    E2E_ACTUAL="${sum}MiB/${budget}MiB"
    return 0
  fi
  E2E_ACTUAL="expected=<=${budget}MiB actual=${sum}MiB"
  return 1
}

e2e_skip_reason() {
  local type="$1" profiles="$2" modes="$3" layer="$4"
  if ! e2e_row_in_profile_layer "$profiles" "$layer"; then
    if [ "$profiles" != "all" ] && ! e2e_list_has "$profiles" "${E2E_PROFILE:-}"; then
      printf '（档案 %s 不适用：%s）' "$E2E_PROFILE" "$profiles"
    else
      printf '（层过滤：%s）' "$E2E_LAYERS"
    fi
    return 0
  fi
  case "$modes" in
    host|external)
      if [ "$E2E_MODE" != "$modes" ]; then
        printf '（模式 %s 不适用：%s）' "$E2E_MODE" "$modes"
        return 0
      fi
      ;;
  esac
  if [ "$type" = "mem" ] && [ "$E2E_BUDGET" != 1 ]; then
    printf '（需 --budget）'
    return 0
  fi
  printf '（不适用）'
}

# e2e_run_row <layer> <name> <type> <target> <port> <arg> <expect> <body>
#             <profiles> <modes> <severity> [note]
e2e_run_row() {
  local layer="$1" name="$2" type="$3" target="$4" port="$5" arg="$6" expect="$7"
  local body="$8" profiles="$9" modes="${10}" severity="${11}" note="${12:-}"
  local rc detail
  E2E_TOTAL=$((E2E_TOTAL + 1))
  if ! e2e_row_applies "$type" "$profiles" "$modes" "$layer"; then
    E2E_SKIP=$((E2E_SKIP + 1))
    e2e_out "SKIP $name $(e2e_skip_reason "$type" "$profiles" "$modes" "$layer")"
    return 0
  fi
  E2E_ACTUAL=""
  case "$type" in
    container) e2e_probe_container "$target" "$expect" ;;
    http) e2e_probe_http "$target" "$port" "$arg" "$expect" "$body" ;;
    tcp) e2e_probe_tcp "$target" "$port" "$expect" ;;
    exec) e2e_probe_exec "$target" "$arg" "$expect" ;;
    exec-direct) e2e_probe_exec_direct "$target" "$arg" "$expect" ;;
    mem) e2e_probe_mem "$target" "$expect" ;;
    *) E2E_ACTUAL="未知类型：$type"; false ;;
  esac
  rc=$?
  detail="$(e2e_redact "$E2E_ACTUAL")"
  case "$rc" in
    0)
      E2E_PASS=$((E2E_PASS + 1))
      e2e_out "PASS $name $detail"
      ;;
    77)
      E2E_SKIP=$((E2E_SKIP + 1))
      e2e_out "SKIP $name $detail"
      ;;
    *)
      if [ "$severity" = "warn" ]; then
        E2E_WARN=$((E2E_WARN + 1))
        e2e_out "WARN $name $detail${note:+（$note）}"
      else
        E2E_FAIL=$((E2E_FAIL + 1))
        e2e_out "FAIL $name $detail"
      fi
      ;;
  esac
  return 0
}

e2e_run_matrix() {
  local line cur_layer=""
  E2E_LINE=0
  while IFS= read -r line; do
    E2E_LINE=$((E2E_LINE + 1))
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    e2e_split_row "$line"
    e2e_valid_row || e2e_die "矩阵第 $E2E_LINE 行非法：$E2E_ROW_ERROR"
    if [ -n "$E2E_LAYERS" ] && ! e2e_list_has "$E2E_LAYERS" "${E2E_F[0]}"; then
      continue
    fi
    if [ "${E2E_F[0]}" != "$cur_layer" ]; then
      cur_layer="${E2E_F[0]}"
      e2e_out ""
      e2e_out "== $cur_layer =="
    fi
    e2e_run_row "${E2E_F[0]}" "${E2E_F[1]}" "${E2E_F[2]}" "${E2E_F[3]}" "${E2E_F[4]}" \
      "${E2E_F[5]}" "${E2E_F[6]}" "${E2E_F[7]}" "${E2E_F[8]}" "${E2E_F[9]}" \
      "${E2E_F[10]}" "${E2E_F[11]:-}"
  done < "$E2E_MATRIX"
}

# 只打印将执行的行（同样受档案/模式/层/预算过滤），不执行探测。
e2e_dry_run() {
  local line printed=0
  E2E_LINE=0
  while IFS= read -r line; do
    E2E_LINE=$((E2E_LINE + 1))
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    e2e_split_row "$line"
    e2e_valid_row || e2e_die "矩阵第 $E2E_LINE 行非法：$E2E_ROW_ERROR"
    if e2e_row_applies "${E2E_F[2]}" "${E2E_F[8]}" "${E2E_F[9]}" "${E2E_F[0]}"; then
      e2e_out "DRY ${E2E_F[0]} ${E2E_F[1]} ${E2E_F[2]}"
      printed=$((printed + 1))
    fi
  done < "$E2E_MATRIX"
  if [ "$printed" -eq 0 ]; then
    e2e_out "INFO 没有选中任何行（检查 --profile/--layer/--budget 与运行模式）"
  fi
}

e2e_summary() {
  e2e_out ""
  e2e_out "总计 $E2E_TOTAL / 通过 $E2E_PASS / 失败 $E2E_FAIL / 跳过 $E2E_SKIP / 警告 $E2E_WARN"
}

e2e_main() {
  e2e_parse_args "$@" || exit 2
  if [ "$E2E_HELP" = 1 ]; then
    e2e_usage
    exit 0
  fi
  [ -f "$E2E_MATRIX" ] || e2e_die "矩阵文件不存在：$E2E_MATRIX"
  if [ -n "$E2E_REPORT" ]; then
    : >> "$E2E_REPORT" || e2e_die "无法写入报告文件：$E2E_REPORT"
  fi
  e2e_load_profile || exit 2
  e2e_detect_mode
  if [ "$E2E_VERBOSE" = 1 ]; then
    e2e_out "INFO 档案=$E2E_PROFILE 模式=$E2E_MODE 矩阵=$E2E_MATRIX 主机=$E2E_HOST 超时=${E2E_TIMEOUT}s 层=${E2E_LAYERS:-全部} 预算=$E2E_BUDGET"
  fi
  if [ "$E2E_DRY_RUN" = 1 ]; then
    e2e_dry_run
    exit 0
  fi
  e2e_run_matrix
  e2e_summary
  if [ "$E2E_FAIL" -gt 0 ]; then
    exit 1
  fi
  exit 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  e2e_main "$@"
fi
