# 二期监控（Exporter 栈 + 告警规则 + 仪表盘）设计

> 状态：已批准（2026-11-29）
> 上位设计：`docs/superpowers/specs/2026-11-28-unify-accounts-monitoring-design.md` §8

## 目标

把现有"能抓 7 个 job、但看不到宿主/容器/数据库"的 Prometheus 补成一套可用的监控面：

- 宿主、容器、MySQL、Redis、MongoDB 指标接入。
- 全部常驻服务入口的 HTTP/TCP 可用性探测。
- Prometheus 告警规则可查；Grafana 预置精简仪表盘可见。
- 不引入 Alertmanager（沿用上位设计的"暂不推外部"）。

## 非目标

- 不做外部告警推送、不做告警静默/路由。
- 不导入社区大屏（node-exporter-full 等数千行 JSON）。
- 不接入 Kafka（需 JMX exporter）、ES（需插件）、moontv（无原生端点）。
- 不新增宿主端口；所有 exporter 仅容器网络内暴露。

## 新增组件（observability 域，172.18.2.x）

| 服务 | 镜像 | 端口 | IP | 说明 |
|---|---|---|---|---|
| node-exporter | `prom/node-exporter:v1.9.1` | 9100 | .5 | `pid: host`，挂 `/proc`、`/sys`、`/`（rootfs） |
| cadvisor | `gcr.io/cadvisor/cadvisor:v0.49.1` | 8080 | .6 | privileged；挂 `/`、`/var/run`、`/sys`、`/var/lib/docker`、`/dev/disk` |
| mysqld-exporter | `prom/mysqld-exporter:v0.17.2` | 9104 | .7 | `--config.my-cnf`，`[client] user=exporter` |
| redis-exporter | `oliver006/redis_exporter:v1.67.0` | 9121 | .8 | `REDIS_ADDR=redis://redis:6379`，口令取 `${REDIS_PASSWORD}` |
| mongodb-exporter | `percona/mongodb_exporter:0.43.0` | 9216 | .9 | `MONGODB_URI=mongodb://root:root@mongo:27017`，`--collect-all` |
| blackbox-exporter | `prom/blackbox-exporter:v0.27.0` | 9115 | .10 | 配置挂载 `blackbox/conf/blackbox.yml`；http_2xx / tcp_connect |

约束：

- 全部 `extends: *healthy`；镜像无探针工具的用 `healthcheck.test: ["NONE"]`。
- 全部 `deploy.resources.limits.memory`（128–256M）。
- 全部加入 `common/compose-list.sh` 的 `COMPOSE_SERVICES_OBSERVABILITY_APPLE_SILICON`（cAdvisor 已确认有 arm64）。
- 全部加入 `common/check-consistency.sh` 的 `INTERNAL_ONLY`。
- 配置挂载一律 `:ro`。

## Prometheus

新增 job：node-exporter、cadvisor、mysqld-exporter、redis-exporter、mongodb-exporter、blackbox-http、blackbox-tcp（共 14 个，含原有 7 个）。filebeat 5066 只有 JSON 自监控与 `/stats`，不接 Prometheus。

blackbox 目标（仅常驻服务；sit 专属的 GitLab 与 arm64 跳过的 elk 不纳入，避免误报）：

- HTTP：portal/nginx、grafana、prometheus、keycloak、open-webui、rabbitmq、nexus3、portainer、nacos、php-ldap-admin、xxl-job-admin、adminer、moontv、ollama、iptv。
- 不纳入 HTTP 探针：mongo-express（需 Basic Auth）、apisix 数据面（无路由时 404 属预期）；如需监控，另配带认证/密钥的模块。
- TCP：mysql、redis、mongo、kafka、openldap、etcd。

规则文件 `prometheus/conf/rules/glseven.yml`（以 `rule_files` 挂载）：

- `InstanceDown`：`up == 0`，2m。
- `HostHighCpu` / `HostHighMemory` / `HostDiskLow`。
- `MySQLDown`（`mysql_up == 0`）、`RedisDown`（`redis_up == 0`）、`MongoDBDown`（`mongodb_up == 0`）。
- `ProbeFailed`（`probe_success == 0`）。
- `ContainerOOM`（`increase(container_oom_events_total[10m]) > 0`）。

告警只在 Prometheus `/alerts` 与 Grafana 总览面板可见；无 Alertmanager。

## Grafana 仪表盘（provisioning 自动加载）

| 文件 | 内容 |
|---|---|
| `glseven-overview.json` | 目标在线数、firing 告警数、宿主 CPU/内存/磁盘、数据库状态、探针状态 |
| `glseven-host.json` | CPU/内存/磁盘/网络时序 |
| `glseven-containers.json` | 容器 CPU/内存、OOM/启动变化 |
| `glseven-databases.json` | MySQL 连接/QPS、Redis 内存/客户端、Mongo 操作/连接 |
| `glseven-availability.json` | 各入口 probe_success 与探测耗时 |

保留现有 `glseven-targets.json`。

## MySQL exporter 用户

`infra/mysql/docker-entrypoint-initdb.d/init.sql` 新增：

```sql
create user `exporter`@`%` identified with caching_sha2_password by 'exporter';
grant process, replication client, select on *.* to `exporter`@`%`;
```

存量卷在 README 提供同样的手动 SQL。

## 测试与文档

- 扩展 `ci/scripts/test-observability.sh`：服务存在、无宿主端口、job、规则、仪表盘、INTERNAL_ONLY、Apple Silicon 白名单、MySQL 用户、README 手动 SQL。
- `test-readonly-mounts.sh` 增加 rules/blackbox 配置的 `:ro` 断言。
- `test-doc-consistency.sh` 的容器数量 27 → 33；README/CLAUDE.md 同步。
- README：监控章节补 exporter、仪表盘、告警查看方式与 arm64 说明。

## 风险

- Docker Desktop（macOS）上 node-exporter/cAdvisor 读到的是 Linux VM 指标，非 macOS 本体——可接受。
- arm64 上 filebeat/elk 仍跳过，Prometheus 的 filebeat job 会显示 down；README 说明为预期。
- MySQL 9 的 caching_sha2 认证与 mysqld-exporter 兼容性需在服务器实测；失败则改用 exporter 专用 native 认证或调整 DSN。
- Percona exporter 的 `MONGODB_URI`/`--collect-all` 需实测；失败则改命令行参数。
- 告警规则阈值为开发默认值，后续按需调整。

## 验收

1. `docker compose --env-file .env.sit -f observability/docker-compose.yml config -q` 通过。
2. Prometheus `/api/v1/targets` 中新增 job 全部 up（arm64 上 filebeat/elk 除外）。
3. Grafana 能看到 6 个仪表盘（含原 Targets），总览页有数据。
4. Prometheus `/rules` 加载规则；制造一个 down 目标能看到 firing 告警（可选）。
5. 全量 `ci/scripts/test-*.sh`、`check-consistency --strict`、`git diff --check` 通过。
