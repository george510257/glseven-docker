# glseven-docker

面向开发环境的微服务基础设施 Docker Compose 编排：6 个职能域、32 个容器（nginx 门户 + 31 个后端服务），统一运行在外部网络 `glseven`（172.18.0.0/16），一键起停、固定 IP、数据落盘宿主目录。

## 快速开始

前置：Docker Compose v2+（compose 文件使用顶层 `name:` 字段）。

```shell
# 1. 选择配置档案（local = 本机；sit = 家里测试服务器）
cp .env.local.example .env.local
# sit：cp .env.sit.example .env.sit，并按机器修改 DOCKER_VOLUME / KAFKA_EXTERNAL_HOST

# 2. 域名：*.glseven.local 由通配 DNS 指向测试服务器（31.100），常规使用无需 /etc/hosts；
#    以下 hosts 行含 23 个主机名（服务二级域名 = 容器名，门户为 portal，零别名），作为离线/本地 profile 兜底，可选执行。
echo '127.0.0.1 portal.glseven.local gitlab.glseven.local mysql.glseven.local postgres.glseven.local redis.glseven.local mongo.glseven.local mongo-express.glseven.local adminer.glseven.local rabbitmq.glseven.local kafka.glseven.local prometheus.glseven.local grafana.glseven.local elk.glseven.local openldap.glseven.local php-ldap-admin.glseven.local keycloak.glseven.local nacos.glseven.local xxl-job-admin.glseven.local nexus3.glseven.local portainer.glseven.local moontv.glseven.local openmaic.glseven.local iptv.glseven.local' | sudo tee -a /etc/hosts

# 3. 启动：--profile 选择档案；首次必须显式指定，之后可省略（沿用 .glseven-profile）
bash startup.sh --profile local
# sit：bash startup.sh --profile sit

# 4. 全部入口聚合在导航页（nginx 为唯一持有宿主端口的容器）
open http://portal.glseven.local:8080

# 停止：沿用上次档案；也可显式 bash shutdown.sh --profile sit
bash shutdown.sh
```

两套档案都已被 gitignore，只提交模板。切换档案只需改 `--profile`；启动横幅会打印实际档案与数据目录。直接运行 `docker compose` 时必须带 `--env-file .env.local`（或 `.env.sit`），否则会因缺少 `DOCKER_VOLUME` 明确报错。本机专属的 portal vhost 放 `portal/conf/conf.d/*.local.conf`（已 gitignore，不参与一致性校验），athena 即此类。

存量环境升级时，需在 `/etc/hosts` 追加 `127.0.0.1 portal.glseven.local`。根域条目可以保留，`glseven.local:8080` 会自动 301 到新入口。

数据目录优先级为：显式数据目录参数 > 已导出的 `DOCKER_VOLUME` > 当前档案的 `DOCKER_VOLUME` > 平台默认值。平台默认值在 Linux 为 `/docker/glseven`，在 macOS 为 `$HOME/docker/glseven`（macOS 根卷只读，不能使用 `/docker`）。也可显式指定：`bash startup.sh --profile local /data/glseven`。Linux 上需 root/sudo 执行（脚本按 DIR_SPECS 将数据目录 chown 到容器运行 uid）；macOS Docker Desktop 无此要求。

修改当前档案的 `REDIS_PASSWORD` 后需同时重建 redis 与 moontv：重新执行 `bash startup.sh`（沿用上次档案）即可。

## 六域结构与启动时序

| 域（包） | 服务（容器内固定 IP 末位） | IP 段 | 启动批次 |
|---|---|---|---|
| infra | mysql .1、redis .2、mongo .3、rabbitmq .4、kafka .5、postgres .6、minio .7 | 172.18.1.x | BASE |
| observability | prometheus .1、grafana .2、elk .3、filebeat .4、node-exporter .5、cadvisor .6、mysqld-exporter .7、redis-exporter .8、mongodb-exporter .9、blackbox-exporter .10 | 172.18.2.x | BASE |
| security | openldap .1、php-ldap-admin .2、keycloak .3 | 172.18.3.x | DEFERRED |
| platform | nacos .1、xxl-job-admin .2、nexus3 .3、portainer .4、adminer .5、mongo-express .6、gitlab .7、gitlab-runner .8（后两个仅 sit） | 172.18.4.x | DEFERRED |
| apps | moontv .1、iptv .2、openmaic .3 | 172.18.5.x | DEFERRED |
| portal | nginx .1 | 172.18.6.x | PORTAL |

每个域一个目录：compose 为 `<域>/docker-compose.yml`，该域服务 env 在 `<域>/env/`，配置目录与 compose 同包。

批次时序（`common/compose-list.sh` 是唯一数据源，startup.sh / shutdown.sh 消费）：

- **BASE**：先起数据、消息与监控底座。
- **MySQL 健康闸门**：startup.sh 等待 mysql healthcheck 通过（超时 120s）。
- **DEFERRED**：keycloak / nacos / xxl-job-admin 依赖 MySQL 完成初始化。
- **PORTAL**：最后启动导航门户（保证导航目标先就绪）。
- 跨 compose project 的依赖不写 `depends_on`（Docker 不支持跨文件引用），由批次时序 + `restart: always` 兜底。

> **命令迁移**：旧命令 `docker compose -f docker-compose-<域>.yml ...` 已改为 `docker compose --env-file .env.local -f <域>/docker-compose.yml ...`；`--env-file` 必须带，否则档案文件中的 `REDIS_PASSWORD` 不会被读取。

## 技能包（供其他项目使用）

`skills/` 下是给使用方项目的 Claude Code 技能包：`glseven-env`（连接测试环境的数据库与中间件）和 `glseven-deploy`（把项目容器化并部署到 sit）。技能与环境配置同仓维护，使用方在自己的仓库根目录建符号链接即可：

```bash
ln -s /path/to/glseven-docker/skills .claude/skills
```

若目标项目已有 `.claude/skills`，改为分别软链 `glseven-env`、`glseven-deploy` 两个目录。

首个使用方是 athena。技能只提供做法与模板，不把使用方服务纳入本编排（见 `docs/superpowers/specs/2026-11-28-test-env-skill-package-design.md`）。

## 服务访问入口

**nginx（portal）是唯一持有宿主端口的容器**（27 个端口：8080 共享入口（门户 + GitLab + 5 个原生服务）+ 8 个原生 http 监听 + 18 条 stream），其余 31 个服务零宿主端口；门户端口按档案绑定：local 默认只监听 `127.0.0.1`，sit 默认监听 `0.0.0.0`，由 `PORT_BIND_IP` 覆盖。门户二级域名固定为 `portal.glseven.local`（容器名仍为 `nginx`），其余服务二级域名 = 容器名，URL 端口 = 容器原生端口（门户与 GitLab 因 fnOS 占用 80 改用 8080），需先完成 /etc/hosts 初始化。IP 直连共享端口（3000/8080/8081）由 default_server 统一 302 到门户；根域 `glseven.local:8080` 仅作兼容跳转。

| 服务 | 入口 | 说明 |
|---|---|---|
| 导航门户 | http://portal.glseven.local:8080 | 全部入口聚合（nginx 静态页） |
| Adminer | http://adminer.glseven.local:8080 | MySQL 管理 |
| PostgreSQL | postgres.glseven.local:5433 | 共享 PostgreSQL（openmaic 库由 initdb 脚本创建；宿主经 nginx stream 直连，宿主端口 5433 避开 NAS 自带 postgresql） |
| mongo-express | http://mongo-express.glseven.local:8081 | MongoDB 管理（登录凭据为 profile 的 `MONGO_EXPRESS_USERNAME` / `MONGO_EXPRESS_PASSWORD`） |
| RabbitMQ 管理 | http://rabbitmq.glseven.local:15672 | AMQP/MQTT 走下方协议端口 |
| phpLDAPadmin | http://php-ldap-admin.glseven.local:8080 | LDAP 管理（USER ID：`admin`；完整 DN `cn=admin,dc=glseven,dc=com` 等效） |
| Keycloak | http://keycloak.glseven.local:8080 | Admin Console / 认证端点 |
| Nacos | http://nacos.glseven.local:8080 | 控制台（API/gRPC 走下方协议端口） |
| XXL-JOB | http://xxl-job-admin.glseven.local:8080/xxl-job-admin/ | 控制台（context-path 保留前缀） |
| Nexus | http://nexus3.glseven.local:8081 | Web UI（Docker Hosted 5000，Docker Hub 代理 5001） |
| GitLab | http://gitlab.glseven.local:8080 | 代码仓库与 CI/CD（仅 sit 档案启动） |
| Portainer | http://portainer.glseven.local:9000 | 容器管理 |
| Prometheus | http://prometheus.glseven.local:9090 | 指标（12 个抓取 job） |
| Grafana | http://grafana.glseven.local:3000 | 可视化（数据源已 provision） |
| Kibana | http://elk.glseven.local:5601 | 日志检索（ES API 同域名 :9200） |
| MoonTV | http://moontv.glseven.local:3000 | 影视聚合 |
| OpenMAIC | http://openmaic.glseven.local:3000 | AI 多智能体互动课堂（首次启动从源码构建 v1.7.1；LLM Key 在 UI 配置） |
| iPTV | http://iptv.glseven.local:1905/admin | IPTV 直播源管理后台（M3U /interface.m3u） |
| MinIO | 宿主 9002（S3 API）/ 9001（Console） | 内网对象存储，athena-system 文件存储；无二级域名入口（系统服务走容器网络 `minio:9000`，宿主经 portal stream 透传：API 9002→9000、Console 9001→9001，宿主 9000 已被 Portainer 占用）；bucket `athena-files`，根凭据与受限用户取 profile 的 `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD`、`MINIO_ATHENA_ACCESS_KEY` / `MINIO_ATHENA_SECRET_KEY`，运行 `common/setup-minio.sh` 初始化 |

全部端点统一为「域名 + 容器原生端口」。纯 TCP 协议端口由 nginx stream 透明转发（**端口号 = 原生默认**，也可用域名形式如 `mysql.glseven.local:3306`）：
mysql 3306、postgres 5433（宿主为避开 NAS 自带 postgresql 的 5432，容器内仍是原生 5432）、redis 6379、mongo 27017、AMQP 5673（宿主为避开 NAS 自带 rabbitmq-server 的 5672，容器内仍是原生 5672）、MQTT 1883、MQTT-WS 15675、kafka 29092（宿主/局域网客户端入口，双 listener 见下方「Kafka 双 listener」）、ldap 389/636、nacos 8848/9848、registry 5000/5001（5000 Docker Hosted，5001 Docker Hub 代理）、minio 9002/9001（宿主 9002 S3 API → 容器 9000，宿主 9001 Console → 容器 9001；宿主 9000 已被 Portainer 占用，仅内网使用）。

仅容器网络内（未代理）：keycloak 管理端口 9000、filebeat 指标 5066、exporter 端口 9100 / 8080 / 9104 / 9121 / 9216 / 9115（node / cAdvisor / MySQL / Redis / Mongo / blackbox）；filebeat 与 exporter 均仅容器网络内，无用户界面，三类同步点检查中整体豁免。kafka PLAINTEXT 9092 虽经 stream 透传宿主，但 advertised 裸名 `kafka:9092` 宿主不可解析，协议层对宿主不可用，Kafka 客户端一律走 29092（见下方「Kafka 双 listener」）。

## sit CI/CD 平台（platform 域，仅 sit）

`platform/docker-compose.yml` 承载 GitLab CE 与 GitLab Runner（与 Nexus 同属代码/制品仓库），仅在 `--profile sit` 时启动：`startup.sh` 的启动清单从 `config --services` 中排除 `PLATFORM_SIT_ONLY_SERVICES`，local 档案不启动；本机访问 `gitlab.glseven.local:8080` 返回 502 属预期。GitLab 配置在 `platform/gitlab/gitlab.rb`（只读挂载），经 git 更新该文件后必须 `up -d --force-recreate gitlab` 才会读到新 inode，再 `gitlab-ctl reconfigure` 生效。流水线定义在 `.gitlab-ci.yml`：`develop` 推送自动部署 sit（改动 `platform/docker-compose.yml`、`platform/gitlab/gitlab.rb` 或 `platform/env/gitlab.env` 时跳过，需宿主手工部署），`main` 推送创建 tag 与 Release，回滚用手动 `deploy:sit:rollback` 作业。首次引导、备份与排障见 `docs/runbooks/sit-cicd-bootstrap.md`。

## 配置约定

- **env 分层**：每个服务一个 `<域>/env/<service>.env`，compose 通过 `env_file` 引用，只放非敏感配置；真实凭据统一放 gitignored profile（`.env.local` / `.env.sit`），由 compose `environment:` 以 `${VAR:?}` 注入，或由启动脚本经模板渲染到 `$DOCKER_VOLUME/runtime/<component>/`（生成物权限 600、不进 git）。
- **compose 模板**：`common/base-service.yml` 提供 `service-base` / `service-common` / `service-healthy` 三层模板；各域服务用 `extends: *healthy`（无探针用 `*base`/`*common`）引用，公共字段不要重复。
- **服务互访走服务名**（Docker DNS），不硬编码 IP；固定 IP 仅用于宿主侧排查与防火墙放行。
- **配置档案**：`.env.local` / `.env.sit` 承载机器相关值与全部凭据（`PORT_BIND_IP`、`DOCKER_VOLUME`、`KAFKA_EXTERNAL_HOST`、`REDIS_PASSWORD`、`GRAFANA_ADMIN_PASSWORD`、`XXL_JOB_GROUP_ACCESS_TOKEN`、`KEYCLOAK_ADMIN_PASSWORD`、MySQL、MongoDB、RabbitMQ、Nacos、LDAP、Keycloak client secret、MinIO（`MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` / `MINIO_ATHENA_ACCESS_KEY` / `MINIO_ATHENA_SECRET_KEY`）等；完整必填清单见 `common/preflight.sh` 的 `PROFILE_REQUIRED_KEYS`），由 `startup.sh --profile` 选择；缺任一必填键 preflight 会直接失败。两份 example 模板的凭据值均为占位 `CHANGE_ME`。`*.local.conf` 为本机专属 vhost，与 profile 均 gitignore。
- **profile 口令字符约束**：部分口令会原样拼进 URL 或配置文件（模板渲染只做 sed 转义），取值需避开保留字符：`MONGO_ROOT_PASSWORD` 与 `MONGO_EXPRESS_PASSWORD`（分别用于 mongodb-exporter 的 `MONGODB_URI` 与 mongo-express healthcheck 的 basic-auth URL）避免 `/ ? # % @ :` 和空格；`MYSQL_EXPORTER_PASSWORD`（写入 `my.cnf`）避免 `#`、`;` 与换行；`LDAP_ADMIN_PASSWORD`（写入 RabbitMQ classic config 与 realm JSON）避免双引号、反斜杠与换行；`MINIO_ATHENA_ACCESS_KEY` 与 `MINIO_ATHENA_SECRET_KEY`（用于 `MC_HOST_check` 验证 URL）避免 `/ ? # % @ :` 和空格。
- **监控接入**：`observability/prometheus/conf/prometheus.yml` 抓取 12 个 job（原 5 个 + node-exporter / cAdvisor / mysqld / redis / mongodb / blackbox-http / blackbox-tcp；filebeat 5066 只有 JSON 自监控，不接 Prometheus）；kafka、elk、moontv 不接入的原因见文件内注释。全局抓取 30s、blackbox 60s，Prometheus 保留 7 天 / 5GB。
- **告警与仪表盘**：规则在 `observability/prometheus/conf/rules/glseven.yml`，仅在 Prometheus `/alerts` 与 Grafana 总览面板可见（暂不部署 Alertmanager）。Grafana 预置 6 个仪表盘：Glseven Targets / Overview / Host / Containers / Databases / Availability（文件 `glseven-overview`、`glseven-host`、`glseven-containers`、`glseven-databases`、`glseven-availability`、`glseven-targets`）。
- **MySQL exporter**：`mysqld-exporter` 的配置模板 `observability/mysqld-exporter/conf/my.cnf.tmpl` 在启动时从 profile 的 `MYSQL_EXPORTER_PASSWORD` 渲染到 `$DOCKER_VOLUME/runtime/mysqld-exporter/my.cnf`（权限 600、属主 65534）；用户名 `exporter`，口令取 profile，当前 dev 默认值见 profile（示例占位 `CHANGE_ME`）。全新卷由 `infra/mysql/docker-entrypoint-initdb.d/10-create-users.sh` 读取 profile 注入的 `MYSQL_EXPORTER_PASSWORD` 自动创建；存量卷按 profile 值手动执行（把 `<MYSQL_EXPORTER_PASSWORD>` 替换为 profile 中的实际值）：

  ```sql
  create user `exporter`@`%` identified with caching_sha2_password by '<MYSQL_EXPORTER_PASSWORD>';
  grant process, replication client, select on *.* to `exporter`@`%`;
  ```

- **arm64 说明**：filebeat/elk 在 Apple Silicon 仍跳过，filebeat job 显示 down 属预期。
- **资源上限**：ES 堆 768m、Kafka 512m、Nexus 512m、Nacos 512m（`JVM_XMS/XMX/XMN`）、Keycloak 512m（`JAVA_OPTS_APPEND`）、GitLab puma 1 worker / sidekiq 2；Redis `maxmemory 256mb` + `allkeys-lru`；未设硬 `mem_limit`。以上为 6 GiB 宿主的实测调优值，内存宽裕的宿主可放宽。
- **日志接入**：`filebeat`（observability 域，172.18.2.4）经 Docker 容器日志接口采集，**直写 `elk:9200` 的 Elasticsearch**（Logstash 已下线，`LOGSTASH_START=0`）；采集路径为宿主 Docker 数据根（profile 的 `DOCKER_ROOT_DIR`，默认 `/var/lib/docker`；fnOS 通常 `/vol1/docker`）。`level` 字段由 filebeat 的 `script` processor 解析 JSON/纯文本得到。Kibana 索引前缀为 `filebeat-*`。
- **日志视图**：在 amd64 宿主执行 `bash common/setup-kibana.sh`（默认 `http://localhost:5601`，可用参数或 `KIBANA_URL` 覆盖）幂等创建 data view `filebeat-*`。之后打开 `http://elk.glseven.local:5601` → Discover → 选择 Filebeat，即可按 `container.name`、`stream`、`level` 检索。Apple Silicon 上 elk 跳过，需在 amd64 宿主执行。
- **新增服务的同步点**：加一个服务要改 5 处——`<域>/docker-compose.yml`（服务定义用 `extends: *healthy`）、`portal/docker-compose.yml`（ports）、`portal/conf/{conf.d,stream-conf.d}/<服务名>.conf`、`portal/html/index.html` 卡片、README 的 /etc/hosts 清单与访问矩阵。`common/check-consistency.sh`（preflight 第 8 步）会机械校验这些同步点，漏改会告警但不阻断启动。

## 端到端测试（e2e）

- **用法**：`bash ci/e2e-test.sh --profile local|sit [--layer L1,L2] [--budget] [--no-docker] [--report PATH] [--dry-run]`。`--dry-run` 只打印将执行的 `DRY` 行；`--no-docker`（或 Docker 不可用）按 external 模式运行，`container`/`exec`/`exec-direct`/`mem` 行记 SKIP，`http`/`tcp` 行照常执行；`--report` 追加纯文本报告。可用 `E2E_HOST`（默认 `127.0.0.1`）、`E2E_TIMEOUT`（默认 8 秒）、`E2E_MATRIX`（矩阵路径）覆盖。
- **分层**：`L1` 容器运行/健康状态（`docker inspect`）；`L2` HTTP 入口与响应体（按 Host 访问门户宿主端口）；`L3` 容器内 `exec` 功能检查与 TCP 端口连通性；`L4` 业务状态断言（如 Prometheus 无 down target、Kibana 存在 `filebeat-*` 索引）；`L5` 内存预算（需 `--budget`，`docker stats` 与预算比较）。
- **退出码**：`0` 全部通过；`1` 存在 FAIL；`2` 参数、档案或矩阵错误。SKIP 与 WARN 不影响退出码。
- **检查矩阵**：`ci/e2e/checks.tsv` 为 TAB 分隔的 11 或 12 列（无备注时省略尾部空列）：`layer name type target port arg expect body profiles modes severity [note]`。`type` 取 `container|http|tcp|exec|exec-direct|mem`；`body` 为 `grep -E` 的 ERE，前缀 `!` 表示否定匹配；`profiles` 为 `all` 或 `local`/`sit` 逗号列表；`modes` 为 `both|host|external`；`severity` 为 `fail|warn`。新增行须保证同层 `name` 唯一，`http`/`tcp` 行端口与门户发布端口一致，L1 container 行覆盖全部 compose 服务。凭据不写进矩阵：`exec` 行的 `arg` 只引用 `$VAR` 形式的环境变量名（如 `$LDAP_ADMIN_PASSWORD`），由运行器从当前档案已导出的环境变量以 `docker exec -e VAR` 注入（白名单：`LDAP_ADMIN_PASSWORD`、`MYSQL_ROOT_PASSWORD`、`POSTGRES_ROOT_PASSWORD`、`MONGO_ROOT_USERNAME`、`MONGO_ROOT_PASSWORD`、`RABBITMQ_DEFAULT_USER`、`RABBITMQ_DEFAULT_PASS`、`REDIS_PASSWORD`），真实值只存在于 gitignored profile。
- **静态测试**：`bash ci/scripts/test-e2e-runner.sh`（无需 Docker 与凭据档案；校验矩阵合法性、同层 name 唯一、compose 容器与门户端口覆盖、helper 行为及 `--dry-run`）。

## 容器日志轮转

- **日志轮转**（Linux 宿主）：preflight 第 7 步幂等写入 `/etc/docker/daemon.json`（`json-file`、max-size 50m、max-file 3；仅当文件不存在时写入，已存在但缺 `log-driver`/`log-opts` 时打印手工合并提示）。daemon 级配置对宿主上全部容器生效，且仅影响之后新建的容器（存量容器需重建才应用）。macOS Docker Desktop 在 Settings → Docker Engine 手工加同样的键。

## 关键服务要点

### Keycloak 26.8.4

- `start-dev` 官方开发模式（免 TLS/hostname 配置），数据全部在 MySQL `keycloak` 库（容器无状态不挂数据卷）。
- bootstrap admin 用户名见 `security/env/keycloak.env`；口令在 gitignored profile 的 `KEYCLOAK_ADMIN_PASSWORD`，由 `security/docker-compose.yml` 以 `KC_BOOTSTRAP_ADMIN_PASSWORD` 注入（仅首次空库初始化生效）。realm 由模板渲染到 `$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json` 后导入，client secret 来源见 `security/keycloak/README.md`。
- 健康与指标端口 9000 由 `KC_HEALTH_ENABLED` + `KC_METRICS_ENABLED` 开启（仅容器网络内，供探针与 Prometheus 抓取）。

### OpenMAIC（AI 多智能体互动课堂）

- 上游 `THU-MAIC/OpenMAIC` v1.7.1 无官方预构建镜像，`apps/docker-compose.yml` 以 `build.context: https://github.com/THU-MAIC/OpenMAIC.git#v1.7.1` 从源码构建并保存为 `openmaic:1.7.1`；首次启动需宿主能访问 GitHub，构建耗时数分钟。
- 构建加速：`args` 设 `DEBIAN_MIRROR` / `ALPINE_MIRROR`（均为 `mirrors.tuna.tsinghua.edu.cn`；v1.7.1 Dockerfile 基于 `node:22-alpine`，实际读取 `ALPINE_MIRROR`）与 `NPM_REGISTRY=https://registry.npmmirror.com`。
- 使用共享 `postgres`（infra 域 `postgres:19.0`，数据卷 `$DOCKER_VOLUME/postgres/data`，uid 999）：空数据卷首启时由 `infra/postgres/docker-entrypoint-initdb.d/10-create-users.sh` 创建 `openmaic` 角色与 `openmaic` 库；`openmaic`（uid 1001，数据卷 `$DOCKER_VOLUME/openmaic/data` 对应 `/app/data`）经 `DATABASE_URL=postgres://openmaic:...@postgres:5432/openmaic` 连接。模型/LLM Key 在 UI 里配置，不需要预置。未引入上游可选的 runtime / video-export profile。
- 经门户对外发布时必须设置长随机 `OPENMAIC_ACCESS_CODE`；`OPENMAIC_POSTGRES_PASSWORD` 只用字母和数字（上游 `DATABASE_URL` 未做 URL 编码）。
- 门户是纯 HTTP 入口，`apps/env/openmaic.env` 固定 `COOKIE_SECURE=0`：上游 `cookiesAreSecure()` 默认返回 `true`（仅当 `COOKIE_SECURE=0` 时返回 `false`），访问码登录设置的 cookie 会带 `Secure` 标志，浏览器在 `http://` 下拒收，导致登录后全部 `/api/*` 请求被 middleware 以 401 `Access code required` 拒绝。若未来改走 HTTPS 入口可移除该设置。
- PostgreSQL（共享）：宿主经 nginx stream 用 `postgres.glseven.local:5433` 或 `psql -h postgres.glseven.local -p 5433 -U postgres -d postgres` 连接（宿主 5433 避开 NAS 自带 postgresql 占用的 5432；超级用户口令为 profile 的 `POSTGRES_ROOT_PASSWORD`）；容器网络内直连 `postgres:5432`。openmaic 角色口令取 `OPENMAIC_POSTGRES_PASSWORD`，`psql "postgres://openmaic:<OPENMAIC_POSTGRES_PASSWORD>@postgres.glseven.local:5433/openmaic"`。

### ELK + filebeat 日志闭环

- `sebp/elk` 提供 ES(9200)/Kibana(5601)；Logstash 以 `LOGSTASH_START=0` 关闭，`filebeat` 采集容器日志直写 ES，索引前缀 `filebeat-`。
- **`sebp/elk` 镜像不含 filebeat**（上游 Dockerfile 只装 ES/Logstash/Kibana 三件），filebeat 必须独立部署——上游仓库的 `nginx-filebeat/` 也是独立容器示例，本编排方式与其一致。
- 输入类型用 `filestream` + `parsers.container`，**不是** `type: container`：后者是已弃用的 `log` 输入预设，9.0 起禁用（filebeat 9.x 上直接失效）。
- 按 `container.name` 过滤依赖 `add_docker_metadata` 从日志路径提取容器 ID，两者缺一不可；排除自身与 nginx（后者请求日志量大且已落盘轮转）。
- 探针用 `filebeat test output` 而非 `test config`：后者只校验 YAML 语法，配置对但连不上 ES 会假报健康。

### Kafka 双 listener（apache/kafka 4.4.0）

- 容器网络内：`PLAINTEXT://kafka:9092`（advertised 裸名），微服务客户端 bootstrap 地址写 `kafka:9092`。
- 宿主/局域网：`EXTERNAL://:29092`，经 nginx stream 透传；advertised 地址由当前档案的 `KAFKA_EXTERNAL_HOST` 渲染（local 为 `127.0.0.1`，sit 为宿主局域网 IP）。
- sit 接入：在 `.env.sit` 设置 `KAFKA_EXTERNAL_HOST` 后重建 kafka：`bash startup.sh --profile sit`，或 `docker compose --env-file .env.sit -f infra/docker-compose.yml up -d kafka`。
- 9092 的 nginx stream 透传为存量兼容保留：旧 hosts 接入路径仍可用（PLAINTEXT advertised 仍为裸名），容器网络内客户端直连 `kafka:9092`（Docker DNS，不经 nginx）——但新接入一律走 29092，hosts 路径勿再新增依赖。
- 旧「hosts 条目 `127.0.0.1 kafka`」workaround 已废弃，勿再使用。

### Nacos 客户端 API 鉴权

- 3.2.4 默认关闭客户端 SDK / gRPC / OpenAPI 鉴权；本编排通过 `NACOS_AUTH_ENABLE=true` 显式开启。
- 控制台（8080）与 admin 鉴权一直默认开启；`NACOS_AUTH_TOKEN` / `NACOS_AUTH_IDENTITY_*` 是镜像 entrypoint 的必填项，不能删除。
- 首次访问控制台时按提示初始化管理员用户 `nacos` 的密码；之后客户端需带凭据连接。
- 回滚：只把 `NACOS_AUTH_ENABLE` 设为 `false` 并重建 nacos；不要删除 token/identity。

### MinIO（内网对象存储，172.18.1.7）

- `minio/minio:RELEASE.2025-04-22T22-12-26Z`，数据卷 `$DOCKER_VOLUME/minio/data`（容器以 root 运行，`DIR_SPECS` 属主 0）；`command: ["server", "/data", "--console-address", ":9001"]`。
- 不直接发布宿主端口：S3 API 宿主 9002 → 容器 9000（宿主 9000 已被 Portainer 占用）、Console 宿主 9001 → 容器 9001，均由 `portal/conf/stream-conf.d/minio.conf` 透传；无二级域名入口，容器网络内客户端直接走 `http://minio:9000`。仅内网使用。
- 初始化（幂等，容器内 `mc` 操作）：`MINIO_ROOT_USER=... MINIO_ROOT_PASSWORD=... MINIO_ATHENA_ACCESS_KEY=... MINIO_ATHENA_SECRET_KEY=... bash common/setup-minio.sh`。创建 bucket `athena-files`、仅授权该 bucket 的策略 `athena-files-rw`（对象读写/删除与 multipart）、受限用户并关联策略，最后以受限凭据 `mc ls` 验证。
- athena-system 使用受限凭据写入其 `.env`（宿主手工）；bucket 默认私有，不提供匿名访问。

### 统一账号（SSO）

OpenLDAP 是唯一用户目录，Keycloak 联邦 LDAP 并作为 OIDC 门面；应用按能力接入（OIDC 或 LDAP）。`*.glseven.local` 由通配 DNS 解析到测试服务器（31.100）；容器内 issuer 通过 Docker 网络别名 `keycloak.glseven.local` 解析，不依赖宿主 hosts。

**账号（开发默认，生产前必须修改）**

| 账号 | 口令 | 角色 |
|---|---|---|
| `admin` | 不在此记录（当前 dev 默认口令沿用既有环境；首次初始化由 `security/openldap/bootstrap/10-base-structure.ldif` 写入 SSHA 哈希；`.env.*.example` 凭据值均为占位 `CHANGE_ME`） | 统一超级管理员（`glseven-admins`） |
| `demo` | 同上（示例占位 `CHANGE_ME`） | 普通用户（`glseven-users`） |

**接入矩阵**

| 服务 | 方式 | 说明 |
|---|---|---|
| Grafana | OIDC | `glseven-admins` → GrafanaAdmin，其余 Viewer；SSO 登录名用 email（`admin@glseven.local`），避免与本地 admin 同名；本地 admin 仍可登录 |
| GitLab（仅 sit） | OIDC | 自动建号（用户名冲突时 GitLab 自动加后缀）；HTTP issuer 需 `discovery: false` + 显式端点；管理员权限仍由 GitLab 本地管理；改动 `platform/docker-compose.yml` 后需 sit 宿主手工部署 |
| Portainer | OAuth | 见下方 UI 配置 |
| Nexus | LDAP | 见下方 UI 配置 |
| RabbitMQ | LDAP | LDAP 优先（`internal` 回落）；tag 映射在 `infra/rabbitmq/advanced.config`，授权查询用 rootDN 服务账号；管理界面与 AMQP 均可用目录账号 |

不接入：Nacos（仅自建账号）、XXL-Job、MoonTV、Kibana/ES（需开启 xpack security）。各应用本地账号（Grafana admin、Keycloak bootstrap、RabbitMQ admin 等）保持原样，不随 SSO 改动。

**登录与兜底**：访问各服务域名 → 跳转 `keycloak.glseven.local:8080` → `admin` / 当前 dev 默认口令（见上表说明）；Keycloak 不可用时仍可用各应用本地 admin 登录。

**同名账号说明**：目录超级管理员用户名 `admin` 与各应用本地 `admin` 同名，各应用匹配方式不同。优先用 `demo` 验收普通用户路径；Grafana 的 `glseven-admins → GrafanaAdmin` 验证若被本地 admin 遮蔽，可在 Grafana 用户列表确认 OAuth 用户，或临时把 `demo` 加入 `glseven-admins` 验证。RabbitMQ 采用 LDAP 优先，本地 `admin` 会被目录 `admin` 遮蔽（本地其他用户仍可回落 internal）；Nexus 若本地 admin 优先，可在 Security → Realms 把 LDAP 调到 Local 之上。本地账号本身未改动。

#### Portainer OAuth 配置（UI 一次）

1. 用本地 admin 登录 `http://portainer.glseven.local:9000`。
2. Settings → Authentication → OAuth，填写：
   - Authorization URL：`http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth`
   - Access token URL：`http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/token`
   - Resource URL：`http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/userinfo`
   - Client ID：`portainer`
   - Client secret：profile 的 `KEYCLOAK_CLIENT_SECRET_PORTAINER`（与运行时渲染的 `$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json` 中 `portainer` client 一致）
   - Scopes：`openid profile email`
   - User identifier：`email`（推荐，避免与本地 admin 同名；如坚持用户名则填 `preferred_username`）
3. 保存 → 注销 → 用「Login with OAuth」验证。本地 admin 保留；OAuth 首次登录自动创建普通用户，需要管理员权限时用本地 admin 在 Users 页面把该用户改为 Administrator。

#### Nexus LDAP 配置（UI 一次）

1. 用本地 admin 登录 `http://nexus3.glseven.local:8081`。
2. Security → LDAP → Create connection：
   - Protocol `LDAP`，Hostname `openldap`，Port `389`
   - Search base `dc=glseven,dc=com`
   - Authentication `Simple`，Bind DN `cn=admin,dc=glseven,dc=com`，密码见 profile 的 `LDAP_ADMIN_PASSWORD`（与 phpLDAPadmin、RabbitMQ 渲染配置同源）
   - User relative DN `ou=people`，勾选 User subtree
   - Object class `inetOrgPerson`，User ID attribute `uid`，Real name `cn`，Email `mail`
   - Group type `Static`，Group base DN `ou=groups`，Group object class `groupOfNames`，Group ID `cn`，Group member `member`，Group member format `${dn}`
3. Save → Test connection → Test user login（`demo`）。本地 admin 保留；需在 Security → Realms 启用 `LdapRealm`。目录用户默认无管理员角色，如需请在 Users/Roles 中授予。
4. 若本地 `admin` 与目录 `admin` 登录冲突，在 Security → Realms 调整 LDAP/Local 顺序；日常验收优先用 `demo`。

#### 凭据轮换清单

所有真实凭据只存于 gitignored 的 `.env.local` / `.env.sit`（示例文件用占位 `CHANGE_ME`，完整必填键见 `common/preflight.sh` 的 `PROFILE_REQUIRED_KEYS`）。compose 通过 `environment: ${VAR:?}` 注入，或由启动脚本从模板渲染到 `$DOCKER_VOLUME/runtime/<component>/`（生成物权限 600、不进 git）；改 profile 后重建对应服务或重跑 `bash startup.sh` 使渲染文件与容器环境生效。

| 凭据 | profile 键 | 消费方 / 生成位置 |
|---|---|---|
| MySQL root | `MYSQL_ROOT_PASSWORD` | `infra/docker-compose.yml` 注入 mysql；空卷首启由 `10-create-users.sh` 建库建用户 |
| MySQL `xxl_job` 用户 | `MYSQL_XXL_PASSWORD` | mysql 注入 + `10-create-users.sh`；`platform/docker-compose.yml` 以 `XXL_DB_PASSWORD` 注入 xxl-job-admin（存量库需 `ALTER USER`） |
| MySQL `nacos` 用户 | `MYSQL_NACOS_PASSWORD` | mysql 注入 + `10-create-users.sh`；`platform/docker-compose.yml` 以 `MYSQL_SERVICE_PASSWORD` 注入 nacos |
| MySQL `keycloak` 用户 | `MYSQL_KEYCLOAK_PASSWORD` | mysql 注入 + `10-create-users.sh`；`security/docker-compose.yml` 以 `KC_DB_PASSWORD` 注入 keycloak |
| MySQL `exporter` 用户 | `MYSQL_EXPORTER_PASSWORD` | mysql 注入 + `10-create-users.sh`；渲染到 `$DOCKER_VOLUME/runtime/mysqld-exporter/my.cnf`（模板 `observability/mysqld-exporter/conf/my.cnf.tmpl`） |
| PostgreSQL 超级用户 | `POSTGRES_ROOT_PASSWORD` | `infra/docker-compose.yml` 注入 postgres（`POSTGRES_PASSWORD`，用户 `postgres`）；空卷首启由 `infra/postgres/docker-entrypoint-initdb.d/10-create-users.sh` 建 `openmaic` 角色与库 |
| MinIO root | `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | `infra/docker-compose.yml` 注入 minio；仅初始化与运维管理用，改后重建 minio |
| MinIO athena-system 受限用户 | `MINIO_ATHENA_ACCESS_KEY` / `MINIO_ATHENA_SECRET_KEY` | `common/setup-minio.sh` 在 minio 容器内创建并关联 `athena-files-rw` 策略（仅授权 bucket `athena-files`）；athena 的 `.env` 由宿主手工写入同一对凭据 |
| Redis | `REDIS_PASSWORD` | `infra/docker-compose.yml` redis（`--requirepass` / `REDISCLI_AUTH`）；`observability/docker-compose.yml` redis-exporter；`apps/docker-compose.yml` moontv（改后重建 redis 与 moontv） |
| Mongo root | `MONGO_ROOT_USERNAME` / `MONGO_ROOT_PASSWORD` | `infra/docker-compose.yml` 注入 mongo；`observability/docker-compose.yml` mongodb-exporter；`platform/docker-compose.yml` mongo-express 管理员连接 |
| Mongo Express 登录 | `MONGO_EXPRESS_USERNAME` / `MONGO_EXPRESS_PASSWORD` | `platform/docker-compose.yml` 以 `ME_CONFIG_BASICAUTH_*` 注入 mongo-express |
| RabbitMQ 默认用户 | `RABBITMQ_DEFAULT_USER` / `RABBITMQ_DEFAULT_PASS` | `infra/docker-compose.yml` 注入 rabbitmq（仅空卷首启生效，存量卷用 `rabbitmqctl change_password`）；管理界面/AMQP 优先走 LDAP |
| Nacos | `NACOS_SERVICE_PASSWORD`、`NACOS_AUTH_TOKEN`、`NACOS_AUTH_IDENTITY_KEY`、`NACOS_AUTH_IDENTITY_VALUE` | `platform/docker-compose.yml` 注入 nacos（`MYSQL_SERVICE_PASSWORD`、`NACOS_AUTH_*`）；控制台管理员密码首次访问时按提示初始化 |
| XXL-JOB 执行器 token | `XXL_JOB_GROUP_ACCESS_TOKEN` | xxl-job 3.5 起按执行器单独配置：在 xxl-job-admin「执行器管理」把各执行器的 AccessToken 设为该值（存于 MySQL `xxl_job.xxl_job_group.access_token`；初始化 SQL 种子为 `default_token`，必须替换）；无全局 token 属性 |
| Grafana admin | `GRAFANA_ADMIN_PASSWORD` | `observability/docker-compose.yml` 注入 grafana（仅首次初始化生效；存量实例用 `grafana cli admin reset-admin-password` 重置） |
| Keycloak bootstrap admin | `KEYCLOAK_ADMIN_PASSWORD` | `security/docker-compose.yml` 以 `KC_BOOTSTRAP_ADMIN_PASSWORD` 注入 keycloak（仅首次空库初始化生效） |
| Keycloak client secret（grafana） | `KEYCLOAK_CLIENT_SECRET_GRAFANA` | 渲染到 `$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json`（模板 `security/keycloak/import/glseven-realm.json.tmpl`）；`observability/docker-compose.yml` 以 `GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET` 注入 Grafana |
| Keycloak client secret（gitlab） | `KEYCLOAK_CLIENT_SECRET_GITLAB` | 同一 runtime realm JSON；`platform/docker-compose.yml` 以 `GITLAB_OIDC_SECRET` 注入 GitLab（仅 sit） |
| Keycloak client secret（portainer） | `KEYCLOAK_CLIENT_SECRET_PORTAINER` | 同一 runtime realm JSON；Portainer UI OIDC 为手工项：改 profile 后在 Settings → Authentication → OAuth 同步 Client secret |
| LDAP bind（`cn=admin`） | `LDAP_ADMIN_PASSWORD` / `LDAP_ADMIN_PASSWORD_HASH` | `LDAP_ADMIN_PASSWORD`：phpLDAPadmin 注入 + 渲染到 `$DOCKER_VOLUME/runtime/rabbitmq/10-ldap.conf` + 渲染到 runtime realm `bindCredential`；`LDAP_ADMIN_PASSWORD_HASH`（`slappasswd -s` 生成）：注入 OpenLDAP rootDN（仅空卷首启生效） |
| phpLDAPadmin APP_KEY | `PHPLDAPADMIN_APP_KEY` | `security/docker-compose.yml` 注入 php-ldap-admin |
| MoonTV 管理员 | `MOONTV_USERNAME` / `MOONTV_PASSWORD` | `apps/docker-compose.yml` 注入 moontv |
| OpenMAIC PostgreSQL | `OPENMAIC_POSTGRES_PASSWORD` | 共享 postgres 中 openmaic 角色口令：`infra/docker-compose.yml` 注入 postgres（`OPENMAIC_POSTGRES_PASSWORD`）供 initdb 脚本建库建角色，并拼进 `apps/docker-compose.yml` openmaic 的 `DATABASE_URL`；只用字母和数字（未做 URL 百分号编码） |
| OpenMAIC 课程库访问码 | `OPENMAIC_ACCESS_CODE` | `apps/docker-compose.yml` 注入 openmaic（`ACCESS_CODE`）；经门户对外发布必须设为长随机串，否则任何能访问的人都能编辑/删除课程库 |

realm 模板或 profile 修改后不会自动覆盖已存在的 realm（`--import-realm` 对已存在 realm 为 no-op）；重新渲染与重新导入步骤见 `security/keycloak/README.md`。

### Nexus 统一镜像源（四期）

- 仓库：`docker-hub`（Docker Hub proxy，connector 5001）、`docker-hosted`（connector 5000）、`npm-proxy`、`pypi-proxy`、`maven-central`（均经 Nexus 8081）。
- 创建（幂等）：`NEXUS_PASSWORD=<Nexus admin 口令> bash common/setup-nexus-mirrors.sh`（自动接受 EULA、开启匿名访问、把镜像源域名并入 SSRF 白名单，并启用 `DockerToken` realm，Docker 匿名拉取所需）。
- Docker 客户端（Linux）：在 `/etc/docker/daemon.json` 的 `registry-mirrors` 首位加 `http://localhost:5001`，原有镜像源保留作兜底，重启 Docker 生效（`live-restore: true` 时容器不中断）；macOS Docker Desktop 在 Settings → Docker Engine 加同样配置。5001 不受 AirPlay 影响。
- 安装脚本不改宿主 `/etc/docker/daemon.json`（涉及 root 与 Docker 重启），换宿主时手工按上条配置；用 `docker info --format '{{json .RegistryConfig.Mirrors}}'` 和一次新镜像拉取验证。
- npm：`npm config set registry http://nexus3.glseven.local:8081/repository/npm-proxy/`。
- pip：`pip config set global.index-url http://nexus3.glseven.local:8081/repository/pypi-proxy/simple`，并 `pip config set global.trusted-host nexus3.glseven.local`（HTTP）。
- 代理为匿名只读；首次拉取由 Nexus 回源并缓存。

## 存量环境迁移（10 域 → 6 域，2026-09-08 重设计；devops 为 2026-11 新增的第 7 域）

IP 变化会使容器全量重建；数据卷按 `DOCKER_VOLUME` 子目录绑定不受影响。外部若有硬编码旧 IP，按下表更新：

| 服务 | 旧 IP → 新 IP | | 服务 | 旧 IP → 新 IP |
|---|---|---|---|---|
| mysql | 172.18.1.1（不变） | | openldap | 172.18.3.1（不变） |
| redis | 172.18.1.2（不变） | | php-ldap-admin | 172.18.3.2（不变） |
| mongo | 172.18.1.3（不变） | | nacos | 172.18.7.1 → 172.18.4.1 |
| mongo-express | 172.18.1.4（不变） | | xxl-job-admin | 172.18.7.2 → 172.18.4.2 |
| adminer | 172.18.1.5（不变） | | nexus3 | 172.18.6.1 → 172.18.4.3 |
| rabbitmq | 172.18.2.1 → 172.18.1.6 | | portainer | 172.18.5.1 → 172.18.4.4 |
| kafka | 172.18.2.2 → 172.18.1.7 | | ollama | 172.18.9.1 → 172.18.5.1 |
| prometheus | 172.18.4.1 → 172.18.2.1 | | open-webui | 172.18.9.2 → 172.18.5.2 |
| grafana | 172.18.4.2 → 172.18.2.2 | | moontv | 172.18.8.1 → 172.18.5.3 |
| elk | 172.18.4.3 → 172.18.2.3 | | nginx | 172.18.10.1 → 172.18.6.1 |

### 2026-12 迁移表：容器下线、管理台归位与 IP 重排

| 服务 | 旧 IP → 新 IP | | 服务 | 旧 IP → 新 IP |
|---|---|---|---|---|
| rabbitmq | 172.18.1.6 → 172.18.1.4 | | adminer | 172.18.1.5 → 172.18.4.5 |
| kafka | 172.18.1.7 → 172.18.1.5 | | mongo-express | 172.18.1.4 → 172.18.4.6 |
| moontv | 172.18.5.3 → 172.18.5.1 | | gitlab | 172.18.7.1 → 172.18.4.7（仅 sit） |
| iptv | 172.18.5.4 → 172.18.5.2 | | gitlab-runner | 172.18.7.2 → 172.18.4.8（仅 sit） |

已下线：ollama、open-webui、apisix、etcd。升级前建议先 `bash shutdown.sh`，再 `bash startup.sh`：启动前置清理会按旧 compose project 标签删除被搬走/退役的容器，避免同名或同 IP 冲突。宿主不再使用的数据目录 `$DOCKER_VOLUME/{etcd,open-webui,ollama}` 可手工删除。runner 的 `config.toml` 需把 `extra_hosts` 改为 `gitlab.glseven.local:172.18.6.1` 并 `docker restart gitlab-runner`；若自动部署报“旧 devops project 的 GitLab”，说明尚未手工迁移，先按本节完成一次。

自动清理未生效时的兜底：

```bash
docker rm -f apisix etcd ollama open-webui 2>/dev/null || true
docker compose --env-file .env.sit -f infra/docker-compose.yml down --remove-orphans   # 旧 adminer/mongo-express 属旧 infra project
bash startup.sh --profile sit
```

### 2026-09-21 审查修复的两项存量迁移（升级前必读）

**1. mongo 启用认证 → 存量无认证卷会锁死**

`infra/docker-compose.yml` 的 mongo 新增了 `command: --auth`，让 compose 从 profile 注入的
`MONGO_INITDB_ROOT_*`（`MONGO_ROOT_USERNAME` / `MONGO_ROOT_PASSWORD`）真正生效（此前未启用 auth，该变量只是建了个没人用的用户）。

**但 `MONGO_INITDB_ROOT_*` 只在空数据卷首次初始化时创建用户。** 存量卷若已有数据（在无认证状态下建的），
直接拉起会进入「需要认证但没有任何用户」的状态，**任何客户端都无法登录**。二选一：

```shell
# 方案 A：保留数据——先在旧容器（未加 --auth 时）手工建 root 用户，再升级
# 把 CHANGE_ME 替换为 profile 的 MONGO_ROOT_PASSWORD（当前 dev 默认值见 profile，示例占位 CHANGE_ME）
docker exec -it mongo mongosh admin --eval '
  db.createUser({user:"root",pwd:"CHANGE_ME",roles:[{role:"root",db:"admin"}]})'
# 确认建好后，再 docker compose --env-file .env.local -f infra/docker-compose.yml up -d mongo（sit 用 .env.sit）

# 方案 B：数据可弃——直接重建（会清空 mongo 数据）
bash shutdown.sh && sudo rm -rf "$DOCKER_VOLUME/mongo/data" && bash startup.sh
```

**2. kafka 数据开始落盘 → 存量数据在容器可写层，升级即丢**

kafka 此前未设 `KAFKA_LOG_DIRS`，数据实际写在 `/tmp/kafka-logs`（容器可写层），
每次 `shutdown.sh` 全部丢失。现已在 `infra/env/kafka.env` 补上 `KAFKA_LOG_DIRS=/var/lib/kafka/data`
与固定 `KAFKA_CLUSTER_ID`，数据开始落宿主机卷。

首次重建后角色相反：**此前容器可写层里的数据不会被迁移**，重建即丢一次（本就留不住）；
此后 `shutdown.sh` 不再丢数据。若存量环境有需要保留的消息，请在重建前自行导出。
另需确认宿主机 `$DOCKER_VOLUME/kafka/data` 属主为 1000（startup.sh 已纳入 DIR_SPECS 自动处理）。

### Keycloak 存量库 SQL（仅存量 MySQL 需手动执行一次；全新初始化由 `10-create-users.sh` 自动完成）

真实拉起顺序：执行本 SQL → `bash startup.sh`。口令取 profile 的 `MYSQL_KEYCLOAK_PASSWORD`（把 `<MYSQL_KEYCLOAK_PASSWORD>` 替换为 profile 中的实际值；当前 dev 默认值见 profile，示例占位 `CHANGE_ME`）。

```sql
create database `keycloak` character set 'utf8mb4' collate 'utf8mb4_unicode_ci';
create user `keycloak`@`%` identified with caching_sha2_password by '<MYSQL_KEYCLOAK_PASSWORD>';
grant all privileges on `keycloak`.* to `keycloak`@`%`;
flush privileges;
```

### 统一账号：LDAP 目录导入（存量卷，2026-11-28）

OpenLDAP 2.6.15（osixia/openldap v2）的 bootstrap LDIF 只在**数据/配置目录均为空的首次初始化**时自动导入（base 与 rootDN 由 compose 注入的 `LDAP_ADMIN_PASSWORD_HASH` 创建，`security/openldap/bootstrap/*.ldif` 同批导入）；已有数据的卷需手动执行一次。统一超级管理员为 `uid=admin,ou=people,dc=glseven,dc=com`（属 `glseven-admins`），普通用户为 `uid=demo,ou=people,dc=glseven,dc=com`（属 `glseven-users`）；当前 dev 默认口令沿用既有值（文档不记录明文，首次初始化由 LDIF 写入 SSHA 哈希；示例占位 `CHANGE_ME`），生产前必须修改。**各应用本地账号（Grafana admin、Keycloak bootstrap、RabbitMQ admin 等）保持原样，不随 SSO 改动。**

```bash
# 先加载当前 profile（如 source .env.sit）；bind 口令取 $LDAP_ADMIN_PASSWORD，经环境变量传入容器（不进宿主 argv）
export LDAP_PW="$LDAP_ADMIN_PASSWORD"
# 迁移前备份（在测试服务器 31.100 执行）
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "dc=glseven,dc=com"' \
  > "backup-ldap-$(date +%F).ldif"

# 导入（重复执行报 alreadyExists 属预期）
docker cp security/openldap/bootstrap/10-base-structure.ldif openldap:/tmp/
docker exec -e LDAP_PW openldap sh -c 'ldapadd -x -H ldap://127.0.0.1:389 -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -f /tmp/10-base-structure.ldif'
docker cp security/openldap/bootstrap/admin-entry.ldif openldap:/tmp/
docker exec -e LDAP_PW openldap sh -c 'ldapadd -x -H ldap://127.0.0.1:389 -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -f /tmp/admin-entry.ldif'

# 验证
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "ou=people,dc=glseven,dc=com" uid cn mail'
```

> 目录 rootDN `cn=admin` 是基础设施 bind 凭据，口令取 profile 的 `LDAP_ADMIN_PASSWORD`（phpLDAPadmin 与 RabbitMQ 渲染配置同源），与 SSO 的 `uid=admin` 条目是两个不同 DN；phpLDAPadmin 登录仍使用 rootDN 凭据。

### 存量数据卷升级注意（2026-09 全量镜像升级）

升级在首次 `bash startup.sh` 拉起时自动完成（MySQL 9.7 数据字典、Grafana 13 unified storage、Elasticsearch 9.5 等均为自动且**不可逆**，拉起前请确认已有备份）：

1. **RabbitMQ**：升级前在旧容器执行一次 `docker exec rabbitmq rabbitmqctl enable_feature_flag all`（4.3 硬性前置）。
2. **nacos**（库 nacos_devtest）：init 脚本只对全新初始化生效，存量库需手动执行 `infra/mysql/docker-entrypoint-initdb.d/nacos-mysql.sql` 末尾 3 张新表 DDL（pipeline_execution / ai_resource / ai_resource_version）；不执行则 v3.2 新功能不可用，核心功能不受影响。
3. **xxl-job**（库 xxl_job）5 条 ALTER + 1 条可选索引清理：

   ```sql
   create index I_jobgroup on xxl_job_log (job_group);
   alter table xxl_job_group modify title varchar(64) not null comment '执行器名称';
   alter table xxl_job_registry modify id bigint(20) NOT NULL AUTO_INCREMENT;
   alter table xxl_job_info modify executor_param text null comment '任务参数';
   alter table xxl_job_log modify executor_param text null comment '任务参数';
   drop index i_jobid_jobgroup on xxl_job_log; -- 可选：3.4.2 已改用单列 I_jobgroup，旧复合索引可清理
   ```

4. **Kafka**（可选）：稳定后执行 `docker exec kafka /opt/kafka/bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --release-version 4.3` 固化元数据版本；不固化保持兼容模式（可回滚），固化后不可降级。
5. **下线与维持**：libretv 已下线（上游停更，MoonTV 保留）；OpenLDAP 已升级到 2.6.15（osixia/openldap v2 重写，全新数据卷初始化）；**OpenLDAP v1 的 `openldap/data`、`openldap/config` 卷与 v2 不兼容，升级前必须重命名留底、禁止复用**（v2 只在数据/配置目录均为空的首启自动导入 bootstrap，步骤见 `docs/runbooks/2026-12-27-full-upgrade.md` 4.3）；mongo-express 维持 1.0.2（上游无稳定新版），属技术债。
6. **XXL-JOB context-path**：本地保留 `/xxl-job-admin` 前缀（application.properties 自定义），执行器侧 `xxl.job.admin.addresses` 需保持带此前缀。

## 批次 3 升级清单（2026-11-22）

- **profile 追加四个键**（不要覆盖现有文件）：`PORT_BIND_IP`、`GRAFANA_ADMIN_PASSWORD`、`XXL_JOB_GROUP_ACCESS_TOKEN`（xxl-job 3.5.0 起替代已退役的全局 token，按执行器配置于 `xxl_job_group.access_token`）、`KEYCLOAK_ADMIN_PASSWORD`；sit 宿主需同步补 `.env.sit`，否则 `deploy:sit` 会在 preflight 失败。
- **filebeat 需要重建**才能加载新的 monitoring 配置：
  `docker compose --env-file .env.sit -f observability/docker-compose.yml up -d --force-recreate filebeat`
- **Grafana 管理员口令仅首次初始化生效**：存量实例用 `docker exec grafana grafana cli admin reset-admin-password <new-password>` 重置。
- **Keycloak bootstrap 口令仅首次空库初始化生效**；存量库不受影响。

## 备份与恢复（backup.sh）

```bash
bash backup.sh --profile sit          # 或沿用 .glseven-profile
BACKUP_DIR=/path KEEP_BACKUPS=14 bash backup.sh --profile sit   # 覆盖目录/保留份数
```

- 输出到 `${BACKUP_DIR:-$DOCKER_VOLUME/backup}/<YYYYmmdd-HHMMSS>/`，目录权限 700。
- 内容：`mysql.sql`（全库）、`postgres.sql`（全库，`pg_dumpall`）、`mongo.archive.gz`、`gitlab-config.tar.gz`（存在时）、`MANIFEST.txt`。
- 保留最近 7 份；成功后按目录名倒序裁剪。
- 不备份 Nexus blob、Kafka/ELK 数据、Prometheus 指标、MinIO 对象数据；GitLab 仓库数据用 `docker exec gitlab gitlab-backup create`。
- 恢复：
  - 以下命令中的 `$DOCKER_VOLUME` 指当前档案里的实际路径；普通新 shell 未导出时，先 `source .env.sit`（或 `.env.local`）或手动替换。
  - MySQL：`docker exec -i mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' < mysql.sql`（建议空库/新卷）。
  - PostgreSQL：`docker exec -i postgres psql -U postgres < postgres.sql`（建议空库/新卷；含角色与库定义）。
  - Mongo：`docker exec -i mongo sh -c 'mongorestore --archive --gzip --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin' < mongo.archive.gz`（建议空库/新卷；在已有库上恢复可加 `--drop`）。
  - GitLab config：停止 gitlab 后 `tar -xzf gitlab-config.tar.gz -C "$DOCKER_VOLUME/gitlab"`。

## 已知平台限制（宿主环境，非编排缺陷）

- **elk**（sebp/elk，amd64-only 镜像）：Apple Silicon macOS 的 Rosetta 模拟层不翻译 seccomp 系统调用，Elasticsearch 9 启动即失败（错误特征 `seccomp unavailable: CONFIG_SECCOMP not compiled into kernel`）；Linux amd64 主机正常。`startup.sh` 在 Apple Silicon 上会自动跳过 `elk/filebeat`，继续启动 Prometheus、Grafana 和其余域；ELK 日志检索入口不可用。内存受限环境可通过 `ES_JAVA_OPTS` 降低 JVM 堆。
- **Portainer 初始化**：创建 admin 前需从容器日志取 Setup token（`docker logs portainer 2>&1 | grep setup_token`，每次重启会刷新）；且 5 分钟未完成初始化会自动锁定（页面不可操作），需 `docker restart portainer` 后用新 token 重来。初始化请求经 nginx 时需保留原始 Host 头（已在 snippets/proxy.conf 用 `$http_host` 配置）。
- **phpLDAPadmin 登录**：登录者必须是目录内真实条目，而 osixia/openldap 只把 `cn=admin` 设为 olcRootDN（DB 级 bind 凭据，无目录条目），因此仓库附 `security/openldap/bootstrap/admin-entry.ldif`（含 `uid=admin`，口令仅以 SSHA 哈希保存）。OpenLDAP v2 在全新数据卷首启时由 bootstrap 自动导入（与 `10-base-structure.ldif` 同批，无需人工）；已初始化的库需手动导入一次（命令见该文件头注释，bind 口令取 profile 的 `LDAP_ADMIN_PASSWORD`），导入后 USER ID 填 `admin` 登录（bind 实际走 olcRootDN，具全权）。登录后若见一次 500 页，刷新即可（登录表单闪存残留，一次性）。另：PLA 检索用户需绑定搜索账号（默认 ACL 拒匿名读），账号见 `security/env/phpldapadmin.env`，口令取 profile 的 `LDAP_ADMIN_PASSWORD`。
- **Registry :5000**：端口绑定主体是 nginx（portal），但 macOS 上该端口仍可能被 AirPlay Receiver（ControlCenter 进程）占用导致容器启动报 `port is already allocated`，需在系统设置关闭 AirPlay Receiver（全栈唯一需宿主侧配合的端口）。
- **GitLab/Runner（platform 域，仅 sit）**：仅 `sit` 档案启动（`PLATFORM_SIT_ONLY_SERVICES` 启动清单门控）；本机 `local` 访问 `gitlab.glseven.local:8080` 返回 502 属预期。GitLab 常驻约 3–3.5 GiB，legion 可用内存约 6 GiB 时需限制构建并发（runner `concurrent = 1`）。
- **filebeat 挂 docker.sock**：以 `user: root` 运行并只读挂载 `/var/run/docker.sock` 与 `/var/lib/docker/containers`（采集容器日志所需）。Docker Desktop（macOS/Windows）下这些路径由 VM 侧提供，通常可直接工作；若日志采集为空，先 `docker logs filebeat` 看是否为 socket 路径差异。该容器的 docker.sock 是**只读**挂载，不具备改写宿主 Docker 状态的能力。
- **vm.max_map_count（elk/Elasticsearch）**：ES 9 启动前做 bootstrap 检查，要求宿主 `vm.max_map_count >= 262144`，默认 65530 时直接退出（`docker logs elk` 特征 `bootstrap check failure [1] of [1]: max virtual memory areas vm.max_map_count [65530] is too low, increase to at least [262144]`），`restart: always` 下退化为无限重启，表现为 `filebeat` unhealthy、Kibana 502。`common/preflight.sh` 的 `ensure_max_map_count` 会尝试 `sysctl -w` 并追加 `/etc/sysctl.conf`，但经 CI 部署时它在 runner 容器内执行（无宿主 `/proc/sys` 权限，低值时直接失败退出），且 SIT 宿主实测：`/etc/sysctl.conf` 里已有该行，开机后值仍是 65530（`systemd-sysctl` 报 success 却只应用了 `kernel.pid_max`，疑似 fnOS trim 内核行为）。因此 SIT 宿主额外装了兜底单元 `/etc/systemd/system/glseven-es-sysctl.service`（`After=docker.service`、`ExecStart=/sbin/sysctl -w vm.max_map_count=262144`、`RemainAfterExit=yes`），已 enable；新宿主出现 ELK 崩溃循环时先 `sysctl -w vm.max_map_count=262144 && docker restart elk` 止血，再按需复制该单元。
- **CI 作业镜像的 docker compose 版本必须等于宿主的**（legion：v2.40.3，对应 `docker:28.5.2-cli`；`docker:29.x` 内置 v5.7.1）。compose 的 config-hash 算法随大版本变化，版本不一致时 `up -d` 会把每个服务判为「配置漂移」并全量重建：2026-12 的 pipeline 38 就因此重建了包含 GitLab 在内的全部容器，GitLab 重启导致 `deploy:sit` 的结果无法回报，流水线卡在 running、`resource_group: sit` 被占。`ci/deploy-sit.sh` 现在用容器 label `com.docker.compose.version` 做前置校验并直接失败；升级宿主 compose 后须同步修改 `.gitlab-ci.yml` 的 `image`，并在宿主跑一次 `bash startup.sh --profile sit` 归一化已有容器。
