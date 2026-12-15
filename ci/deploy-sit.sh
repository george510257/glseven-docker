#!/usr/bin/env bash
# sit 部署：把宿主仓库切到目标提交，重放编排并验证。
# 由 GitLab CI 的 deploy:sit / deploy:sit:rollback 调用；也支持 DRY_RUN=1 本地演练。
set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/vol1/1000/glseven-docker}"
DEPLOY_UID="${DEPLOY_UID:-1000}"
TARGET_SHA="${TARGET_SHA:-${CI_COMMIT_SHA:-}}"
REPO_URL="${CI_REPOSITORY_URL:-}"
DRY_RUN="${DRY_RUN:-0}"
# root 在作业容器里对 admin 属主的宿主仓库会触发 git 的 dubious ownership，
# 每条 git 命令显式信任部署目录。
GIT_SAFE=(-c safe.directory="$DEPLOY_DIR")

[[ -n "$TARGET_SHA" ]] || { echo "Error: TARGET_SHA (or CI_COMMIT_SHA) is required" >&2; exit 2; }

run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '+ %s\n' "$*"
  else
    "$@"
  fi
}

if [[ "$DRY_RUN" != "1" ]]; then
  [[ -n "$REPO_URL" ]] || { echo "Error: CI_REPOSITORY_URL is required" >&2; exit 2; }
  run git "${GIT_SAFE[@]}" -C "$DEPLOY_DIR" fetch --prune "$REPO_URL" \
    "+refs/heads/develop:refs/remotes/origin/develop" "+refs/tags/*:refs/tags/*"
  git "${GIT_SAFE[@]}" -C "$DEPLOY_DIR" cat-file -e "$TARGET_SHA^{commit}" ||
    { echo "Error: $TARGET_SHA is not reachable from develop or tags" >&2; exit 1; }
  run git "${GIT_SAFE[@]}" -C "$DEPLOY_DIR" checkout -f "$TARGET_SHA"
  run chown -R "$DEPLOY_UID:$DEPLOY_UID" "$DEPLOY_DIR"
else
  run git "${GIT_SAFE[@]}" -C "$DEPLOY_DIR" fetch --prune "$REPO_URL" \
    "+refs/heads/develop:refs/remotes/origin/develop" "+refs/tags/*:refs/tags/*"
  run git "${GIT_SAFE[@]}" -C "$DEPLOY_DIR" checkout -f "$TARGET_SHA"
  run chown -R "$DEPLOY_UID:$DEPLOY_UID" "$DEPLOY_DIR"
fi

# 2026-12 迁移守卫：旧 devops project 的 GitLab 正在跑本作业。
# 若未先手工迁移，startup.sh 的旧容器清理会删掉它并把流水线中途掐断。
if [[ "$DRY_RUN" != "1" ]] && command -v docker >/dev/null 2>&1; then
  legacy_project="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' gitlab 2>/dev/null || true)"
  if [[ "$legacy_project" == "devops" ]]; then
    echo "Error: 检测到旧 devops project 的 GitLab；请先在宿主完成 2026-12 手工迁移（见 README「2026-12 迁移动」与 runbook），再重试部署。" >&2
    exit 1
  fi
fi

# compose 版本守卫：config-hash 算法随 compose 版本变化，作业内版本与创建容器时的
# 版本不同时，`up -d` 会把全部容器判为配置漂移并重建（含 GitLab——作业结果回报
# 失败，流水线卡在 running）。版本一致是硬约束：宿主升级 compose 后同步改镜像标签。
if [[ "$DRY_RUN" != "1" ]] && command -v docker >/dev/null 2>&1; then
  job_compose_version="$(docker compose version --short 2>/dev/null || true)"
  job_compose_version="${job_compose_version#v}"
  for container in mysql nginx; do
    container_compose_version="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.version"}}' "$container" 2>/dev/null || true)"
    [[ -n "$container_compose_version" && -n "$job_compose_version" ]] || continue
    if [[ "$container_compose_version" != "$job_compose_version" ]]; then
      echo "Error: 作业内 docker compose 为 ${job_compose_version}，但容器 ${container} 由 ${container_compose_version} 创建；版本不一致会触发全量重建（含 GitLab）。请让 .gitlab-ci.yml 的 image 与宿主 compose 版本一致后重试。" >&2
      exit 1
    fi
  done
fi

run bash "$DEPLOY_DIR/startup.sh" --profile sit
run docker exec nginx nginx -t
run docker exec nginx nginx -s reload
run bash "$DEPLOY_DIR/ci/smoke-test.sh"
