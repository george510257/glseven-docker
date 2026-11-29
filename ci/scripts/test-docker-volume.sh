#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
VOLUME_HELPER="$ROOT_DIR/common/docker-volume.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/glseven-volume-tests.XXXXXX")"

cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# shellcheck source=../../common/docker-volume.sh
source "$VOLUME_HELPER"
# shellcheck source=../../common/preflight.sh
source "$ROOT_DIR/common/preflight.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local context="$3"
  [[ "$actual" == "$expected" ]] ||
    fail "$context: expected '$expected', got '$actual'"
}

fixture="$TMP_ROOT/fixture"
home_dir="$TMP_ROOT/home"
mkdir -p "$fixture" "$home_dir"
cat > "$fixture/.env" <<'EOF'
# Existing user configuration must win over platform defaults.
export DOCKER_VOLUME="/tmp/glseven-from-env"
EOF

unset DOCKER_VOLUME
assert_eq \
  "$(resolve_docker_volume "$fixture" "" Darwin "$home_dir")" \
  "/tmp/glseven-from-env" \
  "Darwin uses DOCKER_VOLUME from .env"

assert_eq \
  "$(resolve_docker_volume "$fixture" "/tmp/glseven-positional" Darwin "$home_dir")" \
  "/tmp/glseven-positional" \
  "positional argument overrides .env"

export DOCKER_VOLUME="/tmp/glseven-from-shell"
assert_eq \
  "$(resolve_docker_volume "$fixture" "" Darwin "$home_dir")" \
  "/tmp/glseven-from-shell" \
  "shell environment overrides .env"
unset DOCKER_VOLUME

empty_fixture="$TMP_ROOT/empty"
mkdir -p "$empty_fixture"
assert_eq \
  "$(resolve_docker_volume "$empty_fixture" "" Darwin "$home_dir")" \
  "$home_dir/docker/glseven" \
  "Darwin fallback stays under HOME"

assert_eq \
  "$(resolve_docker_volume "$empty_fixture" "" Linux "$home_dir")" \
  "/docker/glseven" \
  "Linux fallback preserves /docker/glseven"

env_local="$TMP_ROOT/volume-local.env"
printf 'DOCKER_VOLUME=/from-local-profile\n' > "$env_local"
assert_eq \
  "$(resolve_docker_volume "$fixture" "" Darwin "$home_dir" "$env_local")" \
  "/from-local-profile" \
  "explicit env file is used"

home_env="$TMP_ROOT/volume-home.env"
printf 'DOCKER_VOLUME=$HOME/docker/glseven\n' > "$home_env"
assert_eq \
  "$(resolve_docker_volume "$fixture" "" Darwin "$home_dir" "$home_env")" \
  "$home_dir/docker/glseven" \
  "expands \$HOME prefix"

tilde_env="$TMP_ROOT/volume-tilde.env"
printf 'DOCKER_VOLUME=~/docker/glseven\n' > "$tilde_env"
assert_eq \
  "$(resolve_docker_volume "$fixture" "" Darwin "$home_dir" "$tilde_env")" \
  "$home_dir/docker/glseven" \
  "expands ~ prefix"

(
  SCRIPT_DIR="$TMP_ROOT/preflight-profile"
  mkdir -p "$SCRIPT_DIR"
  PROFILE_FILE="$SCRIPT_DIR/.env.local"
  printf 'DOCKER_VOLUME=/tmp/glseven\nDOCKER_ROOT_DIR=/tmp/docker-root\nREDIS_PASSWORD=x\nPORT_BIND_IP=127.0.0.1\nGRAFANA_ADMIN_PASSWORD=admin\nAPISIX_ADMIN_KEY=k\nXXL_JOB_ACCESS_TOKEN=t\nKEYCLOAK_ADMIN_PASSWORD=k\n' > "$PROFILE_FILE"
  # shellcheck source=../../common/preflight.sh
  source "$ROOT_DIR/common/preflight.sh"
  ensure_profile_file >/dev/null
)
printf 'DOCKER_VOLUME=/tmp/glseven\n' > "$TMP_ROOT/preflight-profile/.env.local"
if ( PROFILE_FILE="$TMP_ROOT/preflight-profile/.env.local"; source "$ROOT_DIR/common/preflight.sh"; ensure_profile_file ) 2>/dev/null; then
  fail "profile missing REDIS_PASSWORD must fail"
fi

for missing in "${PROFILE_REQUIRED_KEYS[@]}"; do
  missing_file="$TMP_ROOT/preflight-profile/missing-$missing.env"
  : > "$missing_file"
  for key in "${PROFILE_REQUIRED_KEYS[@]}"; do
    if [ "$key" != "$missing" ]; then
      printf '%s=x\n' "$key" >> "$missing_file"
    fi
  done
  if ( PROFILE_FILE="$missing_file"; source "$ROOT_DIR/common/preflight.sh"; ensure_profile_file ) 2>/dev/null; then
    fail "profile missing $missing must fail"
  fi
done

permissions_dir="$TMP_ROOT/permissions"
mkdir -p "$permissions_dir"
printf 'x\n' > "$permissions_dir/.env"
printf 'x\n' > "$permissions_dir/.env.local"
printf 'x\n' > "$permissions_dir/.env.local.example"
chmod 644 "$permissions_dir/.env" "$permissions_dir/.env.local" "$permissions_dir/.env.local.example"
(
  SCRIPT_DIR="$permissions_dir"
  # shellcheck source=../../common/preflight.sh
  source "$ROOT_DIR/common/preflight.sh"
  tighten_env_permissions
)
file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}
[ "$(file_mode "$permissions_dir/.env")" = "600" ] || fail "legacy .env must be chmod 600"
[ "$(file_mode "$permissions_dir/.env.local")" = "600" ] || fail "profile must be chmod 600"
[ "$(file_mode "$permissions_dir/.env.local.example")" = "644" ] || fail "example must keep its mode"

ports_fixture="$TMP_ROOT/ports-fixture.yml"
printf '    ports:\n      - "127.0.0.1:8000:8000"\n      - "9000:9000"\n' > "$ports_fixture"
assert_eq "$(extract_host_ports "$ports_fixture" | tr '\n' ' ')" "8000 9000 " \
  "extracts host ports from two- and three-part mappings"

printf 'docker-volume tests: OK\n'
