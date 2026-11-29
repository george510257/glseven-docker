# 三期日志视图（Kibana data view + 级别解析）设计

> 状态：已批准（2026-11-29）
> 上位设计：`docs/superpowers/specs/2026-11-28-unify-accounts-monitoring-design.md` §9

## 目标

让 `filebeat → logstash → Elasticsearch` 链路在 Kibana 中真正可用：

- 创建 data view `filebeat-*`，Discover 可按容器、流、级别检索。
- logstash 解析容器 JSON 日志的 `level`（并兼容常见纯文本级别），便于过滤。
- 提供幂等的一次性脚本与 README 步骤；不引入 Kibana 预置仪表盘。

## 现状

- filebeat 采集全部容器日志（排除自身与 nginx），直发 `elk:5044`。
- logstash 仅覆盖 beats 输入（明文）；默认输出到 ES，索引前缀 `filebeat-`。
- Kibana 无 data view，Discover 为空；日志中的 JSON `level` 未被提取。

## 变更

1. `observability/elk/logstash/config/03-json-filter.conf`：
   - 对以 `{` 开头的 `message` 使用 `json` filter（`skip_on_invalid_json`），提取 `level` / `severity` / `log.level`；
   - 纯文本用 grok 提取 `TRACE|DEBUG|INFO|WARN|ERROR|FATAL`；
   - `level` 统一小写，删除临时解析字段。
2. `observability/docker-compose.yml`：elk 挂载该 filter（`:ro`）。
3. `common/setup-kibana.sh`：等待 Kibana 就绪，幂等创建/更新 data view `filebeat-*`（名称 Filebeat，时间字段 `@timestamp`）。
4. `ci/scripts/test-observability.sh`、`test-readonly-mounts.sh`：断言 filter、挂载、脚本与 README。
5. README：ELK 小节补 data view 创建命令与 `level` 字段说明。

## 非目标

- 不做 Kibana 仪表盘/告警（后续按需）。
- 不改 ES 安全（sebp/elk 默认关闭）。
- Apple Silicon 上 elk 仍跳过；三期验收在 amd64 服务器执行。

## 验收

1. `bash common/setup-kibana.sh` 在服务器执行后，`GET /api/data_views` 返回 `filebeat-*`。
2. Kibana Discover 选择 Filebeat data view 能看到日志，`level` 字段可筛选。
3. 重复执行脚本不重复创建。
4. 全量 `ci/scripts/test-*.sh`、`check-consistency --strict`、`git diff --check` 通过。
