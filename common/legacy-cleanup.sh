#!/bin/bash
# 存量宿主交接清理（startup.sh / shutdown.sh 共用）。
#
# 背景：2026-12 的域归位与 IP 重排把 adminer/mongo-express 从 infra 搬到 platform，
# 把 GitLab/Runner 从 devops 并入 platform，并下线 apisix/etcd/ollama/open-webui。
# 旧 compose project 的容器会占住同名 container_name 或复用中的静态 IP，
# 新 project 的 up 会因 "name already in use"/"address already in use" 失败。
#
# 规则（幂等、稳态安全）：
# - adminer/mongo-express：仅当仍属于旧 infra project 时删除；归位后属于 platform，不会命中。
# - gitlab/gitlab-runner：仅当仍属于旧 devops project 时删除；新容器属于 platform。
# - apisix/etcd/ollama/open-webui：名字已退役，存在即删除。
cleanup_legacy_containers() {
  local name project label='{{index .Config.Labels "com.docker.compose.project"}}'

  for name in adminer mongo-express; do
    project="$(docker inspect -f "$label" "$name" 2>/dev/null || true)"
    if [ "$project" = "infra" ]; then
      echo "Removing legacy container $name (project: infra)..."
      docker rm -f "$name" >/dev/null 2>&1 || true
    fi
  done

  for name in gitlab gitlab-runner; do
    project="$(docker inspect -f "$label" "$name" 2>/dev/null || true)"
    if [ "$project" = "devops" ]; then
      echo "Removing legacy container $name (project: devops)..."
      docker rm -f "$name" >/dev/null 2>&1 || true
    fi
  done

  for name in apisix etcd ollama open-webui; do
    if docker inspect "$name" >/dev/null 2>&1; then
      echo "Removing retired container $name..."
      docker rm -f "$name" >/dev/null 2>&1 || true
    fi
  done
}
