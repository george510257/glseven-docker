#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../common/compose-list.sh
source "$ROOT/common/compose-list.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# sit 门控：排除名单是唯一数据源，startup 用 config --services 动态求差集
[ "${PLATFORM_SIT_ONLY_SERVICES[*]}" = "gitlab gitlab-runner" ] ||
  fail "PLATFORM_SIT_ONLY_SERVICES 应为 (gitlab gitlab-runner)"
( PROFILE=sit; profile_includes_devops ) || fail "sit 档案必须包含 GitLab"
( PROFILE=local; profile_includes_devops ) && fail "local 档案不得包含 GitLab"
( PROFILE=''; profile_includes_devops ) && fail "未选档案不得包含 GitLab"
( unset PROFILE; profile_includes_devops ) && fail "PROFILE 未设置不得包含 GitLab"
grep -q 'PLATFORM_SIT_ONLY_SERVICES' "$ROOT/startup.sh" || fail "startup.sh 未使用排除名单"
grep -q 'config --services' "$ROOT/startup.sh" || fail "startup.sh 未动态求服务清单"
grep -q 'rm -sf' "$ROOT/startup.sh" || fail "startup.sh 未清理 sit 残留"
grep -q '服务清单为空' "$ROOT/startup.sh" || fail "startup.sh 缺少空清单 fail-fast（否则会启动全部 platform）"
! grep -q '^    profiles:' "$ROOT/platform/docker-compose.yml" ||
  fail "platform compose 不应使用 compose profiles"

build_shutdown_groups
[ "${SHUTDOWN_GROUPS[*]}" = "infra observability security platform apps portal" ] ||
  fail "shutdown 顺序必须覆盖 6 个域"
grep -q -- '--remove-orphans' "$ROOT/shutdown.sh" ||
  fail "shutdown.sh 必须清理孤儿容器"
grep -q 'network_removed' "$ROOT/shutdown.sh" ||
  fail "shutdown.sh 必须记录网络移除结果"
grep -q '网络 glseven 保留' "$ROOT/shutdown.sh" ||
  fail "shutdown.sh 必须区分网络保留的最终横幅"
grep -q 'still in use' "$ROOT/shutdown.sh" ||
  fail "shutdown.sh 必须打印网络占用者"
! grep -q 'gitlab-runner/cache' "$ROOT/startup.sh" ||
  fail "startup.sh 不应创建未挂载的 gitlab-runner/cache"
grep -q -- '--remove-orphans' "$ROOT/startup.sh" ||
  fail "startup.sh 的 up 必须带 --remove-orphans"
grep -q 'com.docker.compose.project' "$ROOT/common/legacy-cleanup.sh" ||
  fail "缺少旧 compose project 标签判定"
for script in startup.sh shutdown.sh; do
  grep -q 'cleanup_legacy_containers' "$ROOT/$script" || fail "$script 未调用旧容器清理"
done
for name in apisix etcd ollama open-webui; do
  grep -q "$name" "$ROOT/common/legacy-cleanup.sh" || fail "退役服务清理缺少 $name"
done

for dir in gitlab/config gitlab/logs gitlab/data gitlab-runner/config gitlab-runner/home; do
  grep -q "\"$dir " "$ROOT/startup.sh" || fail "DIR_SPECS 缺少 $dir"
done
# GitLab 的多用户数据目录必须标记 top（非递归 chown）：递归会破坏 redis/postgresql 文件属主，
# 重部署后两者无法启动（2026-11-22 sit 实测）。
for dir in gitlab/config gitlab/logs gitlab/data; do
  grep -q "\"$dir [0-9]* top\"" "$ROOT/startup.sh" || fail "DIR_SPECS 的 $dir 必须标记 top"
done
# elk 镜像内 ES 以 uid 991 运行，属主错会因 data-path 健康检查失败导致 Kibana 503（2026-11-22 sit 实测）。
grep -q '"elk/data 991"' "$ROOT/startup.sh" || fail "DIR_SPECS 的 elk/data 必须是 991"
grep -q '"openmaic/data 1001"' "$ROOT/startup.sh" || fail "DIR_SPECS 的 openmaic/data 必须是 1001"
grep -q '"postgres/data 999"' "$ROOT/startup.sh" || fail "DIR_SPECS 的 postgres/data 必须是 999"
! grep -q '"openmaic/postgres' "$ROOT/startup.sh" || fail "DIR_SPECS 不应再有 openmaic/postgres"

printf 'compose-list tests: OK\n'
