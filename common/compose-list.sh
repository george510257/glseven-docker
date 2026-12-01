#!/bin/bash
# Compose 文件清单（唯一数据源）：
# - BASE：基础设施服务（infra：数据/消息；observability：监控栈），第一批启动。
# - DEFERRED：依赖 MySQL 就绪后再启动（security:keycloak、platform:nacos/xxl-job-admin 需要 MySQL 完成初始化；
#   apps 无 MySQL 依赖，随 DEFERRED 保持与旧批次一致）。
# - PORTAL：nginx 导航门户，最后启动（导航的目标服务先就绪）。
# 关闭时按启动顺序（BASE + DEFERRED + PORTAL）的逆序执行。
# GitLab/Runner 已并入 platform（与 Nexus 同属代码/制品仓库），仅 sit 档案启动，
# 由 startup.sh 的启动清单排除，不使用 compose profiles。

COMPOSE_FILES_BASE=(infra observability)
COMPOSE_FILES_DEFERRED=(security platform apps)
COMPOSE_FILES_PORTAL=(portal)

# platform 域中仅 sit 启动的服务：local 档案启动 platform 时从 config --services 里排除。
PLATFORM_SIT_ONLY_SERVICES=(gitlab gitlab-runner)

profile_includes_devops() {
  [ "${PROFILE:-}" = "sit" ]
}

# Apple Silicon 的 amd64 ELK 无法在 Rosetta 模拟层提供 seccomp；只启动可用的监控服务。
COMPOSE_SERVICES_OBSERVABILITY_APPLE_SILICON=(prometheus grafana node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter)

is_apple_silicon() {
  [[ "${1:-}" == "Darwin" && "${2:-}" == "arm64" ]]
}

# 关闭顺序：BASE + DEFERRED + PORTAL。
build_shutdown_groups() {
  SHUTDOWN_GROUPS=(
    "${COMPOSE_FILES_BASE[@]}"
    "${COMPOSE_FILES_DEFERRED[@]}"
    "${COMPOSE_FILES_PORTAL[@]}"
  )
}
