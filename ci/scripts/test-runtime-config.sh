#!/usr/bin/env bash
# 运行时配置渲染测试：profile 值读取、模板占位符替换转义、runtime 目录权限与失败路径。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../common/runtime-config.sh
source "$ROOT/common/runtime-config.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() {
  local actual="$1" expected="$2" context="$3"
  [[ "$actual" == "$expected" ]] ||
    fail "$context: expected '$expected', got '$actual'"
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/glseven-runtime-config-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

profile="$tmp/.env.test"
cat > "$profile" <<'EOF'
# comment FOO=wrong
FOO=s3cr3t&x/y
BAR="a b"
BAZ='c\d e'
QUOTED="has 'single' and & / \ chars"
EMPTY=
MULTI=a=b=c
FOOBAR=wrong
TRAILING=trimmed value
TRICKY=back\slash \& amp/slash
export EXPORTED=exported & value
EOF

export PROFILE_FILE="$profile"
SCRIPT_DIR="$tmp/project"
DOCKER_VOLUME="$tmp/vol"
export SCRIPT_DIR DOCKER_VOLUME
mkdir -p "$SCRIPT_DIR/templates/rabbitmq"

assert_eq "$(profile_value FOO)" 's3cr3t&x/y' "profile_value FOO"
assert_eq "$(profile_value BAR)" 'a b' "profile_value strips double quotes"
assert_eq "$(profile_value BAZ)" 'c\d e' "profile_value strips single quotes"
assert_eq "$(profile_value QUOTED)" "has 'single' and & / \\ chars" "profile_value keeps inner special chars"
assert_eq "$(profile_value MULTI)" 'a=b=c' "profile_value keeps = in value"
assert_eq "$(profile_value FOOBAR)" 'wrong' "profile_value exact key match"
assert_eq "$(profile_value TRAILING)" 'trimmed value' "profile_value trims trailing whitespace"
assert_eq "$(profile_value TRICKY)" 'back\slash \& amp/slash' "profile_value keeps backslashes"
assert_eq "$(profile_value EXPORTED)" 'exported & value' "profile_value supports export prefix"

if profile_value MISSING >/dev/null 2>&1; then
  fail "profile_value must fail for missing key"
fi
if profile_value EMPTY >/dev/null 2>&1; then
  fail "profile_value must fail for empty value"
fi

template="$tmp/template.conf"
cat > "$template" <<'EOF'
password = ${FOO}
user = ${BAR}
raw = ${BAZ}
quoted = ${QUOTED}
multi = ${MULTI}
space = ${TRAILING}
tricky = ${TRICKY}
exported = ${EXPORTED}
EOF
expected="$tmp/expected.conf"
cat > "$expected" <<'EOF'
password = s3cr3t&x/y
user = a b
raw = c\d e
quoted = has 'single' and & / \ chars
multi = a=b=c
space = trimmed value
tricky = back\slash \& amp/slash
exported = exported & value
EOF
rendered="$tmp/rendered.conf"
render_template "$template" "$rendered" || fail "render_template must succeed"
cmp -s "$rendered" "$expected" ||
  fail "render_template output mismatch: $(cat "$rendered")"
if grep -F '${' "$rendered" >/dev/null 2>&1; then
  fail "rendered output must not contain unresolved placeholders"
fi

cat > "$tmp/missing.tmpl" <<'EOF'
missing = ${MISSING}
EOF
if render_template "$tmp/missing.tmpl" "$tmp/missing.out" >/dev/null 2>&1; then
  fail "render_template must fail for missing profile key"
fi
[ ! -e "$tmp/missing.out" ] || fail "failed render must not create output file"

cat > "$tmp/leftover.tmpl" <<'EOF'
fallback = ${FOO:-default}
EOF
if render_template "$tmp/leftover.tmpl" "$tmp/leftover.out" >/dev/null 2>&1; then
  fail "render_template must fail when unresolved \${...} remains"
fi
[ ! -e "$tmp/leftover.out" ] || fail "failed render must not create output file"

cat > "$tmp/plain.tmpl" <<'EOF'
home = $HOME
EOF
render_template "$tmp/plain.tmpl" "$tmp/plain.out" || fail "render_template must allow plain \$VAR"
assert_eq "$(cat "$tmp/plain.out")" 'home = $HOME' "plain shell variable untouched"

cp "$template" "$SCRIPT_DIR/templates/rabbitmq/sample.conf.tmpl"
cp "$tmp/plain.tmpl" "$SCRIPT_DIR/templates/plain.tmpl"
RUNTIME_RENDER_ITEMS=(
  "templates/rabbitmq/sample.conf.tmpl|$DOCKER_VOLUME/runtime/sample/sample.conf|999:999|600"
  "templates/plain.tmpl|$DOCKER_VOLUME/runtime/defaultmode/plain.conf|no-such-user:no-such-group"
)
render_runtime_config || fail "render_runtime_config must not require chown success"
[ -d "$DOCKER_VOLUME/runtime" ] || fail "render_runtime_config must create \$DOCKER_VOLUME/runtime"
sample_out="$DOCKER_VOLUME/runtime/sample/sample.conf"
cmp -s "$sample_out" "$expected" || fail "runtime rendered content mismatch"
[ -f "$DOCKER_VOLUME/runtime/defaultmode/plain.conf" ] ||
  fail "render_runtime_config must accept items without MODE"

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
probe="$tmp/.mode-probe"
: > "$probe"
chmod 600 "$probe" 2>/dev/null || true
if [ "$(file_mode "$probe")" = "600" ]; then
  assert_eq "$(file_mode "$DOCKER_VOLUME/runtime")" "700" "runtime dir mode"
  assert_eq "$(file_mode "$sample_out")" "600" "rendered file mode"
  assert_eq "$(file_mode "$DOCKER_VOLUME/runtime/defaultmode/plain.conf")" "600" "default file mode"
else
  printf 'NOTE: chmod is a no-op on this filesystem; skipping mode assertions\n'
fi

RUNTIME_RENDER_ITEMS=("templates/nope.tmpl|$DOCKER_VOLUME/runtime/nope/nope.conf|0:0")
if render_runtime_config >/dev/null 2>&1; then
  fail "render_runtime_config must fail for missing source template"
fi

RUNTIME_RENDER_ITEMS=()
render_runtime_config || fail "render_runtime_config must allow an empty item list"

printf 'runtime config tests: OK\n'
