#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

grep -Fq 'ES_JAVA_OPTS: "-Xms768m -Xmx768m"' "$ROOT/observability/docker-compose.yml" || fail "ES 堆上限缺失"
! grep -Fq 'LS_JAVA_OPTS' "$ROOT/observability/docker-compose.yml" || fail "elk 不应使用 LS_JAVA_OPTS"
! grep -q 'LS_HEAP_SIZE' "$ROOT/observability/docker-compose.yml" || fail "Logstash 已下线，不应再有 LS_HEAP_SIZE"
grep -Fq 'KAFKA_HEAP_OPTS: "-Xms512m -Xmx512m"' "$ROOT/infra/docker-compose.yml" || fail "Kafka 堆上限缺失"
grep -Fq 'INSTALL4J_ADD_VM_PARAMS: "-Xms512m -Xmx512m -XX:MaxDirectMemorySize=384m -Djava.util.prefs.userRoot=/nexus-data/javaprefs -Dfile.encoding=UTF-8"' "$ROOT/platform/docker-compose.yml" || fail "Nexus 堆上限或 prefs 参数缺失"
grep -Fq 'JVM_XMS=512m' "$ROOT/platform/env/nacos.env" || fail "Nacos JVM_XMS 缺失"
grep -Fq 'JVM_XMX=512m' "$ROOT/platform/env/nacos.env" || fail "Nacos JVM_XMX 缺失"
grep -Fq 'JAVA_OPTS_APPEND: "-Xms256m -Xmx512m"' "$ROOT/security/docker-compose.yml" || fail "Keycloak JVM 上限缺失"
grep -Fq "puma['worker_processes'] = 1" "$ROOT/platform/gitlab/gitlab.rb" || fail "GitLab puma worker 数未调优"
grep -Fq "sidekiq['concurrency'] = 2" "$ROOT/platform/gitlab/gitlab.rb" || fail "GitLab sidekiq 并发未调优"
grep -Fq -- 'maxmemory 256mb' "$ROOT/infra/redis/redis.conf" || fail "Redis maxmemory 缺失"
grep -Fq -- 'maxmemory-policy allkeys-lru' "$ROOT/infra/redis/redis.conf" || fail "Redis 淘汰策略缺失"

# 有 Docker CLI 时补一层渲染断言，降低与 YAML 写法的耦合。
# 断言用 [[ == *子串* ]] 而非 printf | grep -q：pipefail 下 grep 命中即退出会让
# printf 的后续写入收到 SIGPIPE，整条管道返回 141，断言随机假失败（CI 已实测）。
if command -v docker >/dev/null 2>&1; then
  rendered="$(docker compose --env-file "$ROOT/.env.local.example" -f "$ROOT/observability/docker-compose.yml" config 2>/dev/null || true)"
  [[ "$rendered" == *'Xms768m -Xmx768m'* ]] || fail "渲染后 ES 堆上限缺失"
  infra_rendered="$(docker compose --env-file "$ROOT/.env.local.example" -f "$ROOT/infra/docker-compose.yml" config 2>/dev/null || true)"
  # 运行参数在 redis.conf（只读挂载），compose 只保留 --requirepass。
  [[ "$infra_rendered" == *redis.conf* ]] || fail "渲染后缺少 redis.conf 参数"
  [[ "$infra_rendered" == *--requirepass* ]] || fail "渲染后 Redis 口令参数缺失"
fi

printf 'resource limit tests: OK\n'
