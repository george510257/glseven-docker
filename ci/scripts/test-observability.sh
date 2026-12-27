#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

grep -Fq 'retention.time=7d' "$ROOT/observability/docker-compose.yml" || fail "Prometheus 缺少 retention.time"
grep -Fq 'retention.size=5GB' "$ROOT/observability/docker-compose.yml" || fail "Prometheus 缺少 retention.size"
grep -Fq -- '--config.file=/etc/prometheus/prometheus.yml' "$ROOT/observability/docker-compose.yml" || fail "Prometheus 缺少 config.file"
grep -Fq -- '--storage.tsdb.path=/prometheus' "$ROOT/observability/docker-compose.yml" || fail "Prometheus 缺少 storage.tsdb.path"
grep -Fq 'monitoring.enabled: true' "$ROOT/observability/filebeat/conf/filebeat.yml" || fail "Filebeat 未开启 monitoring"
grep -Fq 'monitoring.elasticsearch' "$ROOT/observability/filebeat/conf/filebeat.yml" || fail "Filebeat 未配置 monitoring.elasticsearch"
DASH="$ROOT/observability/grafana/conf/dashboards/glseven-targets.json"
[ -s "$DASH" ] || fail "缺少 Grafana Targets 面板"
grep -Fq '"prometheus"' "$DASH" || fail "面板未引用 prometheus 数据源"
grep -Fq '"up"' "$DASH" || fail "面板缺少 up 查询"

grep -Fq 'force-recreate filebeat' "$ROOT/README.md" || fail "README 缺少 filebeat 重建升级步骤"
grep -Fq 'reset-admin-password' "$ROOT/README.md" || fail "README 缺少 Grafana 口令重置说明"

OBS="$ROOT/observability/docker-compose.yml"
for svc in node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter; do
  grep -q "^  ${svc}:$" "$OBS" || fail "缺少 exporter 服务 $svc"
done
! grep -q '^    ports:' "$OBS" || fail "observability 不应发布宿主端口"
for svc in node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter; do
  grep -q " $svc" "$ROOT/common/check-consistency.sh" || fail "INTERNAL_ONLY 缺少 $svc"
  grep -q " $svc" "$ROOT/common/compose-list.sh" || fail "Apple Silicon 白名单缺少 $svc"
done
MYSQL_CNF="$ROOT/observability/mysqld-exporter/conf/my.cnf.tmpl"
[ -s "$MYSQL_CNF" ] || fail "缺少 mysqld-exporter my.cnf.tmpl"
grep -q '^user=exporter$' "$MYSQL_CNF" || fail "my.cnf.tmpl 缺少 exporter 用户"
grep -q '^password=\${MYSQL_EXPORTER_PASSWORD}$' "$MYSQL_CNF" || fail "my.cnf.tmpl 缺少 profile 密码占位符"
grep -qF 'runtime/mysqld-exporter/my.cnf:/etc/mysqld-exporter/my.cnf:ro' "$OBS" || fail "mysqld-exporter 未挂载运行时渲染的 my.cnf"
pass "exporters present"

PROM="$ROOT/observability/prometheus/conf/prometheus.yml"
for job in node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-http blackbox-tcp; do
  grep -q "job_name: \"${job}\"" "$PROM" || fail "Prometheus 缺少 job $job"
done
grep -q 'scrape_interval: 30s' "$PROM" || fail "Prometheus 全局抓取间隔应为 30s"
for target in nginx:8080 nexus3:8081 portainer:9000 php-ldap-admin:8080 xxl-job-admin:8080 adminer:8080 moontv:3000 iptv:1905; do
  grep -q "http://$target" "$PROM" || fail "blackbox HTTP 目标缺少 $target"
done
grep -q 'kafka:9092' "$PROM" || fail "blackbox TCP 目标缺少 kafka"
grep -q 'openldap:389' "$PROM" || fail "blackbox TCP 目标缺少 openldap"
! grep -q 'http://grafana:3000/api/health' "$PROM" || fail "blackbox 不应再探测 grafana（已有 job up）"
! grep -q 'http://prometheus:9090/-/healthy' "$PROM" || fail "blackbox 不应再探测 prometheus（已有 job up）"
count_http=$(awk '/job_name: "blackbox-http"/{f=1;next} /job_name: /{f=0} f && /- http:\/\//{c++} END{print c+0}' "$PROM")
[ "$count_http" -eq 8 ] || fail "blackbox HTTP 目标应为 8 个，实际 $count_http"
count_tcp=$(awk '/job_name: "blackbox-tcp"/{f=1;next} /job_name: /{f=0} f && /^          - [a-z0-9-]+:[0-9]+/{c++} END{print c+0}' "$PROM")
[ "$count_tcp" -eq 2 ] || fail "blackbox TCP 目标应为 2 个，实际 $count_tcp"
grep -q 'rule_files:' "$PROM" || fail "Prometheus 缺少 rule_files"
RULES="$ROOT/observability/prometheus/conf/rules/glseven.yml"
[ -s "$RULES" ] || fail "缺少告警规则文件"
for alert in InstanceDown HostHighCpu HostHighMemory HostDiskLow MySQLDown RedisDown MongoDBDown ProbeFailed ContainerOOM; do
  grep -q "alert: ${alert}" "$RULES" || fail "规则缺少 $alert"
done
grep -q './prometheus/conf/rules:/etc/prometheus/rules:ro' "$ROOT/observability/docker-compose.yml" || fail "rules 未挂载"
pass "prometheus jobs/rules"

DASH_DIR="$ROOT/observability/grafana/conf/dashboards"
for d in glseven-overview glseven-host glseven-containers glseven-databases glseven-availability; do
  [ -s "$DASH_DIR/$d.json" ] || fail "缺少仪表盘 $d"
  grep -q "\"uid\": \"$d\"" "$DASH_DIR/$d.json" || fail "$d uid 不匹配"
  grep -q '"prometheus"' "$DASH_DIR/$d.json" || fail "$d 未引用 prometheus 数据源"
done
grep -q 'ALERTS' "$DASH_DIR/glseven-overview.json" || fail "总览缺少告警面板"
grep -q 'probe_success' "$DASH_DIR/glseven-availability.json" || fail "可用性缺少 probe_success"
pass "dashboards present"

grep -Fq 'create user \`exporter\`@\`%\`' "$ROOT/infra/mysql/docker-entrypoint-initdb.d/10-create-users.sh" || fail "10-create-users.sh 缺少 exporter 用户"
grep -Fq 'create user `exporter`@`%`' "$ROOT/README.md" || fail "README 缺少存量 exporter 用户 SQL"
grep -Fq 'MYSQL_EXPORTER_PASSWORD' "$ROOT/README.md" || fail "README 未说明 exporter 口令来源（profile 键）"
grep -Fq 'runtime/mysqld-exporter/my.cnf' "$ROOT/README.md" || fail "README 未说明 exporter 运行时配置来源"
grep -q 'glseven-overview' "$ROOT/README.md" || fail "README 缺少监控仪表盘说明"
pass "exporter user/docs"

[ -s "$ROOT/observability/elk/logstash/config/03-json-filter.conf" ] 2>/dev/null && fail "Logstash 已下线，不应再有 filter"
grep -Fq 'LOGSTASH_START: "0"' "$ROOT/observability/docker-compose.yml" || fail "elk 未关闭 Logstash"
grep -Fq 'output.elasticsearch' "$ROOT/observability/filebeat/conf/filebeat.yml" || fail "filebeat 未直写 ES"
grep -Fq 'output.logstash' "$ROOT/observability/filebeat/conf/filebeat.yml" && fail "filebeat 仍指向 logstash"
grep -Fq 'script' "$ROOT/observability/filebeat/conf/filebeat.yml" || fail "filebeat 缺少 level 解析 processor"
KIBANA_SETUP="$ROOT/common/setup-kibana.sh"
[ -s "$KIBANA_SETUP" ] || fail "缺少 setup-kibana.sh"
grep -q 'filebeat-' "$KIBANA_SETUP" || fail "setup-kibana 未引用 filebeat-*"
grep -q 'timeFieldName' "$KIBANA_SETUP" || fail "setup-kibana 未设置时间字段"
grep -q 'setup-kibana.sh' "$ROOT/README.md" || fail "README 缺少 setup-kibana 说明"
pass "kibana log view"

grep -Fq '${DOCKER_ROOT_DIR:-/var/lib/docker}/containers:/var/lib/docker/containers:ro' "$ROOT/observability/docker-compose.yml" || fail "filebeat 未使用 DOCKER_ROOT_DIR"
grep -q '^DOCKER_ROOT_DIR=' "$ROOT/.env.local.example" || fail "local 示例缺少 DOCKER_ROOT_DIR"
grep -q '^DOCKER_ROOT_DIR=' "$ROOT/.env.sit.example" || fail "sit 示例缺少 DOCKER_ROOT_DIR"
pass "filebeat docker root"

printf 'observability tests: OK\n'
