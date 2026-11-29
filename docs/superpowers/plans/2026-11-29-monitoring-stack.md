# 二期监控实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 observability 域加入 6 个 exporter、Prometheus 告警规则与 5 个 Grafana 仪表盘，让宿主/容器/数据库/可用性指标可见。

**Architecture:** 所有 exporter 作为 observability Compose 服务运行在 `glseven` 网络，仅容器内暴露端口；Prometheus 新增静态 job 与 `rule_files`；Grafana 通过现有 provisioning 自动加载新 JSON；不部署 Alertmanager。

**Tech Stack:** Docker Compose、Prometheus v3.14、Grafana 13、node-exporter 1.9.1、cAdvisor 0.49.1、mysqld-exporter 0.17.2、redis_exporter 1.67.0、percona mongodb_exporter 0.43.0、blackbox-exporter 0.27.0、Bash 3.2 测试。

**Spec:** `docs/superpowers/specs/2026-11-29-monitoring-stack-design.md`

## Global Constraints

- 不新增宿主端口；不修改 portal。
- 所有服务 `extends: *healthy`，首字段必须是 `extends`；镜像无探针工具的用 `test: ["NONE"]`。
- 配置挂载一律 `:ro`；每个 exporter 加 `deploy.resources.limits.memory`。
- 新服务加入 `common/compose-list.sh` 的 Apple Silicon 白名单与 `common/check-consistency.sh` 的 `INTERNAL_ONLY`。
- 脚本兼容 Bash 3.2；CI 无 jq/python，测试只用 bash/grep。
- 容器总数 27 → 33；README/CLAUDE.md 与 `test-doc-consistency.sh` 同步。
- 提交信息中文 + conventional 前缀。

## Review Focus

1. **MySQL 9 caching_sha2 与 mysqld-exporter**：认证不兼容会导致 9104 无指标。预期：`mysql_up` 为 1；失败则调整 DSN/认证插件。
2. **Percona Mongo exporter**：`MONGODB_URI` 与 `--collect-all` 不被识别会导致 9216 空。预期：`mongodb_up` 为 1。
3. **cAdvisor 权限/挂载**：缺少 privileged 或 `/var/lib/docker` 会无容器指标；arm64 需可启动。预期：`container_cpu_usage_seconds_total` 有数据。
4. **Blackbox 目标噪音**：GitLab（sit-only）与 elk（arm64 跳过）不纳入探针，避免常态误报。预期：本地/服务器探针目标均 up。
5. **Grafana provisioning JSON**：非法 JSON 会导致整个 dashboards provider 加载失败。预期：Grafana 日志无 provisioning 错误，仪表盘列表出现 6 个。

## File Structure

**Create**
- `observability/prometheus/conf/rules/glseven.yml`
- `observability/blackbox/conf/blackbox.yml`
- `observability/grafana/conf/dashboards/glseven-overview.json`
- `observability/grafana/conf/dashboards/glseven-host.json`
- `observability/grafana/conf/dashboards/glseven-containers.json`
- `observability/grafana/conf/dashboards/glseven-databases.json`
- `observability/grafana/conf/dashboards/glseven-availability.json`

**Modify**
- `observability/docker-compose.yml`（6 个 exporter + rules/blackbox 挂载）
- `observability/prometheus/conf/prometheus.yml`（job + rule_files）
- `common/compose-list.sh`（Apple Silicon 白名单）
- `common/check-consistency.sh`（INTERNAL_ONLY）
- `infra/mysql/docker-entrypoint-initdb.d/init.sql`（exporter 用户）
- `ci/scripts/test-observability.sh`（断言）
- `ci/scripts/test-readonly-mounts.sh`（rules/blackbox 只读挂载）
- `ci/scripts/test-doc-consistency.sh`（27 → 33）
- `README.md`、`CLAUDE.md`（数量、监控章节、存量 SQL）

---

### Task 1: Exporter 服务与启动白名单

**Files:**
- Modify: `observability/docker-compose.yml`
- Modify: `common/compose-list.sh`
- Modify: `common/check-consistency.sh`
- Modify: `ci/scripts/test-observability.sh`

**Interfaces:**
- Produces: 服务名 `node-exporter`、`cadvisor`、`mysqld-exporter`、`redis-exporter`、`mongodb-exporter`、`blackbox-exporter`，IP `.5`–`.10`；供 Task 2 的 job 名与 Task 3 的查询使用。

- [ ] **Step 1: 追加失败断言**

在 `ci/scripts/test-observability.sh` 末尾追加：

```bash
OBS="$ROOT/observability/docker-compose.yml"
for svc in node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter; do
  grep -q "^  ${svc}:$" "$OBS" || fail "缺少 exporter 服务 $svc"
done
! grep -q '^    ports:' "$OBS" || fail "observability 不应发布宿主端口"
for svc in node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter; do
  grep -q " $svc" "$ROOT/common/check-consistency.sh" || fail "INTERNAL_ONLY 缺少 $svc"
  grep -q " $svc" "$ROOT/common/compose-list.sh" || fail "Apple Silicon 白名单缺少 $svc"
done
pass "exporters present"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash ci/scripts/test-observability.sh`
Expected: `FAIL: 缺少 exporter 服务 node-exporter`

- [ ] **Step 3: 新增 6 个服务**

在 `observability/docker-compose.yml` 的 `grafana` 与 `filebeat` 之间插入（IP 从 `.5` 到 `.10`；全部 `test: ["NONE"]`、128–256M 内存上限）：

```yaml
  node-exporter:
    extends: *healthy
    image: prom/node-exporter:v1.9.1
    container_name: node-exporter
    hostname: node-exporter
    pid: host
    command:
      - --path.procfs=/host/proc
      - --path.sysfs=/host/sys
      - --path.rootfs=/host/root
    volumes:
      - /proc:/host/proc:ro
      - /sys:/host/sys:ro
      - /:/host/root:ro,rslave
    networks:
      glseven:
        ipv4_address: 172.18.2.5
    healthcheck:
      test: ["NONE"]
    deploy:
      resources:
        limits:
          memory: 128M

  cadvisor:
    extends: *healthy
    image: gcr.io/cadvisor/cadvisor:v0.49.1
    container_name: cadvisor
    hostname: cadvisor
    privileged: true
    devices:
      - /dev/kmsg
    volumes:
      - /:/rootfs:ro
      - /var/run:/var/run:ro
      - /sys:/sys:ro
      - /var/lib/docker/:/var/lib/docker:ro
      - /dev/disk/:/dev/disk:ro
    networks:
      glseven:
        ipv4_address: 172.18.2.6
    healthcheck:
      test: ["NONE"]
    deploy:
      resources:
        limits:
          memory: 256M

  mysqld-exporter:
    extends: *healthy
    image: prom/mysqld-exporter:v0.17.2
    container_name: mysqld-exporter
    hostname: mysqld-exporter
    environment:
      DATA_SOURCE_NAME: "exporter:exporter@(mysql:3306)/"
    networks:
      glseven:
        ipv4_address: 172.18.2.7
    healthcheck:
      test: ["NONE"]
    deploy:
      resources:
        limits:
          memory: 128M

  redis-exporter:
    extends: *healthy
    image: oliver006/redis_exporter:v1.67.0
    container_name: redis-exporter
    hostname: redis-exporter
    environment:
      REDIS_ADDR: "redis://redis:6379"
      REDIS_PASSWORD: "${REDIS_PASSWORD:-glseven_redis_2024}"
    networks:
      glseven:
        ipv4_address: 172.18.2.8
    healthcheck:
      test: ["NONE"]
    deploy:
      resources:
        limits:
          memory: 128M

  mongodb-exporter:
    extends: *healthy
    image: percona/mongodb_exporter:0.43.0
    container_name: mongodb-exporter
    hostname: mongodb-exporter
    environment:
      MONGODB_URI: "mongodb://root:root@mongo:27017"
    command: ["--collect-all"]
    networks:
      glseven:
        ipv4_address: 172.18.2.9
    healthcheck:
      test: ["NONE"]
    deploy:
      resources:
        limits:
          memory: 256M

  blackbox-exporter:
    extends: *healthy
    image: prom/blackbox-exporter:v0.27.0
    container_name: blackbox-exporter
    hostname: blackbox-exporter
    volumes:
      - ./blackbox/conf/blackbox.yml:/etc/blackbox_exporter/config.yml:ro
    networks:
      glseven:
        ipv4_address: 172.18.2.10
    healthcheck:
      test: ["NONE"]
    deploy:
      resources:
        limits:
          memory: 128M
```

- [ ] **Step 4: 更新白名单**

`common/compose-list.sh`：

```bash
COMPOSE_SERVICES_OBSERVABILITY_APPLE_SILICON=(prometheus grafana node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter)
```

`common/check-consistency.sh`：

```bash
INTERNAL_ONLY="filebeat gitlab-runner node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-exporter"
```

- [ ] **Step 5: 创建 blackbox 配置**

创建 `observability/blackbox/conf/blackbox.yml`：

```yaml
modules:
  http_2xx:
    prober: http
    timeout: 5s
    http:
      preferred_ip_protocol: ip4
  tcp_connect:
    prober: tcp
    timeout: 5s
```

- [ ] **Step 6: 运行确认通过**

Run: `bash ci/scripts/test-observability.sh`
Expected: 包含 `ok: exporters present`。

- [ ] **Step 7: 提交**

```bash
git add observability/docker-compose.yml observability/blackbox/conf/blackbox.yml common/compose-list.sh common/check-consistency.sh ci/scripts/test-observability.sh
git commit -m "feat(monitoring): 增加 exporter 服务与启动白名单"
```

---

### Task 2: Prometheus job 与告警规则

**Files:**
- Modify: `observability/prometheus/conf/prometheus.yml`
- Modify: `observability/docker-compose.yml`（rules 挂载）
- Create: `observability/prometheus/conf/rules/glseven.yml`
- Modify: `ci/scripts/test-observability.sh`

**Interfaces:**
- Consumes: Task 1 的服务名/端口。
- Produces: job 名 `node-exporter`、`cadvisor`、`mysqld-exporter`、`redis-exporter`、`mongodb-exporter`、`blackbox-http`、`blackbox-tcp`、`filebeat`。

- [ ] **Step 1: 追加失败断言**

```bash
PROM="$ROOT/observability/prometheus/conf/prometheus.yml"
for job in node-exporter cadvisor mysqld-exporter redis-exporter mongodb-exporter blackbox-http blackbox-tcp filebeat; do
  grep -q "job_name: \"${job}\"" "$PROM" || fail "Prometheus 缺少 job $job"
done
grep -q 'rule_files:' "$PROM" || fail "Prometheus 缺少 rule_files"
RULES="$ROOT/observability/prometheus/conf/rules/glseven.yml"
[ -s "$RULES" ] || fail "缺少告警规则文件"
for alert in InstanceDown HostHighCpu HostHighMemory HostDiskLow MySQLDown RedisDown MongoDBDown ProbeFailed ContainerOOM; do
  grep -q "alert: ${alert}" "$RULES" || fail "规则缺少 $alert"
done
grep -q './prometheus/conf/rules:/etc/prometheus/rules:ro' "$ROOT/observability/docker-compose.yml" || fail "rules 未挂载"
pass "prometheus jobs/rules"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash ci/scripts/test-observability.sh`
Expected: `FAIL: Prometheus 缺少 job node-exporter`

- [ ] **Step 3: 修改 Prometheus 配置**

`observability/prometheus/conf/prometheus.yml` 顶部增加：

```yaml
rule_files:
  - /etc/prometheus/rules/*.yml
```

在 `grafana` job 之后追加：

```yaml
  - job_name: "node-exporter"
    static_configs:
      - targets: [ "node-exporter:9100" ]

  - job_name: "cadvisor"
    static_configs:
      - targets: [ "cadvisor:8080" ]

  - job_name: "mysqld-exporter"
    static_configs:
      - targets: [ "mysqld-exporter:9104" ]

  - job_name: "redis-exporter"
    static_configs:
      - targets: [ "redis-exporter:9121" ]

  - job_name: "mongodb-exporter"
    static_configs:
      - targets: [ "mongodb-exporter:9216" ]

  - job_name: "filebeat"
    static_configs:
      - targets: [ "filebeat:5066" ]

  - job_name: "blackbox-http"
    metrics_path: /probe
    params:
      module: [ http_2xx ]
    static_configs:
      - targets:
          - http://nginx:8080/
          - http://grafana:3000/api/health
          - http://prometheus:9090/-/healthy
          - http://keycloak:8080/realms/glseven
          - http://open-webui:8080/health
          - http://rabbitmq:15672/
          - http://nexus3:8081/service/rest/v1/status
          - http://portainer:9000/
          - http://nacos:8080/v3/console/health/readiness
          - http://apisix:9080/
          - http://php-ldap-admin:8080/
          - http://xxl-job-admin:8080/xxl-job-admin/actuator/health
          - http://adminer:8080/
          - http://mongo-express:8081/
          - http://moontv:3000/
          - http://ollama:11434/
          - http://iptv:1905/
    relabel_configs:
      - source_labels: [ __address__ ]
        target_label: __param_target
      - source_labels: [ __param_target ]
        target_label: instance
      - target_label: __address__
        replacement: blackbox-exporter:9115

  - job_name: "blackbox-tcp"
    metrics_path: /probe
    params:
      module: [ tcp_connect ]
    static_configs:
      - targets:
          - mysql:3306
          - redis:6379
          - mongo:27017
          - kafka:9092
          - openldap:389
          - etcd:2379
    relabel_configs:
      - source_labels: [ __address__ ]
        target_label: __param_target
      - source_labels: [ __param_target ]
        target_label: instance
      - target_label: __address__
        replacement: blackbox-exporter:9115
```

- [ ] **Step 4: 挂载 rules**

`observability/docker-compose.yml` 的 prometheus `volumes` 追加：

```yaml
      - ./prometheus/conf/rules:/etc/prometheus/rules:ro
```

- [ ] **Step 5: 创建规则文件**

创建 `observability/prometheus/conf/rules/glseven.yml`：

```yaml
groups:
  - name: glseven
    rules:
      - alert: InstanceDown
        expr: up == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "实例 {{ $labels.job }} 掉线"
          description: "{{ $labels.instance }} 已连续 2 分钟不可达"
      - alert: HostHighCpu
        expr: 100 - (avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100) > 85
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "宿主 CPU 使用率过高"
          description: "{{ $labels.instance }} CPU > 85% 持续 10 分钟"
      - alert: HostHighMemory
        expr: (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100 > 90
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "宿主内存使用率过高"
          description: "{{ $labels.instance }} 内存 > 90% 持续 10 分钟"
      - alert: HostDiskLow
        expr: node_filesystem_avail_bytes{mountpoint="/",fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{mountpoint="/",fstype!~"tmpfs|overlay"} * 100 < 10
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "宿主磁盘可用空间不足"
          description: "{{ $labels.instance }} 根分区可用 < 10%"
      - alert: MySQLDown
        expr: mysql_up == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "MySQL exporter 无法连接"
          description: "mysql_up == 0 持续 2 分钟"
      - alert: RedisDown
        expr: redis_up == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "Redis exporter 无法连接"
          description: "redis_up == 0 持续 2 分钟"
      - alert: MongoDBDown
        expr: mongodb_up == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "MongoDB exporter 无法连接"
          description: "mongodb_up == 0 持续 2 分钟"
      - alert: ProbeFailed
        expr: probe_success == 0
        for: 2m
        labels:
          severity: warning
        annotations:
          summary: "服务探针失败"
          description: "{{ $labels.instance }} 连续 2 分钟探测失败"
      - alert: ContainerOOM
        expr: increase(container_oom_events_total[10m]) > 0
        labels:
          severity: warning
        annotations:
          summary: "容器发生 OOM"
          description: "{{ $labels.name }} 在 10 分钟内发生 OOM"
```

- [ ] **Step 6: 运行确认通过**

Run: `bash ci/scripts/test-observability.sh`
Expected: 包含 `ok: prometheus jobs/rules`。

- [ ] **Step 7: 提交**

```bash
git add observability/prometheus/conf/prometheus.yml observability/prometheus/conf/rules/glseven.yml observability/docker-compose.yml ci/scripts/test-observability.sh
git commit -m "feat(monitoring): 增加 Prometheus job 与告警规则"
```

---

### Task 3: Grafana 仪表盘

**Files:**
- Create: `observability/grafana/conf/dashboards/glseven-overview.json`
- Create: `observability/grafana/conf/dashboards/glseven-host.json`
- Create: `observability/grafana/conf/dashboards/glseven-containers.json`
- Create: `observability/grafana/conf/dashboards/glseven-databases.json`
- Create: `observability/grafana/conf/dashboards/glseven-availability.json`
- Modify: `ci/scripts/test-observability.sh`

**Interfaces:**
- Consumes: 数据源 uid `prometheus`；Prometheus 指标名（`up`、`ALERTS`、`node_*`、`container_*`、`mysql_*`、`redis_*`、`mongodb_*`、`probe_*`）。

- [ ] **Step 1: 追加失败断言**

```bash
DASH_DIR="$ROOT/observability/grafana/conf/dashboards"
for d in glseven-overview glseven-host glseven-containers glseven-databases glseven-availability; do
  [ -s "$DASH_DIR/$d.json" ] || fail "缺少仪表盘 $d"
  grep -q "\"uid\": \"$d\"" "$DASH_DIR/$d.json" || fail "$d uid 不匹配"
  grep -q '"prometheus"' "$DASH_DIR/$d.json" || fail "$d 未引用 prometheus 数据源"
done
grep -q 'ALERTS' "$DASH_DIR/glseven-overview.json" || fail "总览缺少告警面板"
grep -q 'probe_success' "$DASH_DIR/glseven-availability.json" || fail "可用性缺少 probe_success"
pass "dashboards present"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash ci/scripts/test-observability.sh`
Expected: `FAIL: 缺少仪表盘 glseven-overview`

- [ ] **Step 3: 创建 5 个仪表盘**

每个文件使用 `schemaVersion: 39`、`refresh: "30s"`、数据源 `{"type":"prometheus","uid":"prometheus"}`，panel 数量 3–5，至少包含：

- overview：`sum(up)` 在线数、`sum(ALERTS{alertstate="firing"})` 告警数、`100 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m]))*100`、`node_memory_MemAvailable_bytes/node_memory_MemTotal_bytes`、`mysql_up`/`redis_up`/`mongodb_up`、`sum(probe_success == 1)`。
- host：CPU、内存、根分区使用率、网络收发。
- containers：`container_cpu_usage_seconds_total` 速率、`container_memory_working_set_bytes`、`increase(container_oom_events_total[10m])`。
- databases：`mysql_global_status_threads_connected`、`rate(mysql_global_status_queries[5m])`、`redis_memory_used_bytes`、`redis_connected_clients`、`mongodb_connections`、`rate(mongodb_op_counters_total[5m])`。
- availability：`probe_success` 表格、`probe_duration_seconds` 时序。

- [ ] **Step 4: 运行确认通过**

Run: `bash ci/scripts/test-observability.sh`
Expected: 包含 `ok: dashboards present`。

- [ ] **Step 5: 校验 JSON 并提交**

Run: `python3 -c 'import json,glob; [json.load(open(f)) for f in glob.glob("observability/grafana/conf/dashboards/*.json")]; print("dashboards json: valid")'`
Expected: `dashboards json: valid`

```bash
git add observability/grafana/conf/dashboards ci/scripts/test-observability.sh
git commit -m "feat(monitoring): 增加 5 个 Grafana 仪表盘"
```

---

### Task 4: MySQL exporter 用户与文档

**Files:**
- Modify: `infra/mysql/docker-entrypoint-initdb.d/init.sql`
- Modify: `ci/scripts/test-observability.sh`
- Modify: `ci/scripts/test-readonly-mounts.sh`
- Modify: `ci/scripts/test-doc-consistency.sh`
- Modify: `README.md`
- Modify: `CLAUDE.md`

**Interfaces:**
- Consumes: Task 1 的 exporter 名称与 Task 2 的 rules 路径。

- [ ] **Step 1: 追加失败断言**

`test-observability.sh`：

```bash
grep -q "create user \`exporter\`@\`%\`" "$ROOT/infra/mysql/docker-entrypoint-initdb.d/init.sql" || fail "init.sql 缺少 exporter 用户"
grep -q 'exporter:exporter' "$ROOT/README.md" || fail "README 缺少存量 exporter 用户 SQL"
grep -q 'glseven-overview' "$ROOT/README.md" || fail "README 缺少监控仪表盘说明"
```

`test-readonly-mounts.sh`：

```bash
check_mount observability/docker-compose.yml './prometheus/conf/rules:/etc/prometheus/rules:ro'
check_mount observability/docker-compose.yml './blackbox/conf/blackbox.yml:/etc/blackbox_exporter/config.yml:ro'
```

`test-doc-consistency.sh` 把 `27 个容器` 改为 `33 个容器`。

- [ ] **Step 2: 运行确认失败**

Run: `bash ci/scripts/test-observability.sh`
Expected: `FAIL: init.sql 缺少 exporter 用户`

- [ ] **Step 3: 修改 SQL 与文档**

`init.sql` 在 `flush privileges;` 前追加：

```sql
-- Prometheus mysqld-exporter
create user `exporter`@`%` identified with caching_sha2_password by 'exporter';
grant process, replication client, select on *.* to `exporter`@`%`;
```

README 监控章节补充：exporter 列表、6 个仪表盘、告警查看方式、arm64 说明、存量卷 SQL：

```sql
create user `exporter`@`%` identified with caching_sha2_password by 'exporter';
grant process, replication client, select on *.* to `exporter`@`%`;
```

CLAUDE.md 与 README 的容器数量 27 → 33；observability 服务表补 exporter（.5–.10）。

- [ ] **Step 4: 运行确认通过**

Run: `bash ci/scripts/test-observability.sh && bash ci/scripts/test-readonly-mounts.sh && bash ci/scripts/test-doc-consistency.sh`
Expected: 三个脚本均 OK。

- [ ] **Step 5: 提交**

```bash
git add infra/mysql/docker-entrypoint-initdb.d/init.sql ci/scripts/test-observability.sh ci/scripts/test-readonly-mounts.sh ci/scripts/test-doc-consistency.sh README.md CLAUDE.md
git commit -m "docs(monitoring): 补 exporter 用户、仪表盘与数量说明"
```

---

### Task 5: 服务器部署与验证

- [ ] **Step 1: 同步代码**

```bash
ssh legion 'cd /vol1/1000/glseven-docker && git pull --ff-only'
```

- [ ] **Step 2: 创建存量 MySQL exporter 用户**

```bash
ssh legion 'cd /vol1/1000/glseven-docker && sudo docker exec mysql mysql -uroot -proot -e "create user if not exists '\''exporter'\''@'\''%'\'' identified with caching_sha2_password by '\''exporter'\''; grant process, replication client, select on *.* to '\''exporter'\''@'\''%'\''; flush privileges;"'
```

- [ ] **Step 3: 重建 observability**

```bash
ssh legion 'cd /vol1/1000/glseven-docker && sudo docker compose --env-file .env.sit -f observability/docker-compose.yml up -d --force-recreate'
```

- [ ] **Step 4: 验证 targets**

```bash
ssh legion 'curl -fsS http://127.0.0.1:9090/api/v1/targets' | grep -o '"job":"[^"]*"\|"health":"[^"]*"' | sort | uniq -c
```

Expected: 新 job 均为 `"health":"up"`（filebeat/elk 在 arm64 为预期 down）。

- [ ] **Step 5: 浏览器验证**

- Grafana `http://grafana.glseven.local:3000` 登录后能看到 6 个仪表盘，总览有数据。
- Prometheus `http://prometheus.glseven.local:9090/alerts` 能加载规则。

- [ ] **Step 6: 全量校验**

```bash
for t in ci/scripts/test-*.sh; do bash "$t"; done
bash common/check-consistency.sh --strict
git diff --check
```

Expected: 全部通过；提交并推送后 CI 绿色。
