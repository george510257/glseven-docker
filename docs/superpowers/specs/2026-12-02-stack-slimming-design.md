# 栈精简与领域归位设计：下线 4 个容器 + 监控减负 + 域归位

日期：2026-12-02
状态：已批准（2026-12-02）

## 意图与背景

这套编排当前是 33 个容器、7 个域，覆盖数据库、消息、SSO、调度、制品、LLM、影视、日志与监控。使用者（个人开发环境，fnOS/legion 一类 6–8 GiB 宿主）在 2026-12-02 的复盘中确认：

- **ollama、open-webui、apisix、etcd 没人用**。APISIX 自建立以来路由留空；etcd 只为 APISIX 存在；open-webui 的唯一上游是本地 ollama。
- **其余服务都要保留**：ELK/filebeat（Kibana 查日志）、Mongo/mongo-express、RabbitMQ、xxl-job、Portainer、Keycloak/OpenLDAP/phpLDAPadmin、moontv/iptv。
- 监控域没有“空转”容器：6 个 exporter 全部被 6 个 Grafana 面板或 4 条告警引用。可做的是**减进程、降频、去重**，不是删容器。

本设计的落点：**容器 33 → 29**，**监控常驻内存减少约 0.6–0.9 GiB**，抓取与探针量减半，宿主端口 29 → 24；同时做域归位（域数 7 → 6）：adminer、mongo-express 移入 platform，devops 域取消、GitLab/Runner 并入 platform（GitLab 与 Nexus 同属代码/制品仓库），sit-only 由 startup.sh 的启动清单控制、不用 compose profiles；apps 保持原名，只下线两个 LLM 服务。

## 目标 / 非目标

**目标**

1. 下线 ollama、open-webui、apisix、etcd 四个服务及其全部同步点（compose、portal、门户卡片、hosts、profile 必填键、Prometheus job、测试、文档）。
2. ELK 关闭内置 Logstash（`LOGSTASH_START=0`），filebeat 直写 ES；level 提取迁移到 filebeat processors。
3. Prometheus 抓取降频（全局 30s、blackbox 60s），保留期 15d/10GB → 7d/5GB。
4. blackbox 探针去重：去掉已被各 job `up` 覆盖的目标（21 → 10）。
5. 同步更新 `ci/scripts/test-*.sh` 与 README/CLAUDE.md/技能端点文档。
6. 域归位（选项 A）：adminer/mongo-express 从 infra 移入 platform（infra 只留 5 个数据/消息服务）；devops 域取消，GitLab/Runner 并入 platform，sit-only 由 startup.sh 按档案决定（local 排除、sit 全量），**不用 compose profiles**。域数 7 → 6，每域固定 IP 从 `.1` 连续重排、段号只保留 `.1`–`.6`。apps 保持原名（只下线两个 LLM 服务）。
7. 配置外置：compose 只留编排字段，应用配置进独立文件并只读挂载；凭据进 `env/<service>.env`。

**非目标**

- 不删任何被面板/告警引用的 exporter，不合并 exporter 到 Alloy（选项 B，见“备选方案”）。
- 不把 ELK 做成按需 profile（选项 C）。
- 不替换 ELK 为 Loki（用户明确要 Kibana）。
- 不改 GitLab 的运行参数取值（镜像、external_url、Puma/Sidekiq、SSO、runner 注册方式），只改归属、门控方式与配置载体（compose 内联 → 文件）。
- 不改 `docs/superpowers/specs|plans` 下的历史文档（它们是记录，不是现状）。
- 不合并 security（保持独立域）；不新建 `tools` 域。
- 不把官方镜像只认环境变量的配置（`ES_JAVA_OPTS`、`GF_*`、`KC_*`）强行文件化。
- 不改 Prometheus 保留期/抓取参数的命令行形式（CLI 参数，非配置文件）。

**反目标**

- 出现“Kibana 打开了但日志进不来”或“日志进了但没有 level 字段”——等价于把日志闭环弄坏。
- 出现“配置改了但门户 404/502”的静默失败（同步点漏改）。
- 出现“存量宿主升级后容器反复重启”的隐性破坏（etcd/open-webui 数据目录、filebeat 重建顺序）。

## 约束

- 仓库约定：`extends: *healthy` 模板、`container_name == hostname`、宿主端口只出现在 `portal/docker-compose.yml`、`env_file` 不做 Compose 插值。
- 新增/删除服务必须同步 5 处（compose、portal ports、portal conf、门户卡片、README hosts），`common/check-consistency.sh --strict` 会机械校验。
- 所有 `ci/scripts/test-*.sh` 必须保持 macOS 自带 Bash 3.2 兼容，且不依赖 Docker（`compose config` 除外）。
- 静态测试是 CI 的唯一门槛；运行时验证需要在有 Docker 的宿主上另做。

## 备选方案（对话中已比较）

| 方案 | 内容 | 取舍 | 结论 |
|---|---|---|---|
| **A. 瘦身不换架构** | 关 Logstash；抓取/探针降频；保留收紧；探针去重 | 风险低、省 ~0.6–0.9 GiB；容器数不变 | **采用** |
| B. exporter 合并到 Alloy | 5 个 exporter → 1 个 Alloy，10 → 6 容器 | 唯一能减监控容器数；但要 remote_write、重对齐 6 面板/4 告警标签、单点、新配置语言 | 不做（本轮） |
| C. ELK 按需 profile | elk+filebeat 默认不启 | 省 2.6–3.2 GiB；但 Kibana 平时 502、停机期日志可能被轮转丢 | 不做（本轮） |

下线 ollama/open-webui/apisix/etcd 不涉及替代方案：四者在仓库内均无消费方（open-webui 只连本地 ollama；APISIX 无路由；etcd 只服务 APISIX）。

## 详细设计

### 1. 下线 4 个服务

**compose 与配置目录**

| 文件 | 变更 |
|---|---|
| `apps/docker-compose.yml` | 删除 `ollama`、`open-webui` 服务块（apps 4 → 2） |
| `apps/env/open-webui.env` | 删除文件 |
| `platform/docker-compose.yml` | 删除 `apisix` 服务块（platform 5 → 4） |
| `platform/apisix/` | 删除整个目录（`conf/config.yaml`） |
| `infra/docker-compose.yml` | 删除 `etcd` 服务块（infra 8 → 7） |

**portal（宿主入口）**

| 文件 | 变更 |
|---|---|
| `portal/docker-compose.yml` | 删除 ports：`5044`、`9080`、`9180`、`2379`、`11434`（29 → 24）；注释改为“24 个端口（8 个原生 HTTP + 8080 共享 + 15 条 stream）/ 21 个 server 块” |
| `portal/conf/conf.d/apisix.conf` | 删除（2 个 server 块） |
| `portal/conf/conf.d/open-webui.conf` | 删除（1 个 server 块） |
| `portal/conf/stream-conf.d/etcd.conf` | 删除 |
| `portal/conf/stream-conf.d/elk.conf` | 删除（5044 是 Logstash 的 beats 入口，随 Logstash 一起下线） |
| `portal/conf/stream-conf.d/ollama.conf` | 删除 |
| `portal/html/index.html` | 删除 APISIX、Open WebUI、Ollama 三张卡片 |

**脚本与档案**

| 文件 | 变更 |
|---|---|
| `common/preflight.sh` | `PROFILE_REQUIRED_KEYS` 删除 `APISIX_ADMIN_KEY`（八键 → 七键） |
| `.env.local.example`、`.env.sit.example` | 删除 `APISIX_ADMIN_KEY` 行（注释同步“五个键”说法） |
| `common/check-consistency.sh` | `PROTOCOL_ONLY` 删除 `etcd ollama`；`NO_CARD_OK` 删除 `apisix`（仅剩 `elk`） |

**监控侧的连带清理**

| 文件 | 变更 |
|---|---|
| `observability/prometheus/conf/prometheus.yml` | 删除 `apisix`、`etcd` 两个 job（14 → 12）；blackbox 目标删除 `ollama`/`open-webui` 与 `etcd` |
| `common/setup-kibana.sh`、`common/setup-nexus-mirrors.sh` | 不改 |

**测试**

| 文件 | 变更 |
|---|---|
| `ci/scripts/test-exposure-config.sh` | 端口数 29 → 24；删除 3 处 `APISIX_ADMIN_KEY` 断言 |
| `ci/scripts/test-doc-consistency.sh` | `33 个容器` → `29 个容器`；`25 个主机名` → `21 个主机名` |
| `ci/scripts/test-sso-config.sh` | 删除 open-webui 的 env 断言与 `client` 循环项；改为 `grafana gitlab portainer`；`defaultClientScopes` 计数 4 → 3；删除 README “提权”断言 |
| `ci/scripts/test-resource-limits.sh` | 删除 `LS_HEAP_SIZE` 的两处断言（Compose 内与渲染后） |
| `ci/scripts/test-startup-platform.sh` | 不改（observability 服务清单与 Apple Silicon 白名单不变） |

**Keycloak realm**

- `security/keycloak/import/glseven-realm.json` 删除 `open-webui` client（含 redirectUris/webOrigins）。
- 仅影响**全新卷**首次导入；存量 realm 不会自动覆盖，残留 client 无害，不做迁移。

### 2. 监控减负（选项 A）

**ELK × filebeat**

`observability/docker-compose.yml` 的 `elk`：

- `environment` 增加 `LOGSTASH_START: "0"`；删除 `LS_HEAP_SIZE`（Logstash 不再启动）。
- 保留 `ES_JAVA_OPTS: "-Xms1g -Xmx1g"`（ES 9 的最低实用堆）。
- 删除两个 volume：`02-beats-input.conf`、`03-json-filter.conf`。
- 删除 `observability/elk/logstash/config/02-beats-input.conf`、`03-json-filter.conf`。

`observability/filebeat/conf/filebeat.yml`：

- `output.logstash` → `output.elasticsearch: { hosts: ["http://elk:9200"] }`；保留 `monitoring.elasticsearch`。
- 用 `script` processor（`lang: javascript`）复刻原 Logstash filter 行为：message 以 `{` 开头则 JSON 解析，取 `level` / `severity` / `log.level` 写入顶层 `level`；否则用正则匹配 `TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL`；最后把 `level` 转小写。
- 若实测 `script` 处理器不可用，退化方案：`decode_json_fields`（`target: ""`）+ `lowercase`，只覆盖 JSON 内的顶层 `level`，并在 README 标注“纯文本日志无 level”。

**Prometheus**

- `command`：`--storage.tsdb.retention.time=7d`、`--storage.tsdb.retention.size=5GB`。
- `prometheus.yml`：`global.scrape_interval: 30s`。
- `blackbox-http`、`blackbox-tcp` 两个 job 加 `scrape_interval: 60s`。
- blackbox 目标收缩（去重依据：同目标已有独立 scrape job，`up == 0` 已覆盖）：

  - HTTP 保留：`nginx:8080`、`nexus3:8081`、`portainer:9000`、`php-ldap-admin:8080`、`xxl-job-admin:8080`、`adminer:8080`、`moontv:3000`、`iptv:1905`（8 个）。
  - HTTP 删除：`grafana`、`prometheus`、`keycloak`、`nacos`、`rabbitmq`、`open-webui`、`ollama`。
  - TCP 保留：`kafka:9092`、`openldap:389`（2 个）。
  - TCP 删除：`mysql`、`redis`、`mongo`（已有 `mysql_up`/`redis_up`/`mongodb_up` 告警）、`etcd`（服务下线）。

**测试**

| 文件 | 变更 |
|---|---|
| `ci/scripts/test-observability.sh` | retention 改 7d/5GB；删除 logstash filter 断言；新增 `LOGSTASH_START`、`output.elasticsearch`、`script` 断言；新增 blackbox 目标数（8 + 2）断言 |
| `ci/scripts/test-readonly-mounts.sh` | 删除 `03-json-filter.conf` 挂载断言 |

### 3. 文档

- `README.md`
  - 头部 33 → 29 容器；域表 7 → 6 行（infra 8→5、platform 5→8 含 sit-only 两项、apps 4→2）；hosts 清单 25 → 21；入口表删 4 行（APISIX/etcd/Ollama/Open WebUI）；端口 29 → 24（8 原生 HTTP + 8080 共享 + 15 条 stream，顺手统一既有的 28/29 偏差）。
  - 「配置档案」八键 → 七键（删 APISIX_ADMIN_KEY）。
  - 「监控接入」14 → 12 job；blackbox 目标说明；「资源上限」删 `LS_HEAP_SIZE`；补抓取降频与保留期。
  - 「日志接入」改写：filebeat 直写 ES、`5044` 入口移除、level 由 filebeat 解析；「日志视图」不变（`filebeat-*` 数据视图仍匹配）。
  - 删除「APISIX 3.18.0」小节、etcd 风险小节改写为“已下线”、ollama GPU 平台限制条目。
  - SSO 矩阵删 Open WebUI 行；凭据轮换表删 open-webui secret。
  - 存量迁移提示：`$DOCKER_VOLUME` 下的 `etcd/`、`open-webui/`、`ollama/` 数据目录不再使用，可手工删除；旧 devops project 容器的清理命令。
- `CLAUDE.md`：容器数、域表（6 行）、端口数（24）、档案键同步。
- `skills/glseven-env/references/endpoints.md`：删除 etcd、Ollama、Open WebUI、APISIX 行。
- `AGENTS.md`：只改“33 个容器/端口”类计数（若出现）。
- `security/keycloak/README.md`：清理 open-webui client 相关说明。

### 4. 领域归位（选项 A，域数 7 → 6）

| 变更 | 内容 |
|---|---|
| `infra` | 只留 mysql(.1) / redis(.2) / mongo(.3) / rabbitmq(.6) / kafka(.7)，7 → 5；不再放管理台 |
| `platform` | 收编 adminer(.5)、mongo-express(.6)、GitLab(.7)、Runner(.8)，4 → 8；定位“中间件 + 管理台 + 代码/制品仓库” |
| `devops` | 目录删除，compose project `devops` 消失；GitLab/Runner 定义并入 platform，sit-only 由 startup.sh 的启动清单控制 |
| `apps` | 保持原名与 `name: apps`（只删 ollama/open-webui），避免 project 改名带来的容器交接问题 |

**具体改动**

- `infra/docker-compose.yml` 删除 `adminer`、`mongo-express` 两个服务块；服务定义（含 healthcheck/env_file）原样搬进 `platform/docker-compose.yml`。
- `infra/env/mongo-express.env` → `platform/env/mongo-express.env`（`git mv`）；platform 内 `env_file: - env/mongo-express.env`。
- `devops/docker-compose.yml` 的 `gitlab`、`gitlab-runner` 两块原样搬进 `platform/docker-compose.yml`（两者是 `extends: *base`，platform 需补 `x-base` 锚点）；删除 `devops/` 目录。**不加 `profiles:`**。
- **固定 IP 全量重排（每域从 .1 连续，段号只保留 .1–.6）**：

  | 域 | 服务 → 新 IP | 旧 IP |
  |---|---|---|
  | infra `.1.x` | mysql `.1` / redis `.2` / mongo `.3` / rabbitmq `.4` / kafka `.5` | rabbitmq `.1.6`、kafka `.1.7` |
  | observability `.2.x` | `.1`–`.10` 不变 | — |
  | security `.3.x` | `.1`–`.3` 不变 | — |
  | platform `.4.x` | nacos `.1` / xxl-job `.2` / nexus `.3` / portainer `.4` / adminer `.5` / mongo-express `.6` / gitlab `.7` / gitlab-runner `.8` | adminer `.1.5`、mongo-express `.1.4`、gitlab `.7.1`、runner `.7.2` |
  | apps `.5.x` | moontv `.1` / iptv `.2` | moontv `.5.3`、iptv `.5.4` |
  | portal `.6.x` | nginx `.1` 不变 | — |

  - 旧 `172.18.7.x` 段不再使用；旧 ollama/open-webui 的 `.5.1/.5.2` 由 moontv/iptv 复用，但旧容器在 BASE 之前已被清理，无冲突。
  - `172.18.4.5`（旧 apisix）由 adminer 复用：apisix 作为“退役服务”在启动前置清理里显式删除，早于 BASE，所以不存在收敛顺序竞态。
  - 重排后所有变更 IP 的容器会被重建（rabbitmq、kafka、adminer、mongo-express、gitlab、runner、moontv、iptv 共 8 个），sit 上自动部署即可完成；不涉及数据卷。
  - **runner 的 `extra_hosts` 改为指向 portal `172.18.6.1`**（稳定地址），不再写 gitlab 容器 IP；`docs/runbooks/sit-cicd-bootstrap.md` 的三处 `172.18.7.1` 同步改，存量 `$DOCKER_VOLUME/gitlab-runner/config/config.toml` 需手工改一次。
- **删除 mongo-express/adminer 的跨域 `depends_on`**：移动后不再合法，改由批次兜底——infra/observability 属 BASE、platform 属 DEFERRED，且 DEFERRED 前已过 MySQL 健康闸门；mongo-express 若先于 mongo 就绪会重启，`restart: always` 覆盖，属既有约定行为。
- **sit-only 门控用启动清单，不用 compose profiles**：
  - `common/compose-list.sh`：删除 `COMPOSE_FILES_DEVOPS`；保留 `profile_includes_devops()` 作为 sit 判定；新增 `PLATFORM_SIT_ONLY_SERVICES=(gitlab gitlab-runner)` 作为“local 排除名单”的唯一数据源；`COMPOSE_FILES_DEFERRED=(security platform apps)`。
  - `startup.sh`：`start_compose_group` 对 platform 组按档案决定服务清单——sit 时 `up -d` 全量；local 时先 `rm -sf gitlab gitlab-runner` 清理 sit 残留，再 `up -d` 其余服务。其余服务清单由 `compose -f platform/docker-compose.yml config --services` 动态减去 `PLATFORM_SIT_ONLY_SERVICES` 得到，避免以后 platform 新增服务时 local 漏启动。
  - `shutdown.sh`：`SHUTDOWN_GROUPS` 去掉 devops；`down` 直接清掉 platform 全部容器（没有 profile，GitLab/Runner 一并清理）。
  - `ci/validate.sh`：不改，`config -q` 默认校验全部服务。
- **存量宿主的容器交接（新增，必须进计划；IP 复用使顺序成为正确性问题）**：
  - `startup.sh` 在 BASE 之前执行一次幂等清理，规则按“旧 project 标签 + 名字”判定，避免稳态下误删：
    - `adminer`、`mongo-express`：仅当 `com.docker.compose.project=infra` 时删除（迁移后它们属于 platform，不再命中）。
    - `gitlab`、`gitlab-runner`：仅当 `com.docker.compose.project=devops` 时删除。
    - `apisix`、`etcd`、`ollama`、`open-webui`：名字已退役，存在即删除。
  - 清理必须早于 BASE：新 infra 的 rabbitmq/kafka 要复用 `.1.4/.1.5`（旧 mongo-express/adminer 的位置），新 platform 的 adminer 要复用 `.4.5`（旧 apisix 的位置）；先删旧再建新，不依赖 `up --remove-orphans` 的收敛顺序。
  - `startup.sh` 的 `up -d` 仍加 `--remove-orphans`（与 shutdown 对齐），兜住其余同 project 孤儿。
  - 升级文档给出等价的手工命令，供无法自动化的宿主兜底。
- 测试改动：
  - `test-compose-list.sh`：删除旧 `COMPOSE_FILES_DEVOPS` 断言；改为断言 `PLATFORM_SIT_ONLY_SERVICES` 存在且 startup 据此排除、startup 含 `--remove-orphans`、shutdown 顺序为 `infra observability security platform apps portal`；并断言 platform compose **不含 `profiles:`**。
  - `test-devops-domain.sh`：改为断言 gitlab/runner 在 platform、IP `172.18.4.7/.8`、无 `devops/` 目录。
  - `test-deploy-sit.sh`：`.gitlab-ci.yml` 的路径断言改为 `platform/docker-compose.yml`。
  - `test-compose-style.sh`：`DOMAINS` 去掉 `devops`；platform 补 `x-base` 锚点（`gitlab|gitlab-runner → *base` 分支已存在）。
  - `test-doc-consistency.sh`：标题 `七域结构与启动时序` → `六域结构与启动时序`；删除 `| devops |` 断言；容器/主机名计数同步。
  - `test-exposure-config.sh`：端口数 29 → 24（见 §1）。
  - IP 断言（`test-devops-domain.sh`、`test-default-ports.sh` 若有）按新表改。
- `.gitlab-ci.yml`：`deploy:sit` 的跳过规则路径改为 `platform/docker-compose.yml`。副作用：platform 的其它改动（nacos/portainer 等）也会跳过自动部署，需宿主手工部署——这是为了让 GitLab 定义变更不中断流水线而接受的变宽。
- README / AGENTS.md / CLAUDE.md：域表 7 → 6 行（devops 并入 platform 并标注 sit-only）、启动批次删 DEVOPS、`devops/` 路径改 `platform/docker-compose.yml`、新增“2026-12 迁移动”表（8 个换 IP 的服务 + 4 个退役服务）；`docs/runbooks/sit-cicd-bootstrap.md` 的 `extra_hosts` 改 `172.18.6.1`。
- `portal`、`observability`、`security`、`apps` 零改动；portal 的 gitlab vhost、2222 stream、门户卡片、hosts 全部不变（容器名与端口不变）。





### 5. 配置外置（compose 只放编排）

**规则**

| 类别 | 去处 | 例子 |
|---|---|---|
| 应用配置 | `<域>/<service>/` 下的独立文件，`:ro` 挂载 | nginx conf、prometheus.yml、grafana.ini、nacos properties、xxl-job properties、rabbitmq advanced.config |
| 凭据与开关 | `<域>/env/<service>.env`（`env_file`） | DB 口令、KC_*、KAFKA_* |
| 需要档案插值的值 | 留在 compose 的 `environment: ${VAR}`（`env_file` 不插值） | `KAFKA_ADVERTISED_LISTENERS`、`REDIS_PASSWORD`、`GRAFANA_ADMIN_PASSWORD`、`KC_BOOTSTRAP_ADMIN_PASSWORD`、moontv `REDIS_URL` |
| 资源/编排约束 | 留在 compose（堆上限、内存、重启、端口） | `ES_JAVA_OPTS`、`KAFKA_HEAP_OPTS`、`INSTALL4J_ADD_VM_PARAMS` |

**本轮落地的两处**

1. **GitLab 的 45 行 `GITLAB_OMNIBUS_CONFIG` → `platform/gitlab/gitlab.rb`**
   - 内容原样搬（external_url、puma/sidekiq、SSO、裁剪项）。
   - OIDC client secret 移到 `platform/env/gitlab.env` 的 `GITLAB_OIDC_SECRET`，`gitlab.rb` 里写 `secret: ENV['GITLAB_OIDC_SECRET']`。
   - 挂载 `./gitlab/gitlab.rb:/etc/gitlab/gitlab.rb:ro`（注意该路径在 `${DOCKER_VOLUME}/gitlab/config:/etc/gitlab` 卷内，文件挂载要排在目录挂载之后）。
   - 行为变化：改 `gitlab.rb` 不会自动重建容器，需 `docker exec gitlab gitlab-ctl reconfigure`（或重启容器）；`.gitlab-ci.yml` 的跳过规则把 `platform/gitlab/gitlab.rb` 一并列入。
2. **Redis 命令行参数 → `infra/redis/redis.conf`**
   - `appendonly`、`maxmemory`、`maxmemory-policy`、`dir /data` 进文件；`command` 只留 `redis-server /usr/local/etc/redis/redis.conf --requirepass ${REDIS_PASSWORD}`（口令仍需档案插值）。
   - `ci/scripts/test-resource-limits.sh` 的 `--maxmemory` 断言改到 `redis.conf`。

**不动的**：Prometheus 的 retention/tsdb 是 CLI 参数；Keycloak `start-dev --import-realm` 是启动模式；filebeat 的 `-e --strict.perms=false` 是运行参数；ELK 的堆是资源约束。

**测试与文档**

- `test-compose-style.sh` 增加断言：platform compose 不含 `GITLAB_OMNIBUS_CONFIG`，且 `platform/gitlab/gitlab.rb` 存在。
- `test-readonly-mounts.sh` 增加 `gitlab.rb`、`redis.conf` 的 `:ro` 断言；删除 logstash filter 的旧断言。
- `test-sso-config.sh` 的 GitLab OIDC 断言从 compose 改到 `gitlab.rb`；secret 断言改到 `platform/env/gitlab.env`。
- `test-resource-limits.sh`：删除 `LS_HEAP_SIZE` 断言；Redis 断言改 `redis.conf`；Kafka/Nexus 保持 compose（资源约束）。
- README「配置约定」新增该规则与反例；凭据轮换表的 gitlab secret 位置改 `platform/env/gitlab.env`；runbook 补“改 gitlab.rb 后 reconfigure”。

## 验证

1. 静态（CI 等价，无需 Docker）：
   ```bash
   for f in */docker-compose.yml; do docker compose --env-file .env.local -f "$f" config -q; done
   bash common/check-consistency.sh --strict
   bash ci/scripts/test-exposure-config.sh
   bash ci/scripts/test-observability.sh
   bash ci/scripts/test-doc-consistency.sh
   bash ci/scripts/test-readonly-mounts.sh
   bash ci/scripts/test-sso-config.sh
   git diff --check
   ```
2. 运行时（有 Docker 的宿主，需重建）：
   - `docker logs elk 2>&1 | grep -i logstash` 无启动日志；`ps` 无 logstash 进程。
   - `curl http://elk.glseven.local:5601` 200；`curl http://elk.glseven.local:9200/_cat/indices?v` 出现 `filebeat-*`。
   - `docker exec filebeat filebeat test output` 对 `elk:9200` 成功。
   - Kibana Discover 仍能按 `container.name`、`stream`、`level` 过滤。
   - `docker exec prometheus promtool check config /etc/prometheus/prometheus.yml` 通过；`/api/v1/targets` 无 apisix/etcd，blackbox 目标 10 个。
   - `curl -I http://portal.glseven.local:8080` 200；`ss -ltn` 无 5044/9080/9180/2379/11434。
   - `docker ps -a --format '{{.Names}}' | wc -l` 与设计一致（29 个编排容器，不含一次性工具容器）。
3. 归位后：
   - `docker compose --env-file .env.local -f platform/docker-compose.yml config -q`、`-f apps/docker-compose.yml config -q` 通过。
   - `bash ci/scripts/test-compose-list.sh`、`bash common/check-consistency.sh --strict` 通过。
   - `docker compose ls` 显示 6 个 project（`devops` 消失）。
   - `docker inspect -f '{{.State.Health.Status}}' adminer mongo-express` 均为 healthy（允许前几分钟重启）。
   - `docker network inspect glseven` 中 adminer=172.18.4.5、mongo-express=172.18.4.6、gitlab=172.18.4.7、gitlab-runner=172.18.4.8、rabbitmq=172.18.1.4、kafka=172.18.1.5、moontv=172.18.5.1、iptv=172.18.5.2；旧 apisix/etcd/ollama/open-webui 容器不存在。
   - runner 作业容器内 `getent hosts gitlab.glseven.local` 能解析到 portal（`172.18.6.1`），`CI_REPOSITORY_URL` 可 fetch。
4. 配置外置后：
   - `platform/docker-compose.yml` 中不再出现 `GITLAB_OMNIBUS_CONFIG`；`platform/gitlab/gitlab.rb` 存在且被 `:ro` 挂载。
   - `docker exec gitlab gitlab-ctl show-config 2>/dev/null | head` 或 `docker exec gitlab grep -c external_url /etc/gitlab/gitlab.rb` 证明文件生效；改文件后 `docker exec gitlab gitlab-ctl reconfigure` 成功。
   - `docker exec redis redis-cli -a "$REDIS_PASSWORD" CONFIG GET maxmemory` 返回 268435456、`maxmemory-policy` 返回 `allkeys-lru`。
   - `docker compose ... config` 渲染中 `platform` 无 GitLab 内联配置块，`infra` 的 redis command 只剩 `--requirepass`。

## 风险与缓解

| 风险 | 缓解 |
|---|---|
| filebeat 直写 ES 时 ES 未就绪 | filebeat 仍在 `depends_on: elk healthy` 之后启动；`test output` 失败会触发重启重试 |
| `script` 处理器在 filebeat 9 不可用 | 设计内已给退化方案（`decode_json_fields`），并在 README 标注字段差异 |
| 删 Logstash 后 `level` 行为变化 | 运行时用 3 种日志样本（JSON 带 level、JSON 带 log.level、纯文本）在 Kibana 复验 |
| 存量 APISIX 路由丢失 | 仓库内路由本就留空；若用户手工配过路由，升级前用 Admin API 导出 |
| etcd 数据目录残留 | 文档提示手工删除；不自动删（避免误删） |
| 门户端口/stream 计数漏改 | 5 个同步点由 `check-consistency --strict` 与 `test-doc-consistency` 双重兜底 |
| APISIX_ADMIN_KEY 从 profile 必填键移除后旧档案仍含该键 | preflight 只校验“必填键存在”，多出的键不影响 |
| 域归位后 adminer/mongo-express 失去 `depends_on` | 由 BASE→DEFERRED 批次与 `restart: always` 兜底；UI 前几分钟可能重启，属既有跨域约定行为 |
| 旧 `infra`/`apps`/`platform` project 的已删服务残留、同名容器冲突 | `startup.sh` 的 `up -d` 加 `--remove-orphans`；infra（BASE）先于 platform（DEFERRED）运行，先释放 adminer/mongo-express 名字再重建 |
| 旧 `devops` project 的 gitlab/gitlab-runner 无 compose 文件可 down | startup/shutdown 按 project 标签判定后 `docker rm -f`（仅旧 project）；文档给手工兜底命令 |
| 重排后 IP 复用（`.1.4/.1.5/.4.5`）与旧容器冲突 | 启动前置清理按旧 project 标签删 adminer/mongo-express/gitlab，退役服务按名字删；清理早于 BASE，不依赖 `up --remove-orphans` 顺序 |
| 重排后 8 个容器换 IP，runner `extra_hosts` 仍指旧 gitlab IP | runner 配置改指 portal `172.18.6.1`（稳定）；runbook 与存量 config.toml 手工同步，验证项含解析检查 |
| 重排导致宿主侧硬编码 IP 的脚本/书签失效 | README 迁移表列出全部旧→新；`172.18.6.1`（portal）不变，athena/skills 的引用不受影响 |
| `.gitlab-ci.yml` 跳过规则因合文件变宽 | 明确接受：platform 任何 compose 改动需宿主手工部署；README 写明 |
| 改 `gitlab.rb` 不会自动重建容器 | runbook 写明 `docker exec gitlab gitlab-ctl reconfigure`；CI 跳过规则同时匹配 `platform/gitlab/gitlab.rb` |
| `gitlab.rb` 挂载与 `/etc/gitlab` 数据卷嵌套 | 文件挂载排在目录挂载之后；`:ro` 不影响 `gitlab-ctl reconfigure` 读取；验证项含 show-config |
| OIDC secret 从 compose 移到 `platform/env/gitlab.env` | `gitlab.rb` 用 `ENV['GITLAB_OIDC_SECRET']` 读取；`env_file` 值不做 Compose 插值，避免误用 `${}` |

## 我的决定（供审阅）

- **默认按“下线”处理 ollama/open-webui/apisix/etcd**（用户原话为“应该没用”）。若要保留其中任一组，本节范围回退为只做监控 A。
- Logstash 关闭用 `LOGSTASH_START=0`（sebp/elk 支持 `ELASTICSEARCH_START`/`LOGSTASH_START`/`KIBANA_START`），不换镜像。
- blackbox 去重采用“有独立 scrape job 就删探针”的规则，保留 `up` 告警（`InstanceDown`）。
- retention 收到 7d/5GB，抓取全局 30s、blackbox 60s。
- Keycloak realm 的 open-webui client 删除只影响全新卷，存量残留不迁移。
- `5044` 宿主入口随 Logstash 一起移除（宿主侧外部 beats agent 不再支持）；若之后需要，重新加回是独立改动。
- 域数 7 → 6：devops 并入 platform（用户决定，理由是 GitLab 与 Nexus 同属代码/制品仓库）；security 仍独立。
- **不保留 `apps` → `media` 改名**：改 `name:` 会让旧 `apps` project 的容器无 down 路径且同名冲突；`apps/` 目录与 project 名保持不变，只删两个 LLM 服务。
- 门控用“启动清单”而不是 compose profiles：`PLATFORM_SIT_ONLY_SERVICES` 是唯一排除名单，startup 用 `config --services` 动态求差集；shutdown 直接 `down`（无 profile 语义）。
- local 启动 platform 前先 `rm -sf gitlab gitlab-runner`，清理从 sit 切过来的残留。
- `startup.sh` 永久加 `--remove-orphans`（与 shutdown 一致），承担存量迁移的同 project 孤儿清理。
- 新 IP 全量重排为每域连续（infra `.1`–`.5`、platform `.1`–`.8`、apps `.1`–`.2`），段号只保留 `.1`–`.6`；IP 复用前的旧容器由“旧 project 标签 + 名字”规则的启动前置清理删除。
- runner 的 `extra_hosts` 改指 portal `172.18.6.1`，不再依赖 gitlab 容器 IP。
- adminer/mongo-express 归入 platform 而不新建 `tools` 域：新建域会多一个目录、一个 IP 段、一个批次项，收益不足以抵消。
- 端口按实际值统一为 **24**（29 减 5：5044/9080/9180/2379/11434），stream **18 → 15**，server 块 **24 → 21**；reviewer 指出原稿漏算 11434 与 stream 基数，已修正。
- 配置外置的范围只做两处大块（GitLab omnibus、Redis 参数）＋一条写进 README 的规则；短小的资源/编排约束（堆、内存、重启）不搬，避免把 compose 变成“配置文件搬运场”。

## 留给实现者的

- filebeat `script` processor 的具体写法与日志样本验证。
- blackbox 目标列表的最终排序与注释措辞。
- README 中“28/29 端口”历史偏差修到哪个数字（以 `portal/docker-compose.yml` 实际条目为准）。
- 存量宿主升级的发布顺序与回滚方式（先 filebeat 重建还是先 elk 重建）——建议先 elk（含 `LOGSTASH_START=0`）再 filebeat。
- 一次 `git mv`（`infra/env/mongo-express.env` → `platform/env/`）的提交粒度；建议先移动并改引用，再统一跑测试。
- 旧 devops project 容器清理在 startup.sh 中的具体位置（preflight 之后、BASE 之前），以及 `--remove-orphans` 与 Apple Silicon 跳过分支的交互。
- `gitlab.rb` 与 `${DOCKER_VOLUME}/gitlab/config` 卷的挂载顺序、`gitlab-ctl reconfigure` 后的幂等性验证。
