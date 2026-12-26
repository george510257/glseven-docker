#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
file="${1:-$ROOT/platform/env/nacos.env}"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# shellcheck source=../../common/preflight.sh
source "$ROOT/common/preflight.sh"

[ -f "$file" ] || fail "missing $file"
grep -q '^NACOS_AUTH_ENABLE=true$' "$file" || fail "NACOS_AUTH_ENABLE must be true"
for key in NACOS_AUTH_TOKEN NACOS_AUTH_IDENTITY_KEY NACOS_AUTH_IDENTITY_VALUE MYSQL_SERVICE_PASSWORD; do
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$file"; then
    fail "$file must not define plaintext $key"
  fi
done

compose="$(cat "$ROOT/platform/docker-compose.yml")"
for needle in \
  'MYSQL_SERVICE_PASSWORD: ${NACOS_SERVICE_PASSWORD:?' \
  'NACOS_AUTH_TOKEN: ${NACOS_AUTH_TOKEN:?' \
  'NACOS_AUTH_IDENTITY_KEY: ${NACOS_AUTH_IDENTITY_KEY:?' \
  'NACOS_AUTH_IDENTITY_VALUE: ${NACOS_AUTH_IDENTITY_VALUE:?'; do
  case "$compose" in
    *"$needle"*) ;;
    *) fail "platform compose must inject nacos setting: $needle" ;;
  esac
done

if [ -z "${1:-}" ]; then
  tmp="$(mktemp)"
  cat "$file" > "$tmp"
  printf 'NACOS_AUTH_TOKEN=leaked-value\n' >> "$tmp"
  if bash "$0" "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    fail "mutated nacos.env must fail the assertion"
  fi
  rm -f "$tmp"
fi

for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
  grep -q "^${key}=" "$ROOT/.env.local.example" || fail "local 示例缺少 $key"
  grep -q "^${key}=" "$ROOT/.env.sit.example" || fail "sit 示例缺少 $key"
done

printf 'env config tests: OK\n'
