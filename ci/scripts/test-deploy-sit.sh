#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

out="$(TARGET_SHA=abc123 CI_REPOSITORY_URL="http://gitlab-ci-token:x@gitlab:8080/g/p.git" \
  DRY_RUN=1 bash "$ROOT/ci/deploy-sit.sh")"

for expected in \
  "safe.directory=/vol1/1000/glseven-docker" \
  "fetch --prune" \
  "checkout -f abc123" \
  "chown -R 1000:1000 /vol1/1000/glseven-docker" \
  "startup.sh --profile sit" \
  "nginx -t" \
  "nginx -s reload" \
  "ci/smoke-test.sh"; do
  [[ "$out" == *"$expected"* ]] || fail "dry-run 缺少: $expected"
done

[[ "$out" != *"/deploy"* ]] || fail "不得使用 /deploy 挂载路径"

[ -f "$ROOT/.gitlab-ci.yml" ] || fail "缺少 .gitlab-ci.yml"
grep -q 'deploy:sit' "$ROOT/.gitlab-ci.yml" || fail "缺少 deploy:sit 作业"
grep -q 'deploy:sit:rollback' "$ROOT/.gitlab-ci.yml" || fail "缺少回滚作业"
grep -q 'platform/docker-compose.yml' "$ROOT/.gitlab-ci.yml" || fail "缺少 platform changes 规则"
grep -q 'platform/env/gitlab.env' "$ROOT/.gitlab-ci.yml" || fail "changes 应覆盖 gitlab.env"
grep -q 'com.docker.compose.project' "$ROOT/ci/deploy-sit.sh" || fail "deploy-sit 缺少旧 devops 迁移守卫"
grep -q 'com.docker.compose.version' "$ROOT/ci/deploy-sit.sh" || fail "deploy-sit 缺少 compose 版本守卫"
grep -q 'when: never' "$ROOT/.gitlab-ci.yml" || fail "GitLab 定义变更必须 when: never"

grep -Fq -- '--filter network=glseven' "$ROOT/ci/smoke-test.sh" ||
  fail "smoke-test.sh 必须只检查 glseven 网络的容器"

printf 'deploy-sit tests: OK\n'
