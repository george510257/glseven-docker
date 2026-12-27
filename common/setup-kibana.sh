#!/usr/bin/env bash
# 幂等创建 Kibana data view filebeat-*（sebp/elk 默认未启用安全）。
# 用法：bash common/setup-kibana.sh [Kibana URL]，或设置 KIBANA_URL。
set -euo pipefail

KIBANA_URL="${1:-${KIBANA_URL:-http://localhost:5601}}"
DATA_VIEW_TITLE="${DATA_VIEW_TITLE:-filebeat-*}"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

for _ in $(seq 1 60); do
  if curl -fsS "$KIBANA_URL/api/status" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
curl -fsS "$KIBANA_URL/api/status" >/dev/null 2>&1 || fail "Kibana 未就绪: $KIBANA_URL"

views="$(curl -fsS -H 'kbn-xsrf: true' "$KIBANA_URL/api/data_views")"
# grep 无匹配时返回 1；set -o pipefail 下需 || true，否则全新 Kibana（无 data view）会静默退出
existing_id="$(printf '%s' "$views" | grep -o '"id":"[^"]*"[^}]*"title":"filebeat-\*"' | head -1 | sed 's/^"id":"\([^"]*\)".*/\1/' || true)"
if [ -n "$existing_id" ]; then
  if printf '%s' "$views" | grep -Fq '"timeFieldName":"@timestamp"'; then
    printf 'data view exists: %s\n' "$DATA_VIEW_TITLE"
    exit 0
  fi
  curl -fsS -X POST "$KIBANA_URL/api/data_views/data_view/$existing_id" \
    -H 'kbn-xsrf: true' -H 'Content-Type: application/json' \
    -d "{\"data_view\":{\"title\":\"$DATA_VIEW_TITLE\",\"name\":\"Filebeat\",\"timeFieldName\":\"@timestamp\"}}" >/dev/null ||
    fail "更新 data view 失败: $DATA_VIEW_TITLE"
  printf 'updated data view: %s\n' "$DATA_VIEW_TITLE"
  exit 0
fi

curl -fsS -X POST "$KIBANA_URL/api/data_views/data_view" \
  -H 'kbn-xsrf: true' -H 'Content-Type: application/json' \
  -d "{\"data_view\":{\"title\":\"$DATA_VIEW_TITLE\",\"name\":\"Filebeat\",\"timeFieldName\":\"@timestamp\"}}" >/dev/null ||
  fail "创建 data view 失败: $DATA_VIEW_TITLE"
printf 'created data view: %s\n' "$DATA_VIEW_TITLE"
