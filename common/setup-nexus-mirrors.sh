#!/usr/bin/env bash
# 幂等初始化 Nexus 并创建统一镜像源：EULA/匿名访问/SSRF 白名单，
# docker-hub / docker-hosted / npm-proxy / pypi-proxy / maven-central。
# 用法：NEXUS_PASSWORD=<admin口令> bash common/setup-nexus-mirrors.sh
set -euo pipefail

NEXUS_URL="${NEXUS_URL:-http://localhost:8081}"
NEXUS_HOST="${NEXUS_HOST:-nexus3.glseven.local}"
NEXUS_USER="${NEXUS_USER:-admin}"
NEXUS_PASSWORD="${NEXUS_PASSWORD:-}"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ -n "$NEXUS_PASSWORD" ] || fail "需要 NEXUS_PASSWORD（Nexus admin 口令）"
command -v python3 >/dev/null 2>&1 || fail "需要 python3 处理 Nexus JSON 配置"

for _ in $(seq 1 60); do
  if curl -fsS -H "Host: $NEXUS_HOST" "$NEXUS_URL/service/rest/v1/status" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
curl -fsS -H "Host: $NEXUS_HOST" "$NEXUS_URL/service/rest/v1/status" >/dev/null 2>&1 || fail "Nexus 未就绪: $NEXUS_URL"

api_get() {
  curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" "$NEXUS_URL$1"
}

repo_exists() {
  curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" "$NEXUS_URL/service/rest/v1/repositories" |
    grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"$1\""
}

create_repo() {
  local name="$1" endpoint="$2" body="$3" code resp
  if repo_exists "$name"; then
    printf 'repository exists: %s\n' "$name"
    return 0
  fi
  resp="$(mktemp "${TMPDIR:-/tmp}/glseven-nexus-resp.XXXXXX")"
  code="$(curl -sS -o "$resp" -w '%{http_code}' \
    -H "Host: $NEXUS_HOST" \
    -u "$NEXUS_USER:$NEXUS_PASSWORD" -H 'Content-Type: application/json' \
    -X POST --data-binary @"$body" "$NEXUS_URL$endpoint")"
  if [ "$code" = "201" ] || [ "$code" = "204" ]; then
    printf 'created repository: %s\n' "$name"
  else
    printf 'FAIL: 创建 %s 返回 %s: %s\n' "$name" "$code" "$(cat "$resp")" >&2
    rm -f "$resp"
    exit 1
  fi
  rm -f "$resp"
}

tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/glseven-nexus.XXXXXX")"
trap 'rm -rf "$tmpdir"' EXIT

# 全新 3.99 未接受 EULA 时 docker connector 返回 403，需先接受（沿用返回的 disclaimer）。
eula_path="/service/rest/v1/system/eula"
eula_json="$(api_get "$eula_path")" || fail "读取 EULA 状态失败"
if printf '%s' "$eula_json" | tr -d '\r\n' | grep -Eq '"accepted"[[:space:]]*:[[:space:]]*true'; then
  printf 'EULA already accepted\n'
else
  eula_accepted="$(printf '%s' "$eula_json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
data["accepted"] = True
print(json.dumps(data, ensure_ascii=False))
')" || fail "解析 EULA 响应失败"
  curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" \
    -H 'Content-Type: application/json' -X POST --data-binary "$eula_accepted" \
    "$NEXUS_URL$eula_path" >/dev/null || fail "接受 EULA 失败"
  printf 'accepted EULA\n'
fi

# 全新 3.99 默认关闭匿名访问，npm/pypi 匿名拉取会 401。
anon_path="/service/rest/v1/security/anonymous"
anon_json="$(api_get "$anon_path")" || fail "读取匿名访问配置失败"
if printf '%s' "$anon_json" | tr -d '\r\n' | grep -Eq '"enabled"[[:space:]]*:[[:space:]]*true'; then
  printf 'anonymous access already enabled\n'
else
  curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" \
    -H 'Content-Type: application/json' -X PUT \
    --data-binary '{"enabled":true,"userId":"anonymous","realmName":"NexusAuthorizingRealm"}' \
    "$NEXUS_URL$anon_path" >/dev/null || fail "开启匿名访问失败"
  printf 'enabled anonymous access\n'
fi

# 内网 DNS 将公网仓库域名解析到 fc00::/7，Nexus 3.99 默认 SSRF 保护会以
# 400 Host resolves to private/local IP address(es) 拒绝创建代理仓库；
# 把镜像源域名并入 allowedDomains，保留原有 enabled/allowedDomains/allowedIPs。
ssrf_path="/service/rest/v1/security/ssrf-protection"
ssrf_json="$(api_get "$ssrf_path")" || fail "读取 SSRF 白名单配置失败"
ssrf_rc=0
ssrf_updated="$(printf '%s' "$ssrf_json" | python3 -c '
import json, sys
required = [
    "registry-1.docker.io",
    "index.docker.io",
    "registry.npmjs.org",
    "pypi.org",
    "files.pythonhosted.org",
    "repo.maven.apache.org",
    "repo1.maven.org",
]
data = json.load(sys.stdin)
domains = list(data.get("allowedDomains") or [])
changed = False
for domain in required:
    if domain not in domains:
        domains.append(domain)
        changed = True
if not changed:
    sys.exit(3)
data["allowedDomains"] = domains
print(json.dumps(data, ensure_ascii=False))
')" || ssrf_rc=$?
if [ "$ssrf_rc" -eq 0 ]; then
  curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" \
    -H 'Content-Type: application/json' -X PUT --data-binary "$ssrf_updated" \
    "$NEXUS_URL$ssrf_path" >/dev/null || fail "更新 SSRF 白名单失败"
  printf 'updated SSRF allowedDomains\n'
elif [ "$ssrf_rc" -eq 3 ]; then
  printf 'SSRF allowedDomains already includes mirrors\n'
else
  fail "解析 SSRF 白名单配置失败"
fi

cat > "$tmpdir/docker-hub.json" <<'JSON'
{
  "name": "docker-hub",
  "online": true,
  "storage": { "blobStoreName": "default", "strictContentTypeValidation": false },
  "proxy": { "remoteUrl": "https://registry-1.docker.io", "contentMaxAge": 1440, "metadataMaxAge": 1440 },
  "negativeCache": { "enabled": true, "timeToLive": 1440 },
  "httpClient": {
    "blocked": false,
    "autoBlock": true,
    "connection": { "retries": 3, "timeout": 60, "enableCircularRedirects": false, "enableCookies": false, "userAgentSuffix": "" }
  },
  "docker": { "v1Enabled": false, "forceBasicAuth": false, "httpPort": 5001, "httpsPort": null },
  "dockerProxy": { "indexType": "HUB", "indexUrl": "https://index.docker.io/", "cacheForeignLayers": false }
}
JSON

cat > "$tmpdir/npm-proxy.json" <<'JSON'
{
  "name": "npm-proxy",
  "online": true,
  "storage": { "blobStoreName": "default", "strictContentTypeValidation": false },
  "proxy": { "remoteUrl": "https://registry.npmjs.org", "contentMaxAge": 1440, "metadataMaxAge": 1440 },
  "negativeCache": { "enabled": true, "timeToLive": 1440 },
  "httpClient": {
    "blocked": false,
    "autoBlock": true,
    "connection": { "retries": 3, "timeout": 60, "enableCircularRedirects": false, "enableCookies": false, "userAgentSuffix": "" }
  }
}
JSON

cat > "$tmpdir/pypi-proxy.json" <<'JSON'
{
  "name": "pypi-proxy",
  "online": true,
  "storage": { "blobStoreName": "default", "strictContentTypeValidation": false },
  "proxy": { "remoteUrl": "https://pypi.org", "contentMaxAge": 1440, "metadataMaxAge": 1440 },
  "negativeCache": { "enabled": true, "timeToLive": 1440 },
  "httpClient": {
    "blocked": false,
    "autoBlock": true,
    "connection": { "retries": 3, "timeout": 60, "enableCircularRedirects": false, "enableCookies": false, "userAgentSuffix": "" }
  },
  "pypi": { "indexPath": "/simple" }
}
JSON

cat > "$tmpdir/docker-hosted.json" <<'JSON'
{
  "name": "docker-hosted",
  "online": true,
  "storage": { "blobStoreName": "default", "strictContentTypeValidation": true, "writePolicy": "allow" },
  "docker": { "v1Enabled": false, "forceBasicAuth": true, "httpPort": 5000, "httpsPort": null },
  "component": { "proprietaryComponents": false }
}
JSON

cat > "$tmpdir/maven-central.json" <<'JSON'
{
  "name": "maven-central",
  "online": true,
  "storage": { "blobStoreName": "default", "strictContentTypeValidation": true, "writePolicy": "allow_once" },
  "proxy": { "remoteUrl": "https://repo.maven.apache.org/maven2/", "contentMaxAge": 1440, "metadataMaxAge": 1440 },
  "negativeCache": { "enabled": true, "timeToLive": 1440 },
  "httpClient": {
    "blocked": false,
    "autoBlock": true,
    "connection": { "retries": 3, "timeout": 60, "enableCircularRedirects": false, "enableCookies": false, "userAgentSuffix": "" }
  },
  "maven": { "versionPolicy": "MIXED", "layoutPolicy": "PERMISSIVE", "contentDisposition": "INLINE" }
}
JSON

create_repo docker-hub /service/rest/v1/repositories/docker/proxy "$tmpdir/docker-hub.json"
create_repo docker-hosted /service/rest/v1/repositories/docker/hosted "$tmpdir/docker-hosted.json"
create_repo npm-proxy /service/rest/v1/repositories/npm/proxy "$tmpdir/npm-proxy.json"
create_repo pypi-proxy /service/rest/v1/repositories/pypi/proxy "$tmpdir/pypi-proxy.json"
create_repo maven-central /service/rest/v1/repositories/maven/proxy "$tmpdir/maven-central.json"

active_realms="$(curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" \
  "$NEXUS_URL/service/rest/v1/security/realms/active")"
if printf '%s' "$active_realms" | grep -q '"DockerToken"'; then
  printf 'DockerToken realm already active\n'
else
  updated_realms="$(printf '%s' "$active_realms" | sed 's/]$/,"DockerToken"]/')"
  curl -fsS -H "Host: $NEXUS_HOST" -u "$NEXUS_USER:$NEXUS_PASSWORD" \
    -H 'Content-Type: application/json' -X PUT --data-binary "$updated_realms" \
    "$NEXUS_URL/service/rest/v1/security/realms/active" >/dev/null ||
    fail "启用 DockerToken realm 失败"
  printf 'enabled DockerToken realm\n'
fi

printf 'nexus mirrors: OK\n'
