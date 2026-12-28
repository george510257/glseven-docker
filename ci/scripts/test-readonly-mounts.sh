#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

check_mount() {
  local file="$1" mount="$2"
  grep -Fq -- "$mount" "$ROOT/$file" || fail "$file 缺少只读挂载: $mount"
}

check_mount infra/docker-compose.yml './mysql/docker-entrypoint-initdb.d:/docker-entrypoint-initdb.d:ro'
check_mount infra/docker-compose.yml './postgres/docker-entrypoint-initdb.d:/docker-entrypoint-initdb.d:ro'
check_mount infra/docker-compose.yml './rabbitmq/enabled_plugins:/etc/rabbitmq/enabled_plugins:ro'
check_mount observability/docker-compose.yml './prometheus/conf/prometheus.yml:/etc/prometheus/prometheus.yml:ro'
check_mount observability/docker-compose.yml './grafana/conf/provisioning:/etc/grafana/provisioning:ro'
check_mount observability/docker-compose.yml './grafana/conf/dashboards:/var/lib/grafana/dashboards:ro'
check_mount observability/docker-compose.yml './grafana/conf/config/grafana.ini:/etc/grafana/grafana.ini:ro'
check_mount observability/docker-compose.yml './elk/kibana/config/kibana.yml:/opt/kibana/config/kibana.yml:ro'
check_mount platform/docker-compose.yml './nacos/config/custom.properties:/home/nacos/init.d/custom.properties:ro'
check_mount platform/docker-compose.yml './xxl-job-admin/application.properties:/application.properties:ro'
check_mount platform/docker-compose.yml './gitlab/gitlab.rb:/etc/gitlab/gitlab.rb:ro'
check_mount infra/docker-compose.yml './redis/redis.conf:/usr/local/etc/redis/redis.conf:ro'

check_mount observability/docker-compose.yml './prometheus/conf/rules:/etc/prometheus/rules:ro'
check_mount observability/docker-compose.yml './blackbox/conf/blackbox.yml:/etc/blackbox_exporter/config.yml:ro'
check_mount observability/docker-compose.yml 'runtime/mysqld-exporter/my.cnf:/etc/mysqld-exporter/my.cnf:ro'

printf 'readonly mount tests: OK\n'
