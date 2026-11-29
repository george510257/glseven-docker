#!/usr/bin/env bash
# 幂等创建 Nexus 统一镜像源：docker-hub / npm-proxy / pypi-proxy。
# 用法：NEXUS_PASSWORD=<admin口令> bash common/setup-nexus-mirrors.sh
set -euo pipefail

NEXUS_URL="${NEXUS_URL:-http://localhost:8081}"
NEXUS_HOST="${NEXUS_HOST:-nexus3.glseven.local}"
NEXUS_USER="${NEXUS_USER:-admin}"
NEXUS_PASSWORD="${NEXUS_PASSWORD:-}"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ -n "$NEXUS_PASSWORD" ] || fail "需要 NEXUS_PASSWORD（Nexus admin 口令）"

for _ in $(seq 1 60); do
  if curl -fsS -H "Host: $NEXUS_HOST" "$NEXUS_URL/service/rest/v1/status" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
curl -fsS -H "Host: $NEXUS_HOST" "$NEXUS_URL/service/rest/v1/status" >/dev/null 2>&1 || fail "Nexus 未就绪: $NEXUS_URL"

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

create_repo docker-hub /service/rest/v1/repositories/docker/proxy "$tmpdir/docker-hub.json"
create_repo npm-proxy /service/rest/v1/repositories/npm/proxy "$tmpdir/npm-proxy.json"
create_repo pypi-proxy /service/rest/v1/repositories/pypi/proxy "$tmpdir/pypi-proxy.json"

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
