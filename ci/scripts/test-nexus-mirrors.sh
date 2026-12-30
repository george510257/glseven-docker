#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

SETUP="$ROOT/common/setup-nexus-mirrors.sh"
[ -s "$SETUP" ] || fail "缺少 setup-nexus-mirrors.sh"
for name in docker-hub docker-hosted npm-proxy pypi-proxy maven-central; do
  grep -q "$name" "$SETUP" || fail "脚本缺少仓库 $name"
done
grep -q '"httpPort": 5001' "$SETUP" || fail "docker-hub 未使用 5001 connector"
grep -q '"httpPort": 5000' "$SETUP" || fail "docker-hosted 未使用 5000 connector"
grep -q '/service/rest/v1/repositories/docker/hosted' "$SETUP" || fail "脚本缺少 docker-hosted 创建端点"
grep -q '/service/rest/v1/repositories/maven/proxy' "$SETUP" || fail "脚本缺少 maven-central 创建端点"
grep -q 'https://repo.maven.apache.org/maven2/' "$SETUP" || fail "maven-central 未指向 Maven Central"
grep -q '/service/rest/v1/system/eula' "$SETUP" || fail "脚本缺少 EULA 自动接受"
grep -q '"accepted"' "$SETUP" || fail "脚本未处理 EULA accepted 字段"
grep -q '/service/rest/v1/security/anonymous' "$SETUP" || fail "脚本缺少匿名访问配置"
grep -q 'NexusAuthorizingRealm' "$SETUP" || fail "脚本未配置匿名访问 realm"
grep -q '/service/rest/v1/security/ssrf-protection' "$SETUP" || fail "脚本缺少 SSRF 白名单配置"
for domain in registry-1.docker.io index.docker.io registry.npmjs.org pypi.org files.pythonhosted.org repo.maven.apache.org repo1.maven.org; do
  grep -q "$domain" "$SETUP" || fail "SSRF 白名单缺少 $domain"
done
grep -q 'DockerToken' "$SETUP" || fail "脚本未启用 DockerToken realm"
grep -q 'Host:' "$SETUP" || fail "脚本缺少 Host 头（nginx 按域名分流）"
grep -q 'listen 5001;' "$ROOT/portal/conf/stream-conf.d/nexus3.conf" || fail "portal 缺少 5001 stream"
grep -q ':5001:5001' "$ROOT/portal/docker-compose.yml" || fail "portal 未发布 5001"
grep -q 'setup-nexus-mirrors.sh' "$ROOT/README.md" || fail "README 缺少 Nexus 镜像源说明"
grep -q 'registry-mirrors' "$ROOT/README.md" || fail "README 缺少 Docker mirror 客户端配置"
grep -q 'npm-proxy' "$ROOT/README.md" || fail "README 缺少 npm 代理配置"
grep -q 'pypi-proxy' "$ROOT/README.md" || fail "README 缺少 PyPI 代理配置"

printf 'nexus mirror tests: OK\n'
