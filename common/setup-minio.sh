#!/usr/bin/env bash
# 幂等初始化 MinIO（容器内 mc 操作）：创建 bucket athena-files、
# 仅授权该 bucket 的策略 athena-files-rw、athena-system 受限用户并关联策略，
# 最后用受限凭据验证可列出该 bucket。
# 用法：MINIO_ROOT_USER=... MINIO_ROOT_PASSWORD=... \
#       MINIO_ATHENA_ACCESS_KEY=... MINIO_ATHENA_SECRET_KEY=... \
#       bash common/setup-minio.sh
set -euo pipefail

MINIO_CONTAINER="${MINIO_CONTAINER:-minio}"
MINIO_ALIAS="${MINIO_ALIAS:-local}"
MINIO_BUCKET="${MINIO_BUCKET:-athena-files}"
MINIO_POLICY="${MINIO_POLICY:-athena-files-rw}"
MINIO_ENDPOINT="${MINIO_ENDPOINT:-http://127.0.0.1:9000}"

MINIO_ROOT_USER="${MINIO_ROOT_USER:-}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-}"
MINIO_ATHENA_ACCESS_KEY="${MINIO_ATHENA_ACCESS_KEY:-}"
MINIO_ATHENA_SECRET_KEY="${MINIO_ATHENA_SECRET_KEY:-}"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

[ -n "$MINIO_ROOT_USER" ] || fail "需要 MINIO_ROOT_USER（用法：MINIO_ROOT_USER=... bash common/setup-minio.sh）"
[ -n "$MINIO_ROOT_PASSWORD" ] || fail "需要 MINIO_ROOT_PASSWORD（用法：MINIO_ROOT_PASSWORD=... bash common/setup-minio.sh）"
[ -n "$MINIO_ATHENA_ACCESS_KEY" ] || fail "需要 MINIO_ATHENA_ACCESS_KEY（用法：MINIO_ATHENA_ACCESS_KEY=... bash common/setup-minio.sh）"
[ -n "$MINIO_ATHENA_SECRET_KEY" ] || fail "需要 MINIO_ATHENA_SECRET_KEY（用法：MINIO_ATHENA_SECRET_KEY=... bash common/setup-minio.sh）"

# 容器内调用 mc（镜像自带 /usr/bin/mc）；凭据只经参数/环境传给容器内进程，不回显。
mc() { docker exec "$MINIO_CONTAINER" mc "$@"; }

# 等待容器内 MinIO 存活端点就绪（宿主 9000 被 Portainer 占用，探测必须在容器内执行）。
for _ in $(seq 1 60); do
  if docker exec "$MINIO_CONTAINER" curl -fsS "$MINIO_ENDPOINT/minio/health/live" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
docker exec "$MINIO_CONTAINER" curl -fsS "$MINIO_ENDPOINT/minio/health/live" >/dev/null 2>&1 ||
  fail "MinIO 未就绪: $MINIO_ENDPOINT（容器 $MINIO_CONTAINER 是否在运行？）"

mc alias set "$MINIO_ALIAS" "$MINIO_ENDPOINT" "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null ||
  fail "设置 MinIO alias 失败（检查 MINIO_ROOT_USER / MINIO_ROOT_PASSWORD）"

# 策略 JSON 先写入容器内临时文件（mc admin policy create 需要文件路径），退出时清理。
policy_path="/tmp/${MINIO_POLICY}.json"
cleanup() { docker exec "$MINIO_CONTAINER" rm -f "$policy_path" >/dev/null 2>&1 || true; }
trap cleanup EXIT

docker exec -i "$MINIO_CONTAINER" bash -c 'cat > "$1"' _ "$policy_path" <<'JSON'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetBucketLocation",
        "s3:ListBucket"
      ],
      "Resource": [
        "arn:aws:s3:::athena-files"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts",
        "s3:ListBucketMultipartUploads"
      ],
      "Resource": [
        "arn:aws:s3:::athena-files/*"
      ]
    }
  ]
}
JSON

mc mb --ignore-existing "$MINIO_ALIAS/$MINIO_BUCKET" >/dev/null ||
  fail "创建 bucket 失败: $MINIO_BUCKET"
printf 'bucket ready: %s\n' "$MINIO_BUCKET"

policy_exists() {
  if mc admin policy info "$MINIO_ALIAS" "$MINIO_POLICY" >/dev/null 2>&1; then
    return 0
  fi
  mc admin policy list "$MINIO_ALIAS" 2>/dev/null | tr -d '\r' |
    awk -v p="$MINIO_POLICY" 'NF && $NF == p { found = 1 } END { exit !found }'
}

if policy_exists; then
  printf 'policy exists: %s\n' "$MINIO_POLICY"
else
  create_out="$(mc admin policy create "$MINIO_ALIAS" "$MINIO_POLICY" "$policy_path" 2>&1)" &&
    create_rc=0 || create_rc=$?
  if [ "$create_rc" -ne 0 ]; then
    case "$(printf '%s' "$create_out" | tr '[:upper:]' '[:lower:]')" in
      *already*)
        printf 'policy exists: %s\n' "$MINIO_POLICY"
        ;;
      *)
        policy_exists || fail "创建策略失败: $MINIO_POLICY"
        printf 'policy exists: %s\n' "$MINIO_POLICY"
        ;;
    esac
  else
    printf 'created policy: %s\n' "$MINIO_POLICY"
  fi
fi

user_exists() {
  if mc admin user info "$MINIO_ALIAS" "$MINIO_ATHENA_ACCESS_KEY" >/dev/null 2>&1; then
    return 0
  fi
  mc admin user list "$MINIO_ALIAS" 2>/dev/null | tr -d '\r' |
    awk -v k="$MINIO_ATHENA_ACCESS_KEY" 'NF && $NF == k { found = 1 } END { exit !found }'
}

if user_exists; then
  printf 'user exists\n'
else
  add_out="$(mc admin user add "$MINIO_ALIAS" "$MINIO_ATHENA_ACCESS_KEY" "$MINIO_ATHENA_SECRET_KEY" 2>&1)" &&
    add_rc=0 || add_rc=$?
  if [ "$add_rc" -ne 0 ]; then
    case "$(printf '%s' "$add_out" | tr '[:upper:]' '[:lower:]')" in
      *already*)
        printf 'user exists\n'
        ;;
      *)
        user_exists || fail "创建用户失败（检查 MINIO_ATHENA_ACCESS_KEY / MINIO_ATHENA_SECRET_KEY）"
        printf 'user exists\n'
        ;;
    esac
  else
    printf 'created user\n'
  fi
fi

attach_out="$(mc admin policy attach "$MINIO_ALIAS" "$MINIO_POLICY" --user "$MINIO_ATHENA_ACCESS_KEY" 2>&1)" &&
  attach_rc=0 || attach_rc=$?
if [ "$attach_rc" -ne 0 ]; then
  case "$(printf '%s' "$attach_out" | tr '[:upper:]' '[:lower:]')" in
    *already*|*exists*)
      printf 'policy already attached: %s\n' "$MINIO_POLICY"
      ;;
    *)
      fail "关联策略失败: $MINIO_POLICY"
      ;;
  esac
else
  printf 'attached policy: %s\n' "$MINIO_POLICY"
fi

endpoint_hostport="${MINIO_ENDPOINT#http://}"
endpoint_hostport="${endpoint_hostport#https://}"
if ! docker exec \
  -e "MC_HOST_check=http://${MINIO_ATHENA_ACCESS_KEY}:${MINIO_ATHENA_SECRET_KEY}@${endpoint_hostport}" \
  "$MINIO_CONTAINER" mc ls "check/${MINIO_BUCKET}" >/dev/null 2>&1; then
  fail "受限凭据验证失败（若用户已存在，其密钥需与 profile 保持一致）"
fi
printf 'restricted credential verified\n'

printf 'minio setup: OK\n'
