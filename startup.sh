#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common/docker-volume.sh
source "$SCRIPT_DIR/common/docker-volume.sh"

# 档案选择：--profile > .glseven-profile > 报错。
PROFILE=""
PROFILE_SET=0
POSITIONAL_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile|-p)
      [ $# -ge 2 ] || { echo "Error: --profile requires a value"; exit 2; }
      PROFILE="$2"; PROFILE_SET=1; shift 2 ;;
    --profile=*)
      PROFILE="${1#*=}"; PROFILE_SET=1; shift ;;
    --*)
      echo "Error: unknown option: $1"; exit 2 ;;
    *)
      POSITIONAL_DIR="$1"; shift ;;
  esac
done

# shellcheck source=common/profile.sh
source "$SCRIPT_DIR/common/profile.sh"
require_profile_value || exit 2
PROFILE="$(select_profile "$SCRIPT_DIR" "$PROFILE")" || exit 1
PROFILE_FILE="$(profile_file "$SCRIPT_DIR" "$PROFILE")"
if [ ! -f "$PROFILE_FILE" ]; then
  echo "Error: profile file not found: $PROFILE_FILE"
  if [ -f "${PROFILE_FILE}.example" ]; then
    echo "Hint: cp ${PROFILE_FILE}.example ${PROFILE_FILE}"
  else
    echo "Hint: create ${PROFILE_FILE} (see .env.local.example for the keys)"
  fi
  exit 1
fi
printf '%s\n' "$PROFILE" > "$SCRIPT_DIR/$ACTIVE_PROFILE_FILE"
export PROFILE PROFILE_FILE

# 优先级：显式数据目录 > 已导出的 DOCKER_VOLUME > 档案 > 平台默认值。
# macOS 根卷只读，因此无配置时落在 $HOME/docker/glseven，而不是 /docker。
export DOCKER_VOLUME="$(
  resolve_docker_volume "$SCRIPT_DIR" "$POSITIONAL_DIR" "$(uname -s)" "$HOME" "$PROFILE_FILE"
)"

# shellcheck source=common/compose-list.sh
source "$SCRIPT_DIR/common/compose-list.sh"
# shellcheck source=common/legacy-cleanup.sh
source "$SCRIPT_DIR/common/legacy-cleanup.sh"
# shellcheck source=common/preflight.sh
source "$SCRIPT_DIR/common/preflight.sh"
# shellcheck source=common/runtime-config.sh
source "$SCRIPT_DIR/common/runtime-config.sh"
cd "$SCRIPT_DIR"

echo "==========================================="
echo "启动 GLSeven Docker 容器..."
echo "Profile: $PROFILE"
echo "DOCKER_VOLUME: $DOCKER_VOLUME"
echo "==========================================="

compose() {
  docker compose --env-file "$PROFILE_FILE" "$@"
}

start_compose_group() {
  local group="$1"
  local -a services=()
  local svc

  if [[ "$group" == "observability" ]] &&
    is_apple_silicon "$(uname -s)" "$(uname -m)"; then
    echo "WARN: Apple Silicon cannot run the amd64 ELK image; skipping elk/filebeat."
    echo "WARN: observability continues with prometheus/grafana only."
    compose -f "${group}/docker-compose.yml" stop elk filebeat >/dev/null 2>&1 || true
    services=("${COMPOSE_SERVICES_OBSERVABILITY_APPLE_SILICON[@]}")
  fi

  # platform 域含 sit-only 服务（GitLab/Runner）：local 先清残留，再启动其余服务。
  if [[ "$group" == "platform" ]] && ! profile_includes_devops; then
    echo "Skipping sit-only services (${PLATFORM_SIT_ONLY_SERVICES[*]})..."
    compose -f "${group}/docker-compose.yml" rm -sf "${PLATFORM_SIT_ONLY_SERVICES[@]}" >/dev/null 2>&1 || true
    local service_list
    if ! service_list="$(compose -f "${group}/docker-compose.yml" config --services)"; then
      echo "Error: 无法解析 ${group} 的服务清单，拒绝继续（避免误启动 sit-only 服务）。" >&2
      exit 1
    fi
    while IFS= read -r svc; do
      [ -n "$svc" ] || continue
      case " ${PLATFORM_SIT_ONLY_SERVICES[*]} " in
        *" $svc "*) ;;
        *) services+=("$svc") ;;
      esac
    done <<< "$service_list"
    if [ "${#services[@]}" -eq 0 ]; then
      echo "Error: ${group} 服务清单为空，拒绝继续（否则会启动全部服务，含 sit-only）。" >&2
      exit 1
    fi
  fi

  compose -f "${group}/docker-compose.yml" up -d --remove-orphans "${services[@]}"
}

# 部署前置自愈与预检（幂等）：目录权限 / .env / vm.max_map_count / 孤儿网桥 / registry 镜像（ghcr+quay）/ 端口占用 / 日志轮转
run_preflight

# 存量宿主交接：先删旧 project/退役容器，避免同名或复用中的静态 IP 冲突（清理早于 BASE）。
cleanup_legacy_containers

# chown 仅在 Linux 宿主上有意义；macOS(Docker Desktop) 非 root 无法 chown，降级为警告（VirtioFS 由 VM 侧处理 uid 映射）
chown_dir() {
  local dir="$1" uid="$2"
  if ! chown -R "$uid" "$dir" 2>/dev/null; then
    echo "WARN: chown -R $uid $dir failed (non-root or unsupported platform), continuing..."
  fi
}

# 只改目录本身属主、不递归：GitLab 的 config/logs/data 由多个服务用户共同持有
# （git=998、gitlab-redis=997、gitlab-psql=996…），递归 chown 会破坏既有文件属主。
chown_top() {
  local dir="$1" uid="$2"
  if ! chown "$uid" "$dir" 2>/dev/null; then
    echo "WARN: chown $uid $dir failed (non-root or unsupported platform), continuing..."
  fi
}

# 创建必要的目录并设置权限（目录创建失败仍致命）
# 表驱动：每条为 "<相对 DOCKER_VOLUME 的路径> <宿主属主 uid> [top]"。新增非 root 容器时在此加一行即可，
# 无需改下面的创建/授权/恢复 mode 三段逻辑（原先散在四处硬编码，易漏，2026-09-21 审查后收敛）。
# top 表示只 chown 顶层目录、不递归：GitLab 的 config/logs/data 由多个服务用户共同持有，
# 递归 chown 会把 redis(997)/postgresql(996) 的既有文件刷成 998，重部署后这两个服务无法启动
# （2026-11-22 sit 重部署实测：dump.rdb Permission denied，gitlab-ctl status 两者 down）。
# 属主 uid 依据：nexus3=200、prometheus=65534(nobody)、grafana=472、kafka=1000、phpldapadmin=82(www-data)、gitlab=998、openldap=911（v2 镜像 USER ldap）、openmaic=1001（上游 Dockerfile USER nextjs）、postgres=999（postgres:19.0 镜像 postgres 用户）。
# elk 镜像 sebp/elk:9.5.2 内 ES 以 uid 991 运行（ES_UID=991），数据目录必须是 991：
# 属主为 1000 时 ES 无法写入，会因 data-path 健康检查失败而拒绝参选 master，Kibana 恒 503
# （2026-11-22 sit 实测）。
# kafka 是 2026-09-21 修复「数据不落盘」时新增：设了 KAFKA_LOG_DIRS 后 compose 会预建
# /var/lib/kafka/data 挂载点，属主不是 1000(appuser) 则 broker 起不来。
DIR_SPECS=(
  "nexus3/data 200"
  "prometheus/data 65534"
  "grafana/data 472"
  "elk/data 991"
  "kafka/data 1000"
  "kafka/secrets 1000"
  "kafka/shared-config 1000"
  "iptv/migu 0"
  "phpldapadmin 82"
  "phpldapadmin/sessions 82"
  "phpldapadmin/logs 82"
  "openldap/data 911"
  "openldap/config 911"
  "openldap/certs 911"
  "gitlab/config 0 top"
  "gitlab/logs 998 top"
  "gitlab/data 998 top"
  "gitlab-runner/config 0"
  "gitlab-runner/home 0"
  "openmaic/data 1001"
  "postgres/data 999"
  "minio/data 0"
)

echo "Creating directories..."
for spec in "${DIR_SPECS[@]}"; do
  read -r rel uid mode <<< "$spec"
  dir="$DOCKER_VOLUME/$rel"
  mkdir -p "$dir" || { echo "Error: Failed to create directory $dir"; exit 1; }
  if [ "$mode" = "top" ]; then
    chown_top "$dir" "$uid"
  else
    chown_dir "$dir" "$uid"
  fi
done

# fnOS(trimacl) 等存储层会把新建目录权限位剥成 000（实测 mkdir/touch 均然；dockerd 代建的 bind 源
# 目录不受影响），非 root 容器（上述全部）随即 Permission denied 崩溃循环或 500；
# preflight 的数据目录修复跑在本块之前、fresh 卷场景恒空转，须在此显式恢复 mode（幂等）。
chmod 755 "$DOCKER_VOLUME" 2>/dev/null || echo "WARN: chmod 755 $DOCKER_VOLUME failed, continuing..."
for spec in "${DIR_SPECS[@]}"; do
  read -r rel _mode <<< "$spec"
  dir="$DOCKER_VOLUME/$rel"
  chmod 755 "$dir" 2>/dev/null || echo "WARN: chmod 755 $dir failed, continuing..."
done

# OpenLDAP v2 自签 TLS 证书（幂等；缺失时用 openssl 生成到 $DOCKER_VOLUME/openldap/certs，供 636 LDAPS 使用）
ensure_openldap_tls_certs

# 按 profile 渲染运行时配置（生成物放在 ${DOCKER_VOLUME}/runtime/<component>/，见 common/runtime-config.sh）
render_runtime_config

# 创建 Docker 网络（幂等，已存在则跳过）
if ! docker network inspect glseven &>/dev/null; then
  echo "Creating Docker network glseven..."
  docker network create --driver=bridge --subnet=172.18.0.0/16 glseven
else
  echo "Network glseven already exists, skipping."
fi

# 启动基础设施服务
echo "Starting base services..."
for group in "${COMPOSE_FILES_BASE[@]}"; do
  start_compose_group "$group" || { echo "Error: ${group} services failed to start"; exit 1; }
  echo "✓ ${group} services started"
done

# 等待 MySQL 健康检查通过（keycloak / nacos / xxl-job-admin 依赖 MySQL 完成初始化）
echo "Waiting for MySQL to be healthy..."
MYSQL_WAIT_TIMEOUT=120
MYSQL_WAIT_COUNT=0
until [ "$(docker inspect -f '{{.State.Health.Status}}' mysql 2>/dev/null)" = "healthy" ]; do
  MYSQL_WAIT_COUNT=$((MYSQL_WAIT_COUNT + 1))
  if [ "$MYSQL_WAIT_COUNT" -ge "$MYSQL_WAIT_TIMEOUT" ]; then
    echo "Error: MySQL did not become healthy within ${MYSQL_WAIT_TIMEOUT} seconds. Aborting."
    exit 1
  fi
  echo "  MySQL not ready yet (${MYSQL_WAIT_COUNT}s)..."
  sleep 1
done
echo "✓ MySQL is healthy"

# 启动依赖 MySQL 的服务
echo "Starting deferred services..."
for group in "${COMPOSE_FILES_DEFERRED[@]}"; do
  start_compose_group "$group" || { echo "Error: ${group} services failed to start"; exit 1; }
  echo "✓ ${group} services started"
done

# 启动导航门户（最后一批）
echo "Starting portal..."
for group in "${COMPOSE_FILES_PORTAL[@]}"; do
  start_compose_group "$group" || { echo "Error: ${group} services failed to start"; exit 1; }
  echo "✓ ${group} services started"
done

echo "==========================================="
echo "所有服务已启动！"
echo "==========================================="
