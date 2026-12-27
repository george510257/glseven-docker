#!/bin/bash
# 运行时配置渲染（由 startup.sh 在 preflight 之后 source 引入）：
# 模板中的 ${KEY} 占位符从 gitignored profile（$PROFILE_FILE）读取并渲染到
# ${DOCKER_VOLUME}/runtime/<component>/，避免凭据以明文或占位符形式进入 tracked 文件。
# 仅读取 profile 文本，绝不 source（值里的 & / \ $ ` 等字符不会被 shell 解释）。

# 非 profile 键、由目标程序在运行时替换的占位符（空格分隔）。
# RabbitMQ LDAP 配置里的 ${username} 由 RabbitMQ 在每次登录时替换为登录名，渲染时必须原样保留。
RUNTIME_PASSTHROUGH_VARS="username"

# 每项一行 "SRC_RELPATH|DST_ABS_PATH|OWNER:GROUP|MODE"（MODE 省略时默认 600）。
# 后续任务按需追加条目；SRC_RELPATH 相对 $SCRIPT_DIR 解析。
# startup.sh 先解析 DOCKER_VOLUME 再 source 本文件；:- 兜底只避免测试提前 source 时触发 set -u。
RUNTIME_RENDER_ITEMS=(
  "infra/rabbitmq/conf.d/10-ldap.conf.tmpl|${DOCKER_VOLUME:-}/runtime/rabbitmq/10-ldap.conf|999:999"
  "observability/mysqld-exporter/conf/my.cnf.tmpl|${DOCKER_VOLUME:-}/runtime/mysqld-exporter/my.cnf|65534:65534"
  "security/keycloak/import/glseven-realm.json.tmpl|${DOCKER_VOLUME:-}/runtime/keycloak/glseven-realm.json|1000:1000"
)

# 从 $PROFILE_FILE 读取 KEY= 的值（去首尾引号）；缺失/空返回非零。
profile_value() {
  local key="${1:-}"
  local profile="${PROFILE_FILE:-}"
  local line trimmed raw value="" found=0

  [ -n "$key" ] || return 1
  [ -n "$profile" ] && [ -f "$profile" ] || return 1

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      ''|'#'*) continue ;;
    esac
    trimmed="${line#"${line%%[![:space:]]*}"}"
    case "$trimmed" in
      export[[:space:]]*)
        trimmed="${trimmed#export}"
        trimmed="${trimmed#"${trimmed%%[![:space:]]*}"}"
        ;;
    esac
    case "$trimmed" in
      "$key="*)
        raw="${trimmed#"$key="}"
        raw="${raw%"${raw##*[![:space:]]}"}"
        case "$raw" in
          \"*\")
            raw="${raw#\"}"
            raw="${raw%\"}"
            ;;
          \'*\')
            raw="${raw#\'}"
            raw="${raw%\'}"
            ;;
        esac
        value="$raw"
        found=1
        ;;
    esac
  done < "$profile"

  if [ "$found" -eq 1 ] && [ -n "$value" ]; then
    printf '%s\n' "$value"
    return 0
  fi
  return 1
}

# 转义 sed 替换串中的 \ & /，使任意 profile 值都能原样写入。
_runtime_sed_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's%[&/]%\\&%g'
}

_runtime_is_passthrough() {
  local name
  for name in ${RUNTIME_PASSTHROUGH_VARS:-}; do
    [ "${1:-}" = "$name" ] && return 0
  done
  return 1
}

# 剔除允许原样保留的 ${...} 后，文件里是否仍有未解析的 ${ 占位符。
_runtime_has_unresolved_placeholder() {
  local file="$1" line name
  while IFS= read -r line || [ -n "$line" ]; do
    for name in ${RUNTIME_PASSTHROUGH_VARS:-}; do
      line="${line//\$\{$name\}/}"
    done
    case "$line" in
      *'${'*) return 0 ;;
    esac
  done < "$file"
  return 1
}

# 把 <SRC> 中 ${KEY} 替换为 profile_value KEY 并写出 <DST>；
# profile 键缺失/为空或结果仍含未解析的 ${...}（RUNTIME_PASSTHROUGH_VARS 除外）时报错。
render_template() {
  local src="${1:-}" dst="${2:-}"
  if [ -z "$src" ] || [ -z "$dst" ]; then
    echo "Error: render_template requires SRC and DST" >&2
    return 1
  fi
  if [ ! -f "$src" ]; then
    echo "Error: template not found: $src" >&2
    return 1
  fi

  local keys key value escaped expr sed_script=""
  keys="$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$src" | tr -d '${}' | sort -u || true)"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if _runtime_is_passthrough "$key"; then
      continue
    fi
    if ! value="$(profile_value "$key")"; then
      echo "Error: profile key $key is missing or empty (template: $src)" >&2
      return 1
    fi
    escaped="$(_runtime_sed_escape "$value")"
    printf -v expr 's/\\${%s}/%s/g' "$key" "$escaped"
    if [ -n "$sed_script" ]; then
      sed_script="$sed_script"$'\n'"$expr"
    else
      sed_script="$expr"
    fi
  done <<< "$keys"

  local out="${dst}.tmp.$$"
  ( umask 077; : > "$out" ) || {
    echo "Error: cannot create $out" >&2
    return 1
  }
  if [ -n "$sed_script" ]; then
    if ! sed -e "$sed_script" "$src" > "$out"; then
      rm -f "$out"
      echo "Error: failed to render $src" >&2
      return 1
    fi
  else
    if ! cat "$src" > "$out"; then
      rm -f "$out"
      echo "Error: failed to copy $src" >&2
      return 1
    fi
  fi
  if _runtime_has_unresolved_placeholder "$out"; then
    rm -f "$out"
    echo "Error: unresolved \${...} placeholder remains in $src" >&2
    return 1
  fi
  if ! mv -f "$out" "$dst"; then
    rm -f "$out"
    echo "Error: failed to write $dst" >&2
    return 1
  fi
}

# 遍历 RUNTIME_RENDER_ITEMS：创建 runtime 目录（700）、渲染模板、chmod 600，
# 并尽力 chown OWNER:GROUP（非 root 环境失败时静默忽略）。
render_runtime_config() {
  if [ -z "${DOCKER_VOLUME:-}" ]; then
    echo "Error: DOCKER_VOLUME is not set" >&2
    return 1
  fi
  if [ -z "${SCRIPT_DIR:-}" ]; then
    echo "Error: SCRIPT_DIR is not set" >&2
    return 1
  fi

  local runtime_root="$DOCKER_VOLUME/runtime"
  if ! mkdir -p "$runtime_root"; then
    echo "Error: failed to create directory $runtime_root" >&2
    return 1
  fi
  if ! chmod 700 "$runtime_root" 2>/dev/null; then
    echo "WARN: chmod 700 $runtime_root failed, continuing..." >&2
  fi

  local item src_rel dst owner mode src dst_dir
  for item in ${RUNTIME_RENDER_ITEMS[@]+"${RUNTIME_RENDER_ITEMS[@]}"}; do
    [ -n "$item" ] || continue
    IFS='|' read -r src_rel dst owner mode <<< "$item"
    if [ -z "$src_rel" ] || [ -z "$dst" ]; then
      echo "Error: invalid runtime render item: $item" >&2
      return 1
    fi
    src="$SCRIPT_DIR/$src_rel"
    dst_dir="$(dirname "$dst")"
    if ! mkdir -p "$dst_dir"; then
      echo "Error: failed to create directory $dst_dir" >&2
      return 1
    fi
    if ! render_template "$src" "$dst"; then
      echo "Error: failed to render runtime config $dst from $src" >&2
      return 1
    fi
    mode="${mode:-600}"
    if ! chmod "$mode" "$dst" 2>/dev/null; then
      echo "Error: chmod $mode $dst failed" >&2
      return 1
    fi
    if [ -n "$owner" ]; then
      chown "$owner" "$dst" 2>/dev/null || true
    fi
  done
}
