#!/bin/bash
# 部署前置自愈与预检（由 startup.sh source 引入；全部幂等，已满足条件的项直接跳过）：
# 1. fix_dir_permissions   Linux 上修复部署/数据目录权限位（NAS 网页上传易出现 000，root 可操作
#                          但容器内非 root uid 读 bind mount 会 Permission denied）。
#                          特别保护 rabbitmq 的 .erlang.cookie（erlang 强制要求 600 且属主为容器
#                          内 rabbitmq uid=999，宽权限会导致 BOOT FAILED）。
#                          并把 .env 收紧为 600（含全部组件凭据，不得因 go+rX 递归放权泄露）。
# 2. ensure_profile_file   校验 .env.<profile> 存在且含全部必填键（见 PROFILE_REQUIRED_KEYS），chmod 600，
#                          并对弱口令/全网卡发布/过渡期 tracked 明文告警（SECURITY_STRICT=1 阻断）。
# 3. ensure_max_map_count  Linux 上保证 vm.max_map_count ≥ 262144（Elasticsearch bootstrap 硬性
#                          要求，fnOS/Debian 默认 65530），过低则 sysctl -w 并持久化 /etc/sysctl.conf。
# 4. clean_orphan_bridges  删除孤儿 docker 网桥（接口 br-<id> 存在但对应 network 已被删除）：
#                          残留的同网段直连路由会抢走在用网络的流量，导致发布端口宿主/外部均不通
#                          （特征：容器间互访正常，宿主本机与外部访问全部超时）。
# 5. pull_registry_images  ghcr.io / quay.io 镜像本地缺失时，先经国内镜像代理拉取再 retag 回原名
#                          （直连在部分网络环境稳定超时）；镜像已在本地则跳过。
# 6. check_published_ports 预检 portal 发布端口：被宿主服务（Linux: 非 docker-proxy；macOS: 非
#                          docker 自身监听）占用时提前报错，避免 nginx up 失败后才暴露。
# 7. ensure_docker_log_rotation Linux 上幂等写入 /etc/docker/daemon.json 默认日志轮转
#                          （json-file 50m × 3），防长期运行 NAS 磁盘被 docker 日志吃满。
# 8. check_service_consistency 校验「新增服务须同步的 5 处」是否齐全（委托 common/check-consistency.sh），
#                          只告警不阻断：漏 hosts 条目表现为「浏览器打不开」，无配置报错，须提前暴露。
# 平台约定：1/3/4/7 仅 Linux 执行（macOS Docker Desktop 的 bind mount 权限由 VM 侧处理，
# 且无 sysctl/ip/ss 等命令，daemon.json 走 GUI 配置）；2/5/8 跨平台；6 跨平台（macOS 用 lsof）。

# 镜像代理清单：每行 "<registry> <mirror1> <mirror2> ..."，按序尝试命中即止；
# 全部失败兜底直连。均以 <mirror>/<owner>/<repo> 前缀形式代理。
# quay 行可用性依据 2026-09-10 实测（Task 1 结论 C/D）。
PREFLIGHT_REGISTRY_MIRRORS=(
  "ghcr.io ghcr.m.daocloud.io ghcr.nju.edu.cn"
  "quay.io quay.m.daocloud.io"
)

# Elasticsearch bootstrap 对 max_map_count 的最低要求
PREFLIGHT_MAX_MAP_COUNT=262144

# daemon.json 默认日志轮转参数
PREFLIGHT_LOG_MAX_SIZE=50m
PREFLIGHT_LOG_MAX_FILE=3

# profile 必填键：startup.sh 的 preflight 与相关测试共用这一份清单。
PROFILE_REQUIRED_KEYS=(
  DOCKER_VOLUME
  DOCKER_ROOT_DIR
  REDIS_PASSWORD
  PORT_BIND_IP
  GRAFANA_ADMIN_PASSWORD
  XXL_JOB_GROUP_ACCESS_TOKEN
  KEYCLOAK_ADMIN_PASSWORD
  MYSQL_ROOT_PASSWORD
  MYSQL_XXL_PASSWORD
  MYSQL_NACOS_PASSWORD
  MYSQL_KEYCLOAK_PASSWORD
  MYSQL_EXPORTER_PASSWORD
  POSTGRES_ROOT_PASSWORD
  MINIO_ROOT_USER
  MINIO_ROOT_PASSWORD
  MINIO_ATHENA_ACCESS_KEY
  MINIO_ATHENA_SECRET_KEY
  MONGO_ROOT_USERNAME
  MONGO_ROOT_PASSWORD
  MONGO_EXPRESS_USERNAME
  MONGO_EXPRESS_PASSWORD
  RABBITMQ_DEFAULT_USER
  RABBITMQ_DEFAULT_PASS
  LDAP_ADMIN_PASSWORD
  LDAP_ADMIN_PASSWORD_HASH
  NACOS_SERVICE_PASSWORD
  NACOS_AUTH_TOKEN
  NACOS_AUTH_IDENTITY_KEY
  NACOS_AUTH_IDENTITY_VALUE
  PHPLDAPADMIN_APP_KEY
  MOONTV_USERNAME
  MOONTV_PASSWORD
  OPENMAIC_POSTGRES_PASSWORD
  OPENMAIC_ACCESS_CODE
  KEYCLOAK_CLIENT_SECRET_GRAFANA
  KEYCLOAK_CLIENT_SECRET_GITLAB
  KEYCLOAK_CLIENT_SECRET_PORTAINER
)

preflight_on_linux() { [ "$(uname -s)" = "Linux" ]; }

# 收紧含凭据的 .env 与 .env.*（保留 *.example 的可读性）
tighten_env_permissions() {
  local envf
  for envf in "$SCRIPT_DIR/.env" "$SCRIPT_DIR"/.env.*; do
    case "$envf" in *.example) continue ;; esac
    [ -f "$envf" ] || continue
    chmod 600 "$envf" 2>/dev/null || echo "WARN: chmod 600 $envf failed, continuing..."
  done
}

# 1) 目录权限：部署目录递归修复（代码文件体积小）；数据目录仅修顶层（深层目录由 startup.sh 的
#    mkdir/chown_dir 与容器自建生成，且数据目录可能很大不宜每次 -R 遍历）
fix_dir_permissions() {
  preflight_on_linux || return 0
  echo "Preflight 1/8: fixing permissions..."
  chmod -R u+rwX,go+rX "$SCRIPT_DIR" 2>/dev/null || echo "WARN: chmod -R $SCRIPT_DIR failed (need root?), continuing..."
  # 档案含全部组件凭据，不得因上面的 go+rX 递归放权被同机用户读取
  tighten_env_permissions
  if [ -d "$DOCKER_VOLUME" ]; then
    chmod u+rwX,go+rX "$DOCKER_VOLUME" 2>/dev/null || echo "WARN: chmod $DOCKER_VOLUME failed, continuing..."
    local cookie="$DOCKER_VOLUME/rabbitmq/data/.erlang.cookie"
    if [ -f "$cookie" ]; then
      chown 999:999 "$cookie" 2>/dev/null || true
      chmod 600 "$cookie" 2>/dev/null || echo "WARN: chmod 600 $cookie failed, rabbitmq may fail to boot"
    fi
  fi
}

# OpenLDAP v2 自签 TLS 证书（复刻 v1 镜像启动时自动生成的行为）：v2 镜像不再自动生成证书，
# 而 OPENLDAP_BOOTSTRAP_TLS=true + OPENLDAP_URLS 的 ldaps://:636 需要容器内
# /container/services/openldap/assets/certs/{tls.crt,tls.key,ca.crt}。由 startup.sh 在创建目录后调用。
# 幂等：证书与私钥已存在则保留（不轮换），仅缺 ca.crt 时从 tls.crt 复制。
ensure_openldap_tls_certs() {
  [ -n "${DOCKER_VOLUME:-}" ] || return 0
  local certs_dir="$DOCKER_VOLUME/openldap/certs"
  local crt="$certs_dir/tls.crt" key="$certs_dir/tls.key" ca="$certs_dir/ca.crt"
  if [ -s "$crt" ] && [ -s "$key" ]; then
    if [ ! -s "$ca" ]; then
      if ! cp -f "$crt" "$ca"; then
        echo "Error: failed to copy $crt to $ca" >&2
        return 1
      fi
    fi
    return 0
  fi

  echo "Generating OpenLDAP self-signed TLS certificate in $certs_dir ..."
  if ! mkdir -p "$certs_dir"; then
    echo "Error: cannot create $certs_dir" >&2
    return 1
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    echo "Error: openssl is required to generate OpenLDAP TLS certificates in $certs_dir; install openssl or provide tls.crt/tls.key/ca.crt" >&2
    return 1
  fi

  local tmp_key="$certs_dir/.tls.key.tmp.$$" tmp_crt="$certs_dir/.tls.crt.tmp.$$" tmp_cfg="$certs_dir/.tls.cnf.tmp.$$"
  rm -f "$tmp_key" "$tmp_crt" "$tmp_cfg"
  # 配置文件而非 -subj "/CN=..."：避免 Windows Git Bash 把 /CN 当路径转换，并附带 SAN。
  if ! printf '%s\n' \
      '[req]' \
      'distinguished_name = dn' \
      'x509_extensions = v3' \
      'prompt = no' \
      '' \
      '[dn]' \
      'CN = openldap' \
      '' \
      '[v3]' \
      'subjectAltName = DNS:openldap, DNS:localhost, IP:127.0.0.1' > "$tmp_cfg"; then
    rm -f "$tmp_cfg"
    echo "Error: cannot write OpenSSL config $tmp_cfg" >&2
    return 1
  fi
  if ! openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
      -config "$tmp_cfg" -keyout "$tmp_key" -out "$tmp_crt" >/dev/null 2>&1; then
    rm -f "$tmp_cfg" "$tmp_key" "$tmp_crt"
    echo "Error: openssl failed to generate OpenLDAP self-signed TLS certificate" >&2
    return 1
  fi
  rm -f "$tmp_cfg"
  chmod 600 "$tmp_key" 2>/dev/null || echo "WARN: chmod 600 $tmp_key failed, continuing..."
  chmod 644 "$tmp_crt" 2>/dev/null || echo "WARN: chmod 644 $tmp_crt failed, continuing..."
  if ! mv -f "$tmp_key" "$key" || ! mv -f "$tmp_crt" "$crt"; then
    rm -f "$tmp_key" "$tmp_crt"
    echo "Error: failed to install generated OpenLDAP TLS certificate in $certs_dir" >&2
    return 1
  fi
  if ! cp -f "$crt" "$ca"; then
    echo "Error: failed to write $ca" >&2
    return 1
  fi
  chmod 644 "$ca" 2>/dev/null || echo "WARN: chmod 644 $ca failed, continuing..."
  if ! chown 911:911 "$key" "$crt" "$ca" 2>/dev/null; then
    # 非 root 宿主（macOS Docker Desktop）无法 chown 到容器 uid 911：放宽私钥读权限让容器可读。
    echo "WARN: chown 911:911 $certs_dir failed, continuing..."
    chmod 644 "$key" 2>/dev/null || echo "WARN: chmod 644 $key failed, continuing..."
  fi
  return 0
}

# 2) 配置档案校验（PROFILE_FILE 由 startup.sh / shutdown.sh 选择并导出）
#    安全告警只读解析 profile（不 source、不打印值）：默认 WARN 不阻断，SECURITY_STRICT=1 fail-closed。
warn_insecure_profile() {
  local profile="${PROFILE_FILE:-}"
  local root="${SCRIPT_DIR:-}"
  local warnings=0 pair key weak rel ldap_file matched
  local q="[\"']?"
  local secret_pattern='^[[:space:]]*(export[[:space:]]+)?["]?[A-Za-z0-9_.-]*(password|secret|token|app_key|pass|bindcredential)["]?[[:space:]]*[=:][[:space:]]*[^[:space:]]'
  # LDIF 中已哈希的 userPassword（{SSHA} 等）不算明文；未列出的前缀（如明文/未知格式）仍按 secret_pattern 告警。
  local ldap_hash_pattern='^[[:space:]]*userPassword:[[:space:]]*\{(SSHA|SSHA256|SSHA512|SHA|SHA256|SHA512|MD5|SMD5|ARGON2|PBKDF2|PBKDF2-SHA256|PBKDF2-SHA512|CRYPT)\}[A-Za-z0-9+/=._-]+[[:space:]]*$'
  local -a tracked_files=(
    infra/env/mysql.env
    infra/env/postgres.env
    infra/env/mongo.env
    infra/env/rabbitmq.env
    security/env/openldap.env
    security/env/phpldapadmin.env
    security/env/keycloak.env
    platform/env/nacos.env
    platform/env/mongo-express.env
    platform/env/gitlab.env
    apps/env/moontv.env
    apps/env/openmaic.env
    observability/grafana/conf/config/grafana.ini
  )
  [ -n "$profile" ] && [ -f "$profile" ] || return 0

  if grep -qE "^[[:space:]]*(export[[:space:]]+)?PORT_BIND_IP=${q}(0\\.0\\.0\\.0|::)${q}([[:space:]]|\$)" "$profile"; then
    echo "WARN: PORT_BIND_IP 绑定全部网卡，portal 将向所有网卡发布 27 个宿主端口；建议宿主防火墙限制或改 127.0.0.1"
    warnings=$((warnings + 1))
  fi

  for pair in \
    "REDIS_PASSWORD=glseven_redis_2024" \
    "GRAFANA_ADMIN_PASSWORD=admin" \
    "KEYCLOAK_ADMIN_PASSWORD=glseven_keycloak_2026" \
    "MYSQL_ROOT_PASSWORD=root" \
    "MYSQL_XXL_PASSWORD=xxl_job" \
    "MYSQL_NACOS_PASSWORD=nacos" \
    "MYSQL_KEYCLOAK_PASSWORD=keycloak" \
    "MYSQL_EXPORTER_PASSWORD=exporter" \
    "POSTGRES_ROOT_PASSWORD=postgres" \
    "MONGO_ROOT_PASSWORD=root" \
    "MONGO_EXPRESS_PASSWORD=admin" \
    "RABBITMQ_DEFAULT_PASS=admin" \
    "LDAP_ADMIN_PASSWORD=admin" \
    "NACOS_SERVICE_PASSWORD=nacos" \
    "MOONTV_PASSWORD=admin" \
    "OPENMAIC_POSTGRES_PASSWORD=openmaic-dev"; do
    key="${pair%%=*}"
    weak="${pair#*=}"
    if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=${q}${weak}${q}([[:space:]]|\$)" "$profile"; then
      echo "WARN: $key uses an insecure default value in $profile"
      warnings=$((warnings + 1))
    fi
  done

  # 过渡期：tracked 文件仍含明文凭据时告警（只看赋值行、忽略 #/; 注释，不打印值）。
  if [ -n "$root" ]; then
    for rel in "${tracked_files[@]}"; do
      [ -f "$root/$rel" ] || continue
      if grep -qiE "$secret_pattern" "$root/$rel"; then
        echo "WARN: tracked file $rel still contains plaintext credentials"
        warnings=$((warnings + 1))
      fi
    done
    # OpenLDAP bootstrap LDIF（含未来新增）：{SSHA} 等哈希值不误报，其余凭据赋值仍告警。
    for ldap_file in "$root"/security/openldap/bootstrap/*.ldif; do
      [ -f "$ldap_file" ] || continue
      rel="${ldap_file#"$root"/}"
      matched="$(grep -iE "$secret_pattern" "$ldap_file" | grep -vE "$ldap_hash_pattern" || true)"
      if [ -n "$matched" ]; then
        echo "WARN: tracked file $rel still contains plaintext credentials"
        warnings=$((warnings + 1))
      fi
    done
  fi

  if [ "$warnings" -gt 0 ] && [ "${SECURITY_STRICT:-0}" = "1" ]; then
    echo "Error: insecure profile settings detected (SECURITY_STRICT=1)" >&2
    exit 1
  fi
}

ensure_profile_file() {
  if [ -z "${PROFILE_FILE:-}" ]; then
    echo "Error: PROFILE_FILE is not set (internal)" >&2
    exit 1
  fi
  if [ ! -f "$PROFILE_FILE" ]; then
    echo "Error: profile file not found: $PROFILE_FILE" >&2
    echo "Hint: create $PROFILE_FILE from ${PROFILE_FILE}.example" >&2
    exit 1
  fi
  local key
  for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
    if ! grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=[^[:space:]]" "$PROFILE_FILE"; then
      echo "Error: $key is missing or empty in $PROFILE_FILE" >&2
      echo "Hint: append ${key}=<value> to $PROFILE_FILE (see ${PROFILE_FILE}.example); do not overwrite an existing profile" >&2
      exit 1
    fi
  done
  chmod 600 "$PROFILE_FILE" 2>/dev/null || echo "WARN: chmod 600 $PROFILE_FILE failed, continuing..."
  warn_insecure_profile
}

# 3) vm.max_map_count（仅过低时修改；已达标则跳过，重复执行无害）
ensure_max_map_count() {
  preflight_on_linux || return 0
  local current
  current=$(cat /proc/sys/vm/max_map_count 2>/dev/null) || { echo "WARN: cannot read vm.max_map_count, skipping"; return 0; }
  if [ "$current" -lt "$PREFLIGHT_MAX_MAP_COUNT" ]; then
    echo "Preflight 3/8: vm.max_map_count=$current too low, setting to $PREFLIGHT_MAX_MAP_COUNT..."
    sysctl -w "vm.max_map_count=$PREFLIGHT_MAX_MAP_COUNT" || { echo "Error: failed to set vm.max_map_count (need root)"; exit 1; }
    grep -q "vm.max_map_count" /etc/sysctl.conf 2>/dev/null || echo "vm.max_map_count=$PREFLIGHT_MAX_MAP_COUNT" >> /etc/sysctl.conf
    echo "Persisted to /etc/sysctl.conf"
  fi
}

# 4) 孤儿网桥：接口名 br-<network_id 前 12 位>，network inspect 查不到即孤儿，删除以释放被抢占的路由
clean_orphan_bridges() {
  preflight_on_linux || return 0
  local iface netid
  for iface in $(ls /sys/class/net 2>/dev/null | grep '^br-'); do
    netid="${iface#br-}"
    if ! docker network inspect "$netid" >/dev/null 2>&1; then
      echo "Preflight 4/8: removing orphan bridge $iface (docker network $netid not found)..."
      ip link del "$iface" || echo "WARN: failed to remove $iface, continuing..."
    fi
  done
}

# 5) ghcr.io / quay.io 镜像预拉取：从全部 compose 文件提取镜像引用，本地缺失时按
#    PREFLIGHT_REGISTRY_MIRRORS 逐代理尝试，全部失败兜底直连
pull_registry_images() {
  local img entry registry mirror mirror_img pulled
  for img in $(grep -hoE "image:[[:space:]]*(ghcr\.io|quay\.io)/[A-Za-z0-9_./:-]+" "$SCRIPT_DIR"/*/docker-compose.yml 2>/dev/null | awk '{print $2}' | sort -u); do
    docker image inspect "$img" >/dev/null 2>&1 && continue
    echo "Preflight 5/8: $img missing locally, pulling via mirror..."
    pulled=""
    for entry in "${PREFLIGHT_REGISTRY_MIRRORS[@]}"; do
      registry=${entry%% *}
      case "$img" in "$registry"/*) ;; *) continue ;; esac
      for mirror in ${entry#* }; do
        mirror_img="$mirror/${img#*/}"
        if docker pull "$mirror_img" && docker tag "$mirror_img" "$img"; then
          echo "Pulled $img via $mirror"
          pulled=1
          break
        fi
      done
      if [ -n "$pulled" ]; then break; fi
    done
    if [ -z "$pulled" ]; then
      echo "All mirrors failed for $img, trying direct pull..."
      docker pull "$img" || { echo "Error: unable to pull $img (mirrors and direct pull all failed)"; exit 1; }
    fi
  done
}

# 6) portal 发布端口预检：提取宿主端口，检查占用者；docker 自身监听属正常（幂等重启场景）。
#    Linux 用 ss（占用者进程名 docker-proxy），macOS 用 lsof（com.docker.backend），语义一致。
# 从 compose ports 提取宿主端口；兼容 "host:container" 与 "bind_ip:host:container"。
extract_host_ports() {
  grep -oE '"[^"]+:[0-9]+:[0-9]+"|"[0-9]+:[0-9]+"' "$1" 2>/dev/null |
    tr -d '"' | awk -F: '{print (NF >= 3 ? $(NF-1) : $1)}' | sort -un
}

check_published_ports() {
  local port occupier issues=0
  # 保守判定：任意地址上的同端口监听都视为冲突。PORT_BIND_IP=127.0.0.1 时，
  # 仅绑定 LAN IP 的进程理论上不冲突，但这种情况少见，保留保守语义。
  for port in $(extract_host_ports "$SCRIPT_DIR/portal/docker-compose.yml"); do
    if preflight_on_linux; then
      occupier=$(ss -tlnp 2>/dev/null | grep -E "[:.]$port[[:space:]]" | grep -oE '\(\("[a-zA-Z0-9_-]+"' | head -1 | tr -d '("')
      if [ -z "$occupier" ] || [ "$occupier" = "docker-proxy" ]; then continue; fi
    else
      if ! lsof +c0 -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then continue; fi
      # +c0 避免进程名截断（否则 com.docke… 匹配不上）；过滤 docker 自身监听
      # 边界：-iv docker 为子串放行，进程名含 docker 的无关占用会被误放行（lsof 行内空格进程名经 awk $1 亦有截断风险）——开发环境务实取舍，精确集合匹配留作后续
      occupier=$(lsof +c0 -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $1}' | sort -u | grep -iv docker | head -1)
      if [ -z "$occupier" ]; then continue; fi
    fi
    echo "Error: host port $port is occupied by '$occupier' (nginx portal will fail to bind)."
    echo "Hint: stop the conflicting host service, or remap the host-side port in portal/docker-compose.yml."
    issues=1
  done
  if [ "$issues" -ne 0 ]; then exit 1; fi
}

# 7) Docker 日志轮转：daemon.json 缺失时写入默认策略（json-file 50m × 3）；已存在但缺键时
#    只提示不代改（shell 手改 JSON 易损坏）；已配置则跳过。对宿主上全部容器生效，
#    且仅影响之后新建的容器（存量容器需重建才应用）。macOS 走 Docker Desktop GUI 配置。
ensure_docker_log_rotation() {
  preflight_on_linux || return 0
  local daemon_conf=/etc/docker/daemon.json
  if [ -f "$daemon_conf" ]; then
    if grep -q '"log-driver"' "$daemon_conf" && grep -q '"log-opts"' "$daemon_conf"; then
      return 0
    fi
    echo "Preflight 7/8: $daemon_conf exists but lacks log-driver/log-opts; merge manually, e.g.:"
    echo "  \"log-driver\": \"json-file\", \"log-opts\": { \"max-size\": \"$PREFLIGHT_LOG_MAX_SIZE\", \"max-file\": \"$PREFLIGHT_LOG_MAX_FILE\" }"
    return 0
  fi
  echo "Preflight 7/8: writing default log rotation to $daemon_conf ..."
  mkdir -p /etc/docker 2>/dev/null || { echo "WARN: cannot create /etc/docker, skipping log rotation setup"; return 0; }
  if ! printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "%s", "max-file": "%s" }\n}\n' \
       "$PREFLIGHT_LOG_MAX_SIZE" "$PREFLIGHT_LOG_MAX_FILE" > "$daemon_conf.tmp" 2>/dev/null; then
    rm -f "$daemon_conf.tmp"
    echo "WARN: failed to write $daemon_conf (need root?), skipping"
    return 0
  fi
  if ! mv "$daemon_conf.tmp" "$daemon_conf" 2>/dev/null; then
    rm -f "$daemon_conf.tmp"
    echo "WARN: failed to install $daemon_conf (mv failed), skipping"
    return 0
  fi
  echo "Log rotation written; reloading docker (applies to containers created afterwards)..."
  systemctl reload docker 2>/dev/null || echo "WARN: systemctl reload docker failed; restart docker to apply"
}

# 8) 服务同步一致性：新增服务须同步的 5 处（compose / portal vhost / stream 转发 / 门户卡片 /
#    README 的 hosts 清单）散落各文件，无机制保证不漏——此步机械校验，只告警不阻断
#    （漏 hosts 条目的失败现象是「浏览器打不开」而非配置报错，最难定位，必须提前报出来）。
check_service_consistency() {
  if [ -f "$SCRIPT_DIR/common/check-consistency.sh" ]; then
    # shellcheck source=common/check-consistency.sh
    bash "$SCRIPT_DIR/common/check-consistency.sh"
  else
    echo "  [!] common/check-consistency.sh 缺失，跳过同步一致性校验"
  fi
}

run_preflight() {
  echo "-------------------------------------------"
  echo "Preflight: permissions / profile / sysctl / bridges / registry images / ports / log rotation / consistency"
  echo "-------------------------------------------"
  fix_dir_permissions
  ensure_profile_file
  ensure_max_map_count
  clean_orphan_bridges
  pull_registry_images
  check_published_ports
  ensure_docker_log_rotation
  check_service_consistency
  echo "Preflight passed."
}
