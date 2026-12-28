#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
grep_file() { grep -q "$1" "$ROOT/$2" || fail "$2 缺少 $1"; }

[ -f "$ROOT/platform/docker-compose.yml" ] || fail "缺少 platform/docker-compose.yml"
grep_file '^  gitlab:$' platform/docker-compose.yml
grep_file '^  gitlab-runner:$' platform/docker-compose.yml
grep_file 'ipv4_address: 172.18.4.7' platform/docker-compose.yml
grep_file 'ipv4_address: 172.18.4.8' platform/docker-compose.yml
grep_file 'container_name: gitlab$' platform/docker-compose.yml
grep_file 'container_name: gitlab-runner$' platform/docker-compose.yml
[ ! -d "$ROOT/devops" ] || fail "devops 域目录应已删除"

[ -f "$ROOT/portal/conf/conf.d/gitlab.conf" ] || fail "缺少 conf.d/gitlab.conf"
grep_file 'listen 8080;' portal/conf/conf.d/gitlab.conf
grep_file 'server_name gitlab.glseven.local;' portal/conf/conf.d/gitlab.conf
grep_file 'resolver 127.0.0.11' portal/conf/conf.d/gitlab.conf

[ -f "$ROOT/portal/conf/stream-conf.d/gitlab.conf" ] || fail "缺少 stream-conf.d/gitlab.conf"
grep_file 'listen 2222;' portal/conf/stream-conf.d/gitlab.conf
grep_file 'resolver 127.0.0.11' portal/conf/stream-conf.d/gitlab.conf

grep_file 'PORT_BIND_IP:-127.0.0.1}:8080:8080' portal/docker-compose.yml
grep_file 'PORT_BIND_IP:-127.0.0.1}:2222:2222' portal/docker-compose.yml
grep_file 'data-host="gitlab"' portal/html/index.html
grep_file 'gitlab.glseven.local' README.md
grep_file 'INTERNAL_ONLY=".*gitlab-runner.*"' common/check-consistency.sh

# 2026-12 域归位：管理台进 platform，infra 只剩数据/消息，apps 重排 IP。
PLATFORM="$ROOT/platform/docker-compose.yml"
INFRA="$ROOT/infra/docker-compose.yml"
APPS="$ROOT/apps/docker-compose.yml"
grep -q 'ipv4_address: 172.18.4.5' "$PLATFORM" || fail "platform 缺少 adminer 的 .4.5"
grep -q 'ipv4_address: 172.18.4.6' "$PLATFORM" || fail "platform 缺少 mongo-express 的 .4.6"
grep -q 'container_name: adminer' "$PLATFORM" || fail "adminer 未归入 platform"
grep -q 'container_name: mongo-express' "$PLATFORM" || fail "mongo-express 未归入 platform"
grep -q 'ipv4_address: 172.18.1.4' "$INFRA" || fail "infra 的 rabbitmq 应为 .1.4"
grep -q 'ipv4_address: 172.18.1.5' "$INFRA" || fail "infra 的 kafka 应为 .1.5"
grep -q 'ipv4_address: 172.18.1.6' "$INFRA" || fail "infra 的 postgres 应为 .1.6"
! grep -q 'container_name: adminer' "$INFRA" || fail "infra 不应再有 adminer"
grep -q 'ipv4_address: 172.18.5.1' "$APPS" || fail "apps 的 moontv 应为 .5.1"
grep -q 'ipv4_address: 172.18.5.2' "$APPS" || fail "apps 的 iptv 应为 .5.2"
grep -q 'ipv4_address: 172.18.5.3' "$APPS" || fail "apps 的 openmaic 应为 .5.3"
! grep -q 'ipv4_address: 172.18.5.4' "$APPS" || fail "apps 不应再有 .5.4 空位"
! grep -q 'openmaic-postgres' "$APPS" || fail "apps 不应再有私有 openmaic-postgres"

printf 'devops domain tests: OK\n'
