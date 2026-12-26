# glseven-docker 全量升级与安全债清理设计

日期：2026-12-27
状态：待 owner 审批
仓库：`george510257/glseven-docker`（主检出 `E:/workspace/glseven-docker`）

## 1. 意图与原因

owner 要“分析并优化升级”，明确目标为：**把全部镜像版本跟上上游最新（含大版本），同时清理安全债**，并选定一次性完成的路线（方案 B）。现状是 29 个镜像全部为精确 tag、无浮动 tag、无 digest 锁定，但普遍落后于上游；同时存在明文/重复/漂移的默认凭据与 sit 端口全量暴露缺少告警。

**owner 已确认的实施前提（2026-12-27）**
- 在 `192.168.31.100` 这台机器上执行升级。
- 存量数据/手工配置**无需保留，可直接重建**（全新数据卷、全新初始化）；仍先做快照留底。
- 凭据收口范围：**全部 tracked 明文凭据都收口**，包括 Keycloak client secrets（realm JSON）、`grafana.ini`、`gitlab.env`、`moontv.env`、phpLDAPadmin `APP_KEY` 以及 `skills/glseven-env` 的读取约定。
- 现有口令值**保留不轮换**，只迁到 profile/生成文件并加告警。
- 无仓库外 xxl-job 执行器或其他外部消费方。
- 接受一次性维护窗口停机、本机快照和人工按快照回滚。

## 2. 目标、非目标、反目标

**目标**
- infra / observability / security / platform / apps / portal 六域全部 29 个镜像升级到核实过的最新上游 tag（`mongo-express`、`moontv` 已是上游最新，不变）。
- 凭据单一来源：消除**全部** tracked 文件中的明文/重复口令（含 Keycloak client secrets、`grafana.ini`、`gitlab.env`、`moontv.env`、`APP_KEY`），统一收口到 gitignored 的 profile（`.env.local` / `.env.sit`）并由 compose 注入或启动时渲染；同步更新 `skills/glseven-env` 的读取约定。口令值保留不轮换。
- 安全告警：`preflight` 对 sit 使用默认弱口令、以及 `PORT_BIND_IP=0.0.0.0`/`::` 给出明确 WARN。
- 同步修正与本轮相关的文档漂移（README 轮换清单、Keycloak README、nginx.conf stream 计数、OpenLDAP 过时说明）。
- 所有升级有明确备份、迁移、回滚步骤；`ci/validate.sh` 全部通过。
- 执行在 `192.168.31.100` 上完成。

**非目标**
- 不做 TLS/HTTPS、生产级高可用（Keycloak 继续 `start-dev`）、Alertmanager/外部告警、硬 `mem_limit/cpus`、Compose include/模板生成器、compose profiles 控 sit-only、Kubernetes、恢复 APISIX/etcd/ollama/open-webui、Logstash、Kibana 预置仪表盘、mongo-express 1.1.0 RC、全部 HTTP 收敛 8080（均为既有文档已否决或已说明）。
- 不改端口原生映射原则、不改启动顺序数据源 `common/compose-list.sh` 的设计。
- 不做 digest 锁定（见 6.4，单独后续提交）。
- 不做备份覆盖扩展、告警规则补齐、CI 机械校验补强（本次只做与升级/安全债直接相关的项；可另开事项）。

**反目标（技术可行也算失败）**
- 升级后任一组件数据不可恢复、启动失败或健康检查失败未处理。
- 把真实口令写进 git 跟踪文件或 CI 日志；profile 值在日志/进程 argv 中泄露。
- 为了升级改动已否决的架构决策。

## 3. 约束

- 仅 bash / Docker Compose v2；脚本需兼容 macOS Bash 3.2（见 `ci/scripts/test-*.sh`）。
- 执行主机为 `192.168.31.100`；升级期间暂停/避开 GitLab CI 对 `develop` 的自动 `deploy-sit`（见 5.1 与 8 节决定），所有 29 个镜像在同一个维护窗口内完成。
- 所有宿主端口由 `portal` nginx 独占；`portal/conf` 为只读挂载；stream 上游按名称静态解析。
- `env_file` 的内容不参与 Compose 插值；档案变量需在 `docker-compose.yml` 的 `environment:` 中显式引用 `${VAR:?...}` 才会注入容器并覆盖 env_file。
- 空数据卷才执行 init 脚本/首次初始化（mysql init.sql、mongo root、rabbitmq 默认用户、keycloak bootstrap、grafana admin 等）；存量数据卷需显式迁移命令。
- 本次可行性调研（2026-12-27）中镜像目标 tag 来源为 Docker Hub tags API / ghcr manifest / 官方发布页，具体见各组件条目；标注“未核实”的项目需在实施时实测。

## 4. 方案对比与选择

- **A. 分批渐进（补丁→次版本→大版本）**：风险最小、回滚精准，但轮次多。
- **B. 一次性全部升到上游最新（含大版本）+ 安全债清理**：一轮完成，故障定位与不可逆升级风险最高，需要更完整的备份/演练/回滚。**owner 选定 B。**
- **C. 先补自动化（digest 锁定 / 自动升级 PR）再补版本**：长期最优但本次成本高，后置为后续工作。

## 5. 范围一：全量镜像升级（29 个镜像）

### 5.1 总体做法

1. **存量数据直接重建**：owner 确认存量数据/手工配置无需保留，升级时按“全新数据卷 + 全新初始化”处理（`init.sql`/bootstrap/seed 生效），无需为 OpenLDAP/MySQL/Mongo/Nexus/GitLab 等做数据迁移或 LDAP 导出导入。**仍先备份再升级**：`bash backup.sh --profile sit` + 有状态组件数据卷停服务 tar 快照留底（验收通过前保留，用于万一需要回滚或找回东西）；重建前确认 `192.168.31.100` 上目标数据卷路径与清理步骤。
2. **升级顺序**沿用现有启动顺序：BASE（infra + observability）→ MySQL healthy 后 DEFERRED（security + platform + apps）→ PORTAL（nginx 最后）。同批内先升无状态组件/exporter，再升有状态/大版本组件。因数据卷全新重建，5.2 中各条目的“数据迁移/导出导入”步骤可跳过，但**配置/脚本层改动（如 OpenLDAP v2 环境变量/卷路径/seed LDIF 路径、xxl-job 3.5 schema 与 application.properties、Caddy/nginx 注释等）仍必须完成**，且“验证”步骤需逐项执行。
3. **联动项必须同窗口改完并验收**：
   - OpenLDAP 2.6.15 ↔ phpLDAPadmin ↔ Keycloak realm LDAP ↔ RabbitMQ `10-ldap.conf` ↔ portal openldap stream；
   - xxl-job-admin 3.5.0 ↔ 仓库内相关配置/外部执行器（若有）↔ MySQL `xxl_job` schema 脚本；
   - MongoDB 9.0 ↔ mongodb_exporter 0.56.0 ↔ mongo-express 1.0.2（兼容性未核实，需回归）；
   - Redis 口令变更需同时重建 redis 与 moontv；
   - filebeat 与 ELK 版本配套（见 5.2 对应行）。
4. **验证**：每批后 `ci/validate.sh`（`bash -n`、`ci/scripts/test-*.sh`、六域 `compose --env-file .env.local -f <域>/docker-compose.yml config -q`、`common/check-consistency.sh --strict`）；在可运行的 sit/local 环境做容器健康检查、`docker inspect`、关键 URL/端口探测、`ci/smoke-test.sh`；高风险组件按条目做数据级验收。
5. **回滚**：所有回滚以“升级前数据卷快照 + 旧镜像 tag + 旧配置”为准；不可逆升级（MySQL、Mongo、ELK、Nexus、Grafana DB、RabbitMQ feature flags、Kafka metadata、xxl-job DB schema、Keycloak Liquibase、OpenLDAP 新目录）不能只降镜像。

### 5.2 目标版本总表

| 域 | 组件 | 位置 | 当前 → 目标 | 风险 | 关键注意点 |
|---|---|---|---|---|---|
| infra | mysql | `infra/docker-compose.yml:20` | `9.7.2` → `26.10.0` | 高 | 日历版本号 YY.M.P.U；支持 9.7→26.10 原地升级；**26.10→9.7 不支持降级，只能恢复快照**；已移除 `group_replication_allow_local_lower_version_join`、`replica_parallel_type`；`init.sql` 语法检查未见冲突；JDBC 驱动（xxl-job/nacos/keycloak）对 26.10 兼容性未核实，staging 验证。升级后查日志、`SELECT VERSION()`、库与用户。 |
| infra | redis | `infra/docker-compose.yml:38` | `8.10.1` → `8.12.2` | 中 | 安全修复（Lua debugger、Sentinel 配置注入/RCE、ACL 撤销后 MULTI/EXEC 以 default 执行等）；无配置 breaking；8.12 写出的 AOF 可能不被 8.10 读，回滚用快照。 |
| infra | mongo | `infra/docker-compose.yml:54` | `8.0.29` → `9.0.9` | 高 | 升级前 FCV 必须为 `8.0`；停 mongod→换 9.0 启动→按需 `setFeatureCompatibilityVersion:"9.0", confirm:true`；兼容变化（`$group` 空字段名、text 查询 `*Preview` 类型移除、2dsphere 错误码 510/511、`$queryStats` keyHash、change stream readPreference 等）；匹配驱动；exporter 0.56.0 / mongo-express 1.0.2 对 9.0 兼容性未核实；单版本降级 9.0→8.0（FCV 降回需无 9.0 特性），否则还原快照。 |
| infra | rabbitmq | `infra/docker-compose.yml:76` | `4.3.5-management` → `4.4.2-management` | 中高 | 4.4 不再解析 `x-amqp-1.0-*`/`x-basic-*` 注解；OIDC discovery 更严格（未用）；Management API `/api/auth/hash_password/{pwd}` 改 POST；最低 Erlang 27（官方镜像内置，启动验证）；升级前 `rabbitmqctl export_definitions` 并备份 data 卷；升级前 `list_feature_flags`/必要时 `enable_feature_flag all`，4.4 启动后 `enable_feature_flag all`（开启不可逆）。升级后验证队列/交换机、MQTT、LDAP 登录、UI。 |
| infra | kafka | `infra/docker-compose.yml:94` | `4.3.1` → `4.4.0` | 中高 | KRaft 单节点；停 broker→换镜像→验证→`kafka-features.sh --bootstrap-server localhost:9092 upgrade --release-version 4.4`；**4.4 metadata 变更（IBP_4_4_IV2）不支持降级**，回滚恢复 data 快照；不要用 4.4 `kafka-storage.sh` 重新 format；`kafka-broker-api-versions.sh` 弃用——healthcheck 需验证/改 `kafka-cluster.sh api-versions`；`broker.id`→`node.id`（已用）。 |
| observability | prometheus | `observability/docker-compose.yml:20` | `v3.14.0` → `v3.17.0` | 低中 | 3.15 `--log.level` 弃用，3.16 remote write/TLS 默认变化（未用 remote write），3.17 PromQL `info()` 空选择器、relabel 校验；用 `promtool check config` 校验 `observability/prometheus/conf`；备份 data 卷；验证 targets/rules/alerts。 |
| observability | grafana | `observability/docker-compose.yml:40` | `13.2.1` → `13.4.1` | 中 | 13.3 `marketplace`→`plugins_marketplace`（未配置）、大量 CVE 修复；13.4 `alertId` 查询参数移除（仓内未见使用）；13.4.1 多个 CVE；启动自动 DB 迁移不可逆，备份 `grafana/data` 快照；验证 datasource/dashboard/Keycloak OIDC。 |
| observability | node-exporter | `observability/docker-compose.yml:62` | `v1.9.1` → `v1.13.1` | 低 | 1.10 默认排除 `erofs`、mdadm/tcpstat 变化；1.11 distroless 镜像（无 shell）；1.13 `node_cpu_frequency_hertz` 行为变更、nvme metric 弃用；验证 `/metrics` 与现有看板/规则。 |
| observability | cadvisor | `observability/docker-compose.yml:86` | `gcr.io/cadvisor/cadvisor:v0.49.1` → `ghcr.io/google/cadvisor:v0.62.0` | 低中 | **仓库必须从 gcr.io 切到 ghcr.io**（gcr 无 0.62.0）；privileged 与挂载不变；0.50–0.61 中间 breaking 未核实；验证 container/fs 指标。 |
| observability | mysqld-exporter | `observability/docker-compose.yml:110` | `v0.17.2` → `v0.21.0` | 低中 | **BREAKING**：部分 `mysql_global_status_*`/`mysql_slave_status_*` 指标类型 Untyped→Counter/Gauge，检查面板与规则；`my.cnf` 密码 `$` 写 `$$`；密码明文问题见范围二；验证 `/metrics`。 |
| observability | redis_exporter | `observability/docker-compose.yml:128` | `v1.67.0` → `v1.100.0` | 低 | 安全/修复类，无 breaking；验证 `/metrics`。 |
| observability | mongodb-exporter | `observability/docker-compose.yml:146` | `0.43.0` → `0.56.0` | 中 | 0.56 默认全局连接池、MongoDB 8.3+ 字段冲突改 `metric_field`、修复 CVE-2026-116591；当前硬编码 `root:root` 与 MongoDB 9.0 兼容性未核实；与 Mongo 9.0 一起回归。 |
| observability | blackbox-exporter | `observability/docker-compose.yml:164` | `v0.27.0` → `v0.30.0` | 低 | 无 breaking，安全修复；触发全部 probe 验证。 |
| observability | filebeat | `observability/docker-compose.yml:184` | `9.5.2` → `9.6.0`（若与 ES 9.5.9 不兼容则回退 `9.5.9`） | 中 | 9.6.0 release notes 未核实；sebp/elk 最高 9.5.9。**决定（本设计 call）**：按 owner“最新”目标先试 9.6.0，用现有 healthcheck `filebeat test output --strict.perms=false` 实测连接 elk:9200，失败则固定在 9.5.9 并记录原因。 |
| observability | elk | `observability/docker-compose.yml:215` | `sebp/elk:9.5.2` → `9.5.9` | 中 | 第三方打包，9.5 patch 预期无配置变更（changelog 未核实）；单节点需整服务停起；ES 数据格式升级后不可降级，必须备份 `elk/data` 快照；验证 ES/Kibana/filebeat 写入。 |
| security | openldap | `security/docker-compose.yml:21` | `osixia/openldap:1.5.0` → `2.6.15` | **高** | **v2 破坏性重写、不自动迁移**：默认端口变 `ldap://:3890 ldaps://:6360`（需显式设 `ldap://:389 ldaps://:636` 或改消费方）；`OPENLDAP_CONF_DIR=/etc/openldap/slapd.d`、`OPENLDAP_DATA_DIR=/var/lib/openldap/openldap-data`（卷目标要改）；环境变量改 `OPENLDAP_BOOTSTRAP_*`（`OPENLDAP_BOOTSTRAP_ORGANIZATION/SUFFIX`、`OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED` 哈希、`OPENLDAP_BOOTSTRAP_CONFIG_ROOT_PASSWORD_HASHED`，旧 `LDAP_ORGANISATION/DOMAIN/ADMIN_PASSWORD` 不在新表）；自定义 LDIF 路径 `/container/services/openldap-bootstrap/assets/ldif/data/custom`（支持 `.ldif`/`.ldif.template` 的 `${VAR}`），移除 `LDAP_SEED_INTERNAL_LDIF_PATH`/`LDAP_REMOVE_CONFIG_AFTER_SETUP`；`admin-entry.ldif:22` 口令改哈希；healthcheck 的 `ldapsearch` 在 v2 内是否可用未核实，需实测/改探针。**不要复用 v1 数据目录**：v1 导出 `ldapsearch` LDIF 留档，v1 data/config 卷备份改名，用新空卷启动 v2 + bootstrap + custom LDIF + `ldapadd` 导入非 base 条目（或经 PLA/Keycloak 重建），逐项验收 ldapsearch、phpLDAPadmin、Keycloak LDAP federation、RabbitMQ LDAP 登录。 |
| security | php-ldap-admin | `security/docker-compose.yml:54` | `2.3.11` → `2.3.13` | 低 | 安全修复 RCE（GHSA-cqfp-2g4m-5hm9）；无 DB 迁移；`APP_KEY` 保持稳定；验证与 OpenLDAP v2 的 bind/登录/增删改。 |
| security | keycloak | `security/docker-compose.yml:76` | `26.7.3` → `26.8.4` | 中高 | 26.8.0 breaking：Admin REST 仅 `view-clients` 不再返回 client secret；OIDC RP-initiated logout 默认忽略 `initiating_idp`；X.509 需 CA Subject DN；26.8.1 SMTP StartTLS 强制；26.8.2 mapper 管理限 realm admin；26.8.4 loopback redirect 仅字面 IP；其他 26.8.0 breaking 需对照 realm 配置复核；启动 Liquibase 自动迁移不可逆——先备份 MySQL `keycloak` 库 + `kcadm` 导出 realm；验证 OIDC 三客户端（grafana/gitlab/portainer）、LDAP federation、admin 登录、`/health/ready`（迁移变慢时评估 start_period）。 |
| platform | nacos | `platform/docker-compose.yml:26` | `v3.2.4` → `v3.3.1` | 中高 | 3.3.0 `nacos.core.auth.enabled` 缺失默认 true（当前显式 `NACOS_AUTH_ENABLE=true` 不变）；旧 Pipeline/Console MCP API 默认 410（未用）；3.3.1 要求 Java 17（镜像自带确认）；Raft 指标改名（`nacos_raft_leader`/`nacos_raft_term`），检查看板/规则；`MYSQL_SERVICE_*` 兼容性与 MySQL schema DDL 差异未核实，需与 3.3.1 发布包对比；先备份 MySQL `nacos_devtest`；验证 readiness、登录、配置读写、服务注册。 |
| platform | xxl-job-admin | `platform/docker-compose.yml:44` | `3.4.2` → `3.5.0` | **高** | **AccessToken 改为执行器维度隔离**：需执行官方 DB 升级 SQL（`xxl_job_group` 加 `access_token`、`i_app_name` 唯一键、`title`→`name`、`xxl_job_info.job_desc`→`name`、`xxl_job_log` 加 `i_alarm_status` 索引并分批回填）；**替换 `infra/mysql/docker-entrypoint-initdb.d/tables_xxl_job.sql` 为 3.5.0 schema，否则新装启动报错**；`platform/xxl-job-admin/application.properties:52` 全局 `xxl.job.accessToken` 废弃、移除；`platform/docker-compose.yml:48` 的 `XXL_JOB_ACCESS_TOKEN` 废弃；执行器（仓库内如有）同步升级并配置新 token；验证 mapper 路径/启动日志/调度。 |
| platform | nexus3 | `platform/docker-compose.yml:60` | `3.96.0` → `3.99.2` | 中高 | 3.99 Java 25（镜像自带）、自动启用 SHA-256 加密并迁移 secrets（不可逆）；备份 `nexus3/data` 卷（含 DB/blob/密钥）；验证 `/service/rest/v1/status`、仓库/代理/凭证/Admin、加密迁移完成日志。 |
| platform | portainer | `platform/docker-compose.yml:77` | `2.45.0` → `2.45.6` | 低 | 安全修复与 bugfix；备份 `portainer/data`；验证登录/端点/stack。 |
| platform | adminer | `platform/docker-compose.yml:91` | `6.0.1` → `6.3.2` | 低 | Docker Hub 最新为 6.3.2（GitHub v6.3.4 尚未发布镜像，注明）；6.1/6.2 breaking 未核实；无状态，验证登录/查询。 |
| platform | mongo-express | `platform/docker-compose.yml:103` | `1.0.2`（不升级） | 中 | 已是 Hub 最新稳定（1.1.0 仅 RC）；官方镜像 DEPRECATED；需处理弱口令与 Mongo 9.0 兼容回归。 |
| platform | gitlab | `platform/docker-compose.yml:122` | `19.6.1-ce.0` → `19.7.0-ce.0` | 中高 | 必需停靠点 19.2/19.5/19.8/19.11，当前 19.6.1→19.7.0 可直达；启动自动 DB 迁移不可逆；`gitlab.rb` 单文件 bind mount 需 `up -d --force-recreate gitlab`；升级前 `gitlab-backup create` 并复制出卷外 + 备份 config 目录（含 `gitlab-secrets.json`）；验证 `/-/readiness`、版本、迁移日志、runner 在线。 |
| platform | gitlab-runner | `platform/docker-compose.yml:148` | `v19.6.0` → `v19.7.0` | 低 | 安全修复（job input expressions 8MiB、service containers `allowed_users`、cache 路径）；备份 `gitlab-runner/config`；验证 runner online 并跑测试 job。 |
| apps | moontv | `apps/docker-compose.yml:20` | `v100.1.3`（不升级） | 低 | 已是 ghcr/GitHub 最新；口令变更时需同时重建 redis 与 moontv。 |
| apps | iptv | `apps/docker-compose.yml:38` | `4.15.0` → `5.30.0` | 低中 | v5.0 因广播功能跳版本，非不兼容改动；4.15→4.84 中间变更未核实；备份 `iptv/data`、`iptv/migu`；验证 web 1905 与订阅输出。 |
| portal | nginx | `portal/docker-compose.yml:22` | `1.30.4` → `1.30.9` | 低 | 选 stable 1.30.9（1.31.x 为 mainline，不选）；修复多项 CVE；配置在 git 只读挂载；升级后 `docker exec nginx nginx -t`、验证门户/子域/15 条 stream（含 OpenLDAP 389/636）；顺带修正 `portal/conf/nginx.conf:46` 注释“17 条转发”→“15 条”。 |

### 5.3 升级实施顺序建议（给 builder）

1. 范围二（凭据单一来源 + 告警）与低风险无状态升级可以并行，但凭据改动需在所有组件升级后再统一做一次“存量数据卷密码同步/重建”验收。
2. 先无状态/低风险：nginx 可在最后 PORTAL 批；先升 observability 各 exporter/cadvisor/node-exporter、platform portainer/adminer/gitlab-runner/php-ldap-admin、apps iptv/moontv。
3. 再中/高风险有状态：infra（redis → rabbitmq → kafka → mongo → mysql）、observability（prometheus → grafana → elk/filebeat）、security（openldap v2 + phpldapadmin + keycloak）、platform（nacos → xxl-job → nexus3 → gitlab）、portal nginx。
4. 每一步（或每小批）执行 `ci/validate.sh` + 对应 smoke/数据验收；失败立即按条目回滚。
5. 高风险项（mysql 26.10、mongo 9.0、openldap 2.6、xxl-job 3.5、nexus 3.99、gitlab 19.7、keycloak 26.8、elk 9.5.9、nacos 3.3）若能在临时卷/临时环境演练，先演练备份/迁移/回滚再动真实数据卷。

### 5.4 备份与回滚约定

- 通用：`bash backup.sh --profile sit`（保留 7 份）；升级前对每个有状态组件停服务后 tar 对应 `${DOCKER_VOLUME}/<组件>/data` 快照（mysql/data、redis/data、mongo/data、rabbitmq/data、kafka/data、prometheus/data、grafana/data、elk/data、nexus3/data、portainer/data、gitlab/config+backup、gitlab-runner/config、openldap/data+config（v1）、phpldapadmin、iptv/data+migu）。
- 额外导出：rabbitmq `export_definitions`、mongo FCV 检查、LDAP v1 `ldapsearch` LDIF、Keycloak realm export、xxl_job 当前 `xxl_job_group` 表、GitLab backup archive。
- 所有未核实项（见 5.5）在实施时先做实测；升级脚本/过程文档写入 `docs/runbooks/`（实施时决定是否单独成文）。

### 5.5 未核实清单（实施时必须实测/记录）

MySQL 26.10 的 LTS/Innovation 标签归属、JDBC 驱动兼容性；MongoDB 9.0 与 mongodb_exporter 0.56.0/mongo-express 1.0.2；RabbitMQ 4.4.2 内置 Erlang 版本；Kafka 4.4.0 旧 healthcheck 脚本可用性；node-exporter 1.13.1 全部 `--path.*` flag；cadvisor 0.50–0.61 中间 breaking；filebeat 9.6.0 与 ES 9.5.9 兼容矩阵；sebp/elk 9.5.9 changelog；Nacos 3.3.1 schema DDL 差异与 `MYSQL_SERVICE_*` 兼容；xxl-job 3.5.0 其余 `application.properties` 属性/mapper 路径与外部执行器；Nexus 3.96→3.99 直跳路径；GitLab 19.7 release notes 细项；Adminer 6.1/6.2 breaking；iptv 4.15→4.84 中间变更；OpenLDAP v2 healthcheck `ldapsearch` PATH、旧 env 兼容性、seed LDIF 实际导入与消费方联调；Keycloak 26.8.0 其余 breaking 对照 realm 配置；所有回滚流程演练。

## 6. 范围二：安全债清理

owner 选定的安全债范围（本设计 call，owner 未反对）：
1. 凭据单一来源与轮换一致性修复；
2. sit 默认弱口令与 `PORT_BIND_IP=0.0.0.0` 的 preflight 告警；
3. 相关文档漂移修正（见 6.3）；
4. 不做：TLS；digest 锁定（6.4 后置）；不打破 local 默认可启动。

### 6.1 凭据单一来源

**原则**：真实凭据只存在于 gitignored 的 `.env.local` / `.env.sit`（并由 `.env.local.example` / `.env.sit.example` 以占位值列出）；tracked 文件不再保留明文口令；容器通过 compose `environment: ${VAR:?}` 注入（覆盖 env_file）或由启动时从 profile 渲染到 `${DOCKER_VOLUME}` 下的生成文件（生成物 gitignore）。**口令值保留现有值不轮换**：实施时把当前默认值写入目标机器的 `.env.sit` / `.env.local`（不入 git），`.example` 只写占位值；对需要首次初始化的新库/新卷，初始化脚本从 profile 读取同样的值，保证与本机现有环境一致。全部 tracked 明文凭据都在收口范围内（见下方新增条目）。

**建议新增/迁移的 profile 键**（加入 `common/preflight.sh:41` 的 `PROFILE_REQUIRED_KEYS`，并同步两个 example）：`MYSQL_ROOT_PASSWORD`、`MYSQL_XXL_PASSWORD`、`MYSQL_NACOS_PASSWORD`、`MYSQL_KEYCLOAK_PASSWORD`、`MYSQL_EXPORTER_PASSWORD`、`MONGO_ROOT_USERNAME`、`MONGO_ROOT_PASSWORD`、`MONGO_EXPRESS_USERNAME`、`MONGO_EXPRESS_PASSWORD`、`RABBITMQ_DEFAULT_USER`、`RABBITMQ_DEFAULT_PASS`、`LDAP_ADMIN_PASSWORD`、`NACOS_SERVICE_PASSWORD`、`NACOS_AUTH_TOKEN`、`NACOS_AUTH_IDENTITY_KEY`、`NACOS_AUTH_IDENTITY_VALUE`；保留已有 `REDIS_PASSWORD`、`GRAFANA_ADMIN_PASSWORD`、`KEYCLOAK_ADMIN_PASSWORD`；`XXL_JOB_ACCESS_TOKEN` 随 3.5 退役。

**逐处改法**
- **mongodb-exporter**（`observability/docker-compose.yml:150`）：`MONGODB_URI: "mongodb://${MONGO_ROOT_USERNAME:?...}:${MONGO_ROOT_PASSWORD:?...}@mongo:27017"`（口令避免 URL 保留字符；更推荐专用只读用户 `clusterMonitor`/`readAnyDatabase` 走 `${MONGO_EXPORTER_USERNAME}/${MONGO_EXPORTER_PASSWORD}`，由 builder 评估）。同步 mongo：`infra/docker-compose.yml:63-64` 改用 `${MONGO_ROOT_USERNAME/PASSWORD}` 注入，删除 `infra/env/mongo.env:2-3` 明文；存量卷需 `changeUserPassword`/`updateUser` 同步新密码（`backup.sh:92` 已从容器 env 读，跟随生效）。
- **mongo-express**（`platform/env/mongo-express.env:2-7` 清 4 项明文；`platform/docker-compose.yml:106-107` 增加 `environment:` 注入 `ME_CONFIG_BASICAUTH_USERNAME/PASSWORD`、`ME_CONFIG_MONGODB_ADMINUSERNAME/PASSWORD`）：healthcheck 的 `$$ME_CONFIG_*` 在容器内展开仍可用；无持久卷，重建生效。
- **RabbitMQ LDAP 与 LDAP 口令链**（`infra/rabbitmq/conf.d/10-ldap.conf:13-14`、`security/env/openldap.env:4`、`phpldapadmin.env:10`、`admin-entry.ldif:22`、`glseven-realm.json:205`、README:206/220）统一到 `LDAP_ADMIN_PASSWORD`：
  - openldap（v2 后）用 `OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED`（由 `slappasswd -s "$LDAP_ADMIN_PASSWORD"` 生成哈希，放 profile 或启动时计算）；phpLDAPadmin compose `environment: LDAP_PASSWORD: ${LDAP_ADMIN_PASSWORD:?}` 覆盖 env_file，删明文；
  - RabbitMQ classic config 不支持 env 插值且是 bind mount：改为模板 `infra/rabbitmq/conf.d/10-ldap.conf.tmpl`，由 startup/preflight 读取 profile 渲染到 `${DOCKER_VOLUME}/rabbitmq/conf.d/10-ldap.conf`（生成物 gitignore），compose 改挂该目录；或者保留 tracked 配置但加一致性测试（builder 可在实现时按改动面择一，推荐模板渲染）；
  - Keycloak realm JSON 不支持插值：首次导入前模板渲染，或用 Admin API 更新已有 federation 的 `bindCredential`（builder 择一，需保证已存在 realm 不依赖重新导入）；至少加一致性测试 + 轮换清单；
  - 建议评估为 RabbitMQ/Keycloak 单独建 LDAP 查询账号，避免共享 rootDN（builder 可作后续建议，不强求本次）。
- **MySQL DB 用户口令**（`infra/mysql/docker-entrypoint-initdb.d/init.sql:4,10,16,20`）：改为 `10-create-users.sh` 读取容器环境变量 `MYSQL_ROOT_PASSWORD`、`MYSQL_XXL_PASSWORD`、`MYSQL_NACOS_PASSWORD`、`MYSQL_KEYCLOAK_PASSWORD`、`MYSQL_EXPORTER_PASSWORD` 执行建库/建用户/授权；`infra/docker-compose.yml:23-24` 注入这些变量，删除 `infra/env/mysql.env:2` 明文；脚本只在空卷执行，存量库需 `ALTER USER ... IDENTIFIED BY '<new>'`。对应消费方：`platform/xxl-job-admin/application.properties:34-35` 改 `${XXL_DB_PASSWORD}` 并由 `platform/docker-compose.yml:47-48` 注入；`platform/env/nacos.env:10` 的 `MYSQL_SERVICE_PASSWORD` 由 compose environment 注入 `${MYSQL_NACOS_PASSWORD}`；`security/env/keycloak.env:5` 由 compose 注入 `${MYSQL_KEYCLOAK_PASSWORD}`；`observability/mysqld-exporter/conf/my.cnf:3` 删明文，改用 `MYSQLD_EXPORTER_PASSWORD` 环境变量（0.21.0 支持情况实测，否则模板渲染且 `$`→`$$`）。
- **RabbitMQ 默认用户**（`infra/env/rabbitmq.env:2-3` admin/admin）：compose environment 注入 profile `RABBITMQ_DEFAULT_USER/PASS`；存量卷需 `rabbitmqctl change_password`。
- **Nacos**（`platform/env/nacos.env:10,13,19`）：`MYSQL_SERVICE_PASSWORD`、`NACOS_AUTH_IDENTITY_VALUE`、`NACOS_AUTH_TOKEN` 迁入 profile 并由 compose 注入（token base64 解码后 ≥32 字节）；`phpldapadmin.env:14` 的 `APP_KEY` 迁入 profile（值保留）。
- **Keycloak client secrets**（`security/keycloak/import/glseven-realm.json:16,32,48`）：值保留，迁出 tracked JSON——realm JSON 改模板并由启动时从 profile 渲染到 `${DOCKER_VOLUME}/keycloak/import/glseven-realm.json`（gitignore 生成物），compose 改挂生成文件；或经 Admin API 下发（因“直接重建”可按模板渲染走首次导入）。同一组 secret 同步：Grafana `observability/grafana/conf/config/grafana.ini:27` 的 client_secret 改由模板渲染生成到 `${DOCKER_VOLUME}/grafana/conf/grafana.ini`（或 profile 注入）、`platform/env/gitlab.env:2` 的 OIDC secret 改由 compose `environment:` 注入 `${...:?}`、Portainer 的 OIDC client（UI 手工配置，重建后需用 profile 值重新配置，写入操作手册）。
- **MoonTV 管理员凭据**（`apps/env/moontv.env:2-3`）：迁入 profile，由 `apps/docker-compose.yml` 的 `environment:` 注入。
- **`skills/glseven-env`**：同步改读取约定（从 profile/生成文件读取，而非 tracked `*/env/*.env` 明文），并同步对应测试/文档。
- **compose 中的 `${VAR:-弱默认}` fallback**：本次保留 fallback 以兼容旧环境（既有 2026-11-22 spec 决定），由 preflight 告警覆盖；若改为 `:?required` 需同步 spec/测试/example。`infra/docker-compose.yml:50` 的 `redis-cli -a` 改 `REDISCLI_AUTH` 注入，避免口令出现在 argv/进程列表。

### 6.2 preflight 告警

落点：`common/preflight.sh` 的 `ensure_profile_file()`（82-101 行）末尾新增 `warn_insecure_profile()`（保持现有 8 步编号与文案稳定；若新增步骤需同步 `CLAUDE.md`/README 步骤数）。只读 `grep` 解析 `PROFILE_FILE` 的 `^[[:space:]]*(export[[:space:]]+)?KEY=`，**不 source 文件、不打印值**。
检查：
1. `PORT_BIND_IP` 为 `0.0.0.0` 或 `::` → WARN：portal 将向所有网卡发布 24 个宿主端口，建议宿主防火墙限制或改 `127.0.0.1`；
2. 弱默认值（`REDIS_PASSWORD=glseven_redis_2024`、`GRAFANA_ADMIN_PASSWORD=admin`、`KEYCLOAK_ADMIN_PASSWORD=glseven_keycloak_2026`、`XXL_JOB_ACCESS_TOKEN=default_token`、以及新增 `MYSQL_ROOT_PASSWORD=root`、`MONGO_ROOT_PASSWORD=root`、`MONGO_EXPRESS_PASSWORD=admin`、`LDAP_ADMIN_PASSWORD=admin`、`RABBITMQ_DEFAULT_PASS=admin` 等）→ 逐 key 输出 WARN（仅 key 名）；
3. 过渡期扫描仍含明文默认值的 tracked 文件（初始清单含 `infra/env/mongo.env`、`infra/env/mysql.env`、`infra/env/rabbitmq.env`、`security/env/openldap.env`、`security/env/phpldapadmin.env`、`security/env/keycloak.env`、`platform/env/nacos.env`、`platform/env/mongo-express.env`、`observability/mysqld-exporter/conf/my.cnf`、`infra/rabbitmq/conf.d/10-ldap.conf`、`security/keycloak/import/glseven-realm.json`、`security/openldap/bootstrap/admin-entry.ldif`、`observability/grafana/conf/config/grafana.ini`、`platform/env/gitlab.env`、`apps/env/moontv.env` 等全部 tracked 明文凭据）→ WARN 列出文件；本范围完成后应不再命中明文口令；
4. 默认只 WARN 不 exit（保持 local 可启动）；提供 `SECURITY_STRICT=1` 或 `startup.sh --strict-security` 才 fail-closed。
测试：`ci/scripts/test-profile.sh` / `test-exposure-config.sh` 增加临时 profile 断言（强口令+127.0.0.1 无告警；`0.0.0.0`+弱默认有预期 WARN；Bash 3.2 兼容）。

### 6.3 文档与配置漂移修正（本轮相关项）

- `README.md:213-221` 轮换清单：补全/修正 LDAP bind（profile `LDAP_ADMIN_PASSWORD` + 渲染文件/生成文件位置）、修正第 221 行 Keycloak bootstrap 实际来自 profile `KEYCLOAK_ADMIN_PASSWORD`（经 `security/docker-compose.yml:83` 注入，仅空库首次生效）；增补 MySQL root/各 DB 用户、Mongo root、Mongo Express、RabbitMQ 默认用户、Nacos token/password、XXL-JOB 3.5 执行器 token、Grafana admin、Keycloak client secrets；`README.md:351` OpenLDAP “无稳定新版”说明更新。
- `security/keycloak/README.md:27,32` 去掉硬编码口令，改 `--password "$KEYCLOAK_ADMIN_PASSWORD"` 并注明 profile。
- `portal/conf/nginx.conf:46` 注释 17 条→15 条。
- `.omc/skills/glseven-docker-ops/SKILL.md:82` APISIX 残留（顺带清理，低成本）。
- `.github/workflows` 去留：维持现状，不在本次范围（spec 待定）。

### 6.4 后续（不在本次实施）

- digest 锁定（`@sha256` manifest index digest）+ CI 强制 + Renovate/Dependabot：待本次 tag 升级稳定后单独提交，避免大 diff 混在一起。
- 备份覆盖扩展（LDAP/Redis/配置）、告警规则补齐、CI 机械校验补强。

## 7. 测试与验收

- `bash -n` 全部 `.sh`、`ci/scripts/test-*.sh`、六域 `docker compose --env-file .env.local -f <域>/docker-compose.yml config -q`、`bash common/check-consistency.sh --strict`、`git diff --check`（统一经 `ci/validate.sh`）。
- 新增/更新测试：凭据注入断言（compose config 渲染后无 tracked 明文、`environment:` 注入正确、必填 `:?` 生效）、preflight 弱口令/0.0.0.0 告警测试、`10-ldap.conf` 渲染一致性测试、xxl-job 3.5 schema 校验、文档计数测试（如 `test-doc-consistency` 覆盖 stream 15 条）。
- 运行验收：在可运行的 local/sit 环境启动全部容器，健康检查全 green；门户导航、15 条 stream、各子域、Keycloak OIDC 三客户端、LDAP 登录（phpLDAPadmin/Keycloak/RabbitMQ）、Grafana/Prometheus 目标、Kibana/ES、Nacos、XXL-JOB、Nexus、GitLab + runner、Adminer、Mongo Express、Moontv、IPTV。
- 高风险组件数据级验收按 5.2 条目逐项执行并记录结果。

## 8. 我的判断（call）与留给 builder 的决定

**我（设计者）已做的 call**
- filebeat 目标先 9.6.0，healthcheck 实测不兼容则回退 9.5.9 并记录。
- nginx 选 stable 1.30.9（不选 mainline 1.31.x）。
- 因“直接重建”：OpenLDAP v2 全新 bootstrap、不走 LDIF 迁移；Keycloak realm JSON 走启动时模板渲染后首次导入；Nexus/GitLab/MySQL/Mongo 等全新数据卷初始化，不做存量迁移。
- 升级在 `192.168.31.100` 的维护窗口内手动执行；为避免 CI 在升级中途自动 `deploy-sit`（推送 `develop` 会触发），实施期间暂停/改为手动触发自动部署，或在非 `develop` 分支验证后再合并；升级完成后恢复。
- 备份后无需轮换口令（保留现有值），`.example` 只放占位值。
- 凭据全面收口：所有 tracked 明文凭据（含 OIDC client secrets、grafana.ini、gitlab.env、moontv.env、APP_KEY）迁入 profile/生成文件，`skills/glseven-env` 读取约定同步更新；现有默认 fallback 保留 + preflight 告警。
- CI 的 `deploy:sit:rollback` 不可撤销不可逆数据迁移，本次回滚以“升级前快照 + 旧镜像 tag + 旧配置”人工执行为准。

**留给 builder 的决定**
- 凭据注入的具体实现细节（模板渲染 vs `environment:` 显式注入的逐文件取舍、生成文件放置路径与 gitignore 条目、Profile 键命名是否调整、渲染由 `startup.sh` 还是 `preflight` 执行）。
- mongodb-exporter 是复用 root 还是新建只读监控用户（若新建需在全新 init 脚本里一并创建）。
- RabbitMQ healthcheck/探针适配、OpenLDAP v2 healthcheck 命令改写、Kafka healthcheck 脚本适配等具体改法。
- 实施顺序细节、是否新增 `docs/runbooks/` 升级手册、`192.168.31.100` 上的具体清理/执行命令。
- 未核实兼容项（Nacos 3.3.1 schema、MySQL 26.10 驱动、filebeat 9.6 等）的验证脚本与判定标准。

## 9. 待 owner 确认

设计文档修订版（已纳入你的 6 条回答）请审批；批准后即进入实施计划。如对 8 节“我的判断”有任何一条有异议，直接说即可。
