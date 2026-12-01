# 栈精简与领域归位 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development (recommended) or executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把编排从 33 个容器精简到 29 个，收敛到 6 个域，监控减负约 0.6–0.9 GiB，IP 全量重排，并把 GitLab/Redis 的内联配置外置到文件。

**Architecture:** 按“先下线、再减负、再归位/重排、最后外置配置”的顺序分 10 个任务；每个任务先改测试断言再改配置，静态测试（`ci/scripts/test-*.sh`、`check-consistency --strict`、`compose config`）是唯一门槛，运行时项在 sit 宿主验证。跨 compose project 不写 `depends_on`，门控用 startup 的启动清单而不是 compose profiles。

**Tech Stack:** Docker Compose v2、Bash 3.2 兼容脚本、nginx、Prometheus、Elasticsearch/Kibana/Filebeat、GitLab omnibus、Redis。

**Spec:** `docs/superpowers/specs/2026-12-02-stack-slimming-design.md`

## Global Constraints

- YAML / nginx / 组件配置 2 空格缩进；Bash `snake_case`、变量加引号。
- `container_name` 必须等于 `hostname`（门户 `portal` → `nginx` 例外）。
- 宿主端口只出现在 `portal/docker-compose.yml`；新增/删除服务同步 5 处：compose、portal ports、portal conf、门户卡片、README hosts。
- `env_file` 的值**不被 Compose 插值**；需要 `${...}` 的值只能放 compose `environment` 或档案。
- 所有 `ci/scripts/test-*.sh` 必须兼容 macOS Bash 3.2，且不依赖 Docker（`compose config` 除外）。
- 提交信息用 Conventional Commits + 中文（如 `refactor(apps): 下线 ollama 与 open-webui`）。
- 执行环境若无 `git`，跳过每个任务的提交步骤并在交付说明中标注；其余步骤照做。
- 每个任务结束时 `bash common/check-consistency.sh --strict` 必须零告警。

## Review Focus

1. **存量宿主升级的容器交接**：IP 复用与 project 迁移会让同名/同 IP 容器冲突；期望是 `startup.sh` 在 BASE 之前按“旧 project 标签 + 名字”清理，而不是依赖 `up --remove-orphans` 的顺序。
2. **local 档案误跑 GitLab**：GitLab 3–3.5 GiB，只应随 sit 启动；期望 local 的 platform 启动清单排除 gitlab/gitlab-runner 并清掉 sit 残留。
3. **日志闭环断裂**：关掉 Logstash 后，期望 filebeat 直写 ES 后 Kibana 仍能按 `container.name`、`stream`、`level` 过滤。
4. **门户 404/502 的静默失败**：删服务后端口、vhost、卡片、hosts 任一处漏改，期望由 `check-consistency --strict` 或计数测试拦截。
5. **runner 解析不到 GitLab**：IP 重排后 runner 作业容器需要解析 `gitlab.glseven.local`；期望配置指 portal `172.18.6.1`，runbook 与测试同步。

---

## Task 1: 基线验证

**Files:** 无（只读检查）

**Interfaces:**
- Consumes: 当前 HEAD
- Produces: 已知的绿色基线；若已有失败，先记录并在最后对照

- [ ] **Step 1: 跑全部静态测试，记录基线**

```bash
while IFS= read -r -d '' f; do bash -n "$f"; done < <(git ls-files -z '*.sh')
for t in ci/scripts/test-*.sh; do echo "== $t"; bash "$t" || echo "BASELINE FAIL: $t"; done
bash common/check-consistency.sh --strict
```

Expected: 除已知平台差异外全部 OK；把任何既有失败记进交付说明，不在此任务修复。

---

## Task 2: 下线 ollama 与 open-webui

**Files:**
- Modify: `apps/docker-compose.yml`（删两个服务块）、`portal/docker-compose.yml`（删 11434）、`portal/html/index.html`（删 2 卡片）、`observability/prometheus/conf/prometheus.yml`（删 2 个 blackbox 目标）、`common/check-consistency.sh`（`PROTOCOL_ONLY` 删 `ollama`）、`security/keycloak/import/glseven-realm.json`（删 `open-webui` client）
- Delete: `apps/env/open-webui.env`、`portal/conf/conf.d/open-webui.conf`、`portal/conf/stream-conf.d/ollama.conf`
- Test: `ci/scripts/test-doc-consistency.sh`、`ci/scripts/test-exposure-config.sh`、`ci/scripts/test-sso-config.sh`
- Docs: `README.md`、`CLAUDE.md`

**Interfaces:**
- Produces: 容器 31、宿主端口 28、stream 17、server 块 23、hosts 23、blackbox HTTP 目标 13、domain apps 2 个服务。

- [ ] **Step 1: 先改测试断言（会失败）**

`test-doc-consistency.sh`：`33 个容器` → `31 个容器`，`25 个主机名` → `23 个主机名`。
`test-exposure-config.sh`：端口数 `29` → `28`（第 12、14 行的两处断言）。
`test-sso-config.sh`：client 循环删 `open-webui`（改 `grafana gitlab portainer`）、`defaultClientScopes` 计数 `-eq 4` → `-eq 3`、删除 `WEBUI_ENV` 的全部断言与 README“提权”断言。

- [ ] **Step 2: 运行，确认失败**

```bash
bash ci/scripts/test-doc-consistency.sh; bash ci/scripts/test-exposure-config.sh; bash ci/scripts/test-sso-config.sh
```

Expected: 三个脚本 FAIL（计数/客户端不符）。

- [ ] **Step 3: 改配置**

- `apps/docker-compose.yml` 删除 `ollama`、`open-webui` 两块；删除 `apps/env/open-webui.env`。
- 删除 `portal/conf/conf.d/open-webui.conf`、`portal/conf/stream-conf.d/ollama.conf`。
- `portal/docker-compose.yml` 删除 `11434` 端口行；注释改为“28 个端口 / 23 个 server 块 / 17 条 stream”（等 Task 4 再降到 24/21/15）。
- `portal/html/index.html` 删除 `data-host="open-webui"`、`data-host="ollama"` 两行。
- `prometheus.yml` 的 `blackbox-http` 目标删除 `open-webui`、`ollama` 两行。
- `common/check-consistency.sh` 的 `PROTOCOL_ONLY` 去掉 `ollama`。
- `glseven-realm.json` 删除 `clientId: open-webui` 的对象（保留其它 client）。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-doc-consistency.sh && bash ci/scripts/test-exposure-config.sh && bash ci/scripts/test-sso-config.sh
docker compose --env-file .env.local.example -f apps/docker-compose.yml config -q
docker compose --env-file .env.local.example -f portal/docker-compose.yml config -q
```

Expected: 全 PASS。

- [ ] **Step 5: 改文档**

README：`33 个容器` → `31 个容器`、`32 个后端服务` → `30`；apps 行 `4` 服务 → `2`；hosts 清单删 `open-webui`、`ollama`；入口表删 2 行；SSO 矩阵删 Open WebUI 行；凭据轮换表删 open-webui secret；“已知平台限制”删 ollama GPU 条目。CLAUDE.md 同步 `31 个容器` 与 apps 描述。

- [ ] **Step 6: 全量静态校验并提交**

```bash
bash ci/scripts/test-doc-consistency.sh && bash common/check-consistency.sh --strict && git diff --check
git add -A && git commit -m "refactor(apps): 下线 ollama 与 open-webui"
```

---

## Task 3: 下线 apisix 与 etcd

**Files:**
- Modify: `platform/docker-compose.yml`、`infra/docker-compose.yml`、`portal/docker-compose.yml`、`portal/html/index.html`、`common/preflight.sh`、`.env.local.example`、`.env.sit.example`、`common/check-consistency.sh`、`observability/prometheus/conf/prometheus.yml`
- Delete: `platform/apisix/`、`portal/conf/conf.d/apisix.conf`、`portal/conf/stream-conf.d/etcd.conf`
- Test: `ci/scripts/test-exposure-config.sh`、`ci/scripts/test-doc-consistency.sh`
- Docs: `README.md`、`CLAUDE.md`

**Interfaces:**
- Produces: 容器 29、宿主端口 25、stream 16、server 块 21、hosts 21、Prometheus 12 job、blackbox TCP 5 目标；`PROFILE_REQUIRED_KEYS` 7 项。

- [ ] **Step 1: 改测试（会失败）**

`test-exposure-config.sh`：端口数 `28` → `25`；删除 3 处 `APISIX_ADMIN_KEY` 断言（config.yaml / platform compose / 注入）。
`test-doc-consistency.sh`：`31 个容器` → `29 个容器`，`23 个主机名` → `21 个主机名`。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-exposure-config.sh; bash ci/scripts/test-doc-consistency.sh
```

- [ ] **Step 3: 改配置与脚本**

- `platform/docker-compose.yml` 删 `apisix` 块；删除 `platform/apisix/`。
- `infra/docker-compose.yml` 删 `etcd` 块。
- 删除 `portal/conf/conf.d/apisix.conf`（2 server 块）、`portal/conf/stream-conf.d/etcd.conf`。
- `portal/docker-compose.yml` 删 `9080`、`9180`、`2379` 三行；注释改“25 个端口 / 21 个 server 块 / 16 条 stream”。
- `portal/html/index.html` 删 APISIX 卡片。
- `common/preflight.sh` 的 `PROFILE_REQUIRED_KEYS` 删 `APISIX_ADMIN_KEY`（8 → 7）。
- 两个 `.env.*.example` 删 `APISIX_ADMIN_KEY=` 行及“五个键/八个键”注释口径。
- `prometheus.yml` 删 `apisix`、`etcd` 两个 job；`blackbox-tcp` 目标删 `etcd`。
- `check-consistency.sh`：`PROTOCOL_ONLY` 删 `etcd`；`NO_CARD_OK` 改为 `elk`。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-exposure-config.sh && bash ci/scripts/test-doc-consistency.sh
docker compose --env-file .env.local.example -f platform/docker-compose.yml config -q
docker compose --env-file .env.local.example -f infra/docker-compose.yml config -q
```

- [ ] **Step 5: 改文档**

README：`31` → `29` 容器、`30` → `28` 后端；infra 8 → 7、platform 5 → 4；hosts 删 `apisix`、`etcd`；入口表删 APISIX、etcd 两行；端口 28 → 25、stream 17 → 16；“仅容器网络内”删 apisix 9091 与 etcd 2380；配置档案八键 → 七键；监控 14 → 12 job；“APISIX 3.18.0”小节与 etcd 风险段落删除/改写。CLAUDE.md 同步。

- [ ] **Step 6: 校验并提交**

```bash
bash common/check-consistency.sh --strict && git diff --check
git add -A && git commit -m "refactor(platform): 下线 apisix 与 etcd"
```

---

## Task 4: 监控减负（Logstash 下线 + filebeat 直写 ES + 降频去重）

**Files:**
- Modify: `observability/docker-compose.yml`、`observability/filebeat/conf/filebeat.yml`、`observability/prometheus/conf/prometheus.yml`、`portal/docker-compose.yml`、`ci/scripts/test-observability.sh`、`ci/scripts/test-readonly-mounts.sh`、`ci/scripts/test-resource-limits.sh`、`ci/scripts/test-exposure-config.sh`
- Delete: `observability/elk/logstash/config/02-beats-input.conf`、`03-json-filter.conf`、`portal/conf/stream-conf.d/elk.conf`

**Interfaces:**
- Produces: elk 只跑 ES+Kibana；filebeat 输出 `http://elk:9200`；端口 24、stream 15；Prometheus `scrape_interval: 30s`、保留 7d/5GB、blackbox 60s、目标 8 HTTP + 2 TCP。

- [ ] **Step 1: 改测试（会失败）**

`test-observability.sh`：retention 断言改 `7d` / `5GB`；删除 logstash filter 的 4 条断言；新增 `grep -Fq 'LOGSTASH_START: "0"' observability/docker-compose.yml`、`grep -Fq 'output.elasticsearch' filebeat.yml`、`grep -Fq 'script'`（processor）、blackbox 目标数断言（`probe` 列表 8 个 HTTP + 2 个 TCP）。
`test-readonly-mounts.sh`：删除 `03-json-filter.conf` 挂载断言。
`test-resource-limits.sh`：删除第 7、18 行 `LS_HEAP_SIZE` 断言。
`test-exposure-config.sh`：端口数 `25` → `24`。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-observability.sh; bash ci/scripts/test-exposure-config.sh
```

- [ ] **Step 3a: 改 ELK 容器与 Prometheus 保留期**

`observability/docker-compose.yml`：elk 的 `environment` 增 `LOGSTASH_START: "0"`、删 `LS_HEAP_SIZE`；删两个 logstash volume；Prometheus 参数改 `--storage.tsdb.retention.time=7d`、`--storage.tsdb.retention.size=5GB`；删除两个 logstash 配置文件。

- [ ] **Step 3b: filebeat 直写 ES 并迁移 level 解析**

`filebeat.yml`：`output.logstash` → `output.elasticsearch: { hosts: ["http://elk:9200"] }`；在 `processors` 末尾加 `script` processor（JS，复刻 level 提取：JSON 解析取 `level`/`severity`/`log.level`，纯文本正则匹配，最后转小写）。若 `script` 不可用，退化为 `decode_json_fields` + `lowercase` 并在文件头注释标注。

- [ ] **Step 3c: 抓取降频与探针去重**

`prometheus.yml`：`global.scrape_interval: 30s`；`blackbox-http`/`blackbox-tcp` 各加 `scrape_interval: 60s`；HTTP 目标只留 `nginx:8080`、`nexus3:8081`、`portainer:9000`、`php-ldap-admin:8080`、`xxl-job-admin:8080`、`adminer:8080`、`moontv:3000`、`iptv:1905`；TCP 只留 `kafka:9092`、`openldap:389`。

- [ ] **Step 3d: 移除 5044 入口**

`portal/docker-compose.yml` 删 `5044`；注释改“24 个端口 / 21 个 server 块 / 15 条 stream”；删除 `stream-conf.d/elk.conf`。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-observability.sh && bash ci/scripts/test-readonly-mounts.sh && bash ci/scripts/test-resource-limits.sh && bash ci/scripts/test-exposure-config.sh
docker compose --env-file .env.local.example -f observability/docker-compose.yml config -q
```

- [ ] **Step 5: 改文档**

README：日志接入改为“filebeat 直写 ES、5044 移除、level 由 filebeat 解析”；资源上限删 LS_HEAP_SIZE；监控 14 → 12 job、补 30s/60s 与 7d/5GB；端口 25 → 24、stream 16 → 15。CLAUDE.md 同步。

- [ ] **Step 6: 校验并提交**

```bash
bash common/check-consistency.sh --strict && git diff --check
git add -A && git commit -m "perf(observability): 关闭 Logstash 并降频抓取"
```

---

## Task 5: 管理台归位 + IP 全量重排

**Files:**
- Modify: `infra/docker-compose.yml`、`platform/docker-compose.yml`、`apps/docker-compose.yml`
- Move: `infra/env/mongo-express.env` → `platform/env/mongo-express.env`
- Test: `ci/scripts/test-devops-domain.sh`（扩为域布局/IP 断言）
- Docs: `README.md`

**Interfaces:**
- Produces: infra 5（mysql .1/redis .2/mongo .3/rabbitmq .4/kafka .5）；platform 6（nacos .1/xxl-job .2/nexus .3/portainer .4/adminer .5/mongo-express .6）；apps 2（moontv .1/iptv .2）。

- [ ] **Step 1: 改测试（会失败）**

`test-devops-domain.sh` 增加断言：`platform/docker-compose.yml` 含 `ipv4_address: 172.18.4.6`、`ipv4_address: 172.18.4.5`、`container_name: adminer`、`container_name: mongo-express`；`infra/docker-compose.yml` 含 `ipv4_address: 172.18.1.4`、`172.18.1.5` 且不含 `container_name: adminer`；`apps/docker-compose.yml` 含 `172.18.5.1`、`172.18.5.2`。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-devops-domain.sh
```

- [ ] **Step 3: 改配置**

- `infra/docker-compose.yml` 删除 adminer、mongo-express 两块；rabbitmq IP `.1.6` → `.1.4`，kafka `.1.7` → `.1.5`。
- `platform/docker-compose.yml` 增加 adminer（`.4.5`，无 env_file）与 mongo-express（`.4.6`，`env_file: - env/mongo-express.env`）；两者**不带 `depends_on`**，其余字段从 infra 原样搬。
- `git mv infra/env/mongo-express.env platform/env/mongo-express.env`。
- `apps/docker-compose.yml`：moontv `.5.3` → `.5.1`，iptv `.5.4` → `.5.2`。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-devops-domain.sh
docker compose --env-file .env.local.example -f infra/docker-compose.yml config -q
docker compose --env-file .env.local.example -f platform/docker-compose.yml config -q
docker compose --env-file .env.local.example -f apps/docker-compose.yml config -q
```

- [ ] **Step 5: 改文档**

README 域表：infra 7 → 5、platform 4 → 6、apps 2 并写明新 IP；新增“2026-12 迁移动”表：rabbitmq `.1.6→.1.4`、kafka `.1.7→.1.5`、adminer `.1.5→.4.5`、mongo-express `.1.4→.4.6`、moontv `.5.3→.5.1`、iptv `.5.4→.5.2`。

- [ ] **Step 6: 校验并提交**

```bash
bash common/check-consistency.sh --strict
git add -A && git commit -m "refactor(domains): 管理台归位 platform 并重排固定 IP"
```

---

## Task 6: devops 并入 platform（启动清单门控）

**Files:**
- Modify: `platform/docker-compose.yml`、`common/compose-list.sh`、`startup.sh`、`shutdown.sh`、`.gitlab-ci.yml`、`ci/scripts/test-compose-list.sh`、`ci/scripts/test-devops-domain.sh`、`ci/scripts/test-deploy-sit.sh`、`ci/scripts/test-compose-style.sh`、`ci/scripts/test-doc-consistency.sh`
- Delete: `devops/`
- Docs: `README.md`、`CLAUDE.md`、`AGENTS.md`、`docs/runbooks/sit-cicd-bootstrap.md`

**Interfaces:**
- Produces: `PLATFORM_SIT_ONLY_SERVICES=(gitlab gitlab-runner)`；platform 8 服务；6 个域；GitLab `.4.7`、runner `.4.8`；`SHUTDOWN_GROUPS` = `infra observability security platform apps portal`。

- [ ] **Step 1: 改测试（会失败）**

- `test-compose-list.sh`：删除 `COMPOSE_FILES_DEVOPS` 与 `profile_includes_devops` 的旧断言；断言 `PLATFORM_SIT_ONLY_SERVICES` 含两个服务、shutdown 顺序字符串为新值、`startup.sh` 含 `config --services` 与 `rm -sf gitlab gitlab-runner`、platform compose 不含 `profiles:`。
- `test-devops-domain.sh`：断言 gitlab/runner 在 `platform/docker-compose.yml`、IP `.4.7/.4.8`、`devops/` 不存在。
- `test-deploy-sit.sh`：`.gitlab-ci.yml` 路径断言改 `platform/docker-compose.yml`。
- `test-compose-style.sh`：`DOMAINS` 去掉 `devops`。
- `test-doc-consistency.sh`：`七域结构与启动时序` → `六域结构与启动时序`，删除 `| devops |` 断言。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-compose-list.sh; bash ci/scripts/test-devops-domain.sh; bash ci/scripts/test-doc-consistency.sh
```

- [ ] **Step 3: 搬服务与改脚本**

- `platform/docker-compose.yml`：补 `x-base` 锚点；从 `devops/docker-compose.yml` 原样搬 `gitlab`、`gitlab-runner` 两块（`extends: *base`），IP 改 `.4.7/.4.8`；删除 `devops/`。
- `common/compose-list.sh`：删除 `COMPOSE_FILES_DEVOPS`；保留 `profile_includes_devops()`；新增 `PLATFORM_SIT_ONLY_SERVICES=(gitlab gitlab-runner)`。
- `startup.sh`：删除 devops 启动块；`start_compose_group platform` 在非 sit 时先 `compose -f platform/docker-compose.yml rm -sf gitlab gitlab-runner`，再用 `compose -f platform/docker-compose.yml config --services` 减去 `PLATFORM_SIT_ONLY_SERVICES` 得到的清单 `up -d`；sit 时全量 `up -d`。
- `shutdown.sh`：`SHUTDOWN_GROUPS` 不再含 devops（`build_shutdown_groups` 去掉）。
- `.gitlab-ci.yml`：`deploy:sit` 跳过规则的 `changes` 改 `platform/docker-compose.yml`。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-compose-list.sh && bash ci/scripts/test-devops-domain.sh && bash ci/scripts/test-compose-style.sh && bash ci/scripts/test-deploy-sit.sh && bash ci/scripts/test-doc-consistency.sh
docker compose --env-file .env.local.example -f platform/docker-compose.yml config -q
```

- [ ] **Step 5: 改文档**

README：6 域表（devops 行并入 platform，标注 sit-only）；启动时序删 DEVOPS 批次、说明 GitLab 随 platform 在 DEFERRED 启动；`devops/docker-compose.yml` 路径全改 `platform/docker-compose.yml`；`.gitlab-ci.yml` 跳过规则说明。CLAUDE.md/AGENTS.md/runbook 同步。

- [ ] **Step 6: 校验并提交**

```bash
bash common/check-consistency.sh --strict
git add -A && git commit -m "refactor(platform): 将 GitLab 并入 platform 并改用启动清单门控"
```

---

## Task 7: 启动/停止脚本的迁移清理 + runner 指向 portal

**Files:**
- Modify: `startup.sh`、`shutdown.sh`、`ci/scripts/test-compose-list.sh`、`docs/runbooks/sit-cicd-bootstrap.md`、`README.md`

**Interfaces:**
- Consumes: Task 5 的 IP 重排、Task 6 的 `PLATFORM_SIT_ONLY_SERVICES`
- Produces: `cleanup_legacy_containers()`（startup 与 shutdown 共用逻辑）；`up -d` 带 `--remove-orphans`。

- [ ] **Step 1: 改测试（会失败）**

`test-compose-list.sh` 增加断言：`startup.sh` 含 `--remove-orphans`、含 `docker compose` 的 `com.docker.compose.project` 标签判定、含 `apisix`/`etcd`/`ollama`/`open-webui` 清理；runbook 含 `172.18.6.1`。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-compose-list.sh
```

- [ ] **Step 3: 实现清理**

- `startup.sh`：preflight 之后、BASE 之前调用 `cleanup_legacy_containers`：
  - `adminer`、`mongo-express`：`docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}'` 为 `infra` 时 `docker rm -f`。
  - `gitlab`、`gitlab-runner`：project 标签为 `devops` 时 `docker rm -f`。
  - `apisix`、`etcd`、`ollama`、`open-webui`：存在即 `docker rm -f`。
  - 全部忽略不存在/已删的报错。
- `startup.sh` 的 `up -d` 加 `--remove-orphans`。
- `shutdown.sh`：`down` 之后调用同一清理（旧 project 容器不在任何现存 compose 文件里）。
- runbook：三处 `172.18.7.1` → `172.18.6.1`；补“存量 `$DOCKER_VOLUME/gitlab-runner/config/config.toml` 手工改 `extra_hosts`”。
- README：补旧容器手工清理命令兜底。

- [ ] **Step 4: 运行测试**

```bash
bash ci/scripts/test-compose-list.sh
```

- [ ] **Step 5: 提交**

```bash
bash common/check-consistency.sh --strict
git add -A && git commit -m "fix(startup): 增加旧容器交接清理并让 runner 指向 portal"
```

---

## Task 8: GitLab 配置外置（gitlab.rb）

**Files:**
- Create: `platform/gitlab/gitlab.rb`、`platform/env/gitlab.env`
- Modify: `platform/docker-compose.yml`、`.gitlab-ci.yml`、`ci/scripts/test-compose-style.sh`、`ci/scripts/test-readonly-mounts.sh`、`ci/scripts/test-sso-config.sh`、`README.md`、`docs/runbooks/sit-cicd-bootstrap.md`

**Interfaces:**
- Produces: `GITLAB_OMNIBUS_CONFIG` 不再出现在 compose；`gitlab.rb` 只读挂载；`GITLAB_OIDC_SECRET` 在 env 文件；CI 跳过规则同时匹配 `platform/gitlab/gitlab.rb`。

- [ ] **Step 1: 改测试（会失败）**

- `test-compose-style.sh`：断言 `! grep -q 'GITLAB_OMNIBUS_CONFIG' platform/docker-compose.yml` 且 `platform/gitlab/gitlab.rb` 存在。
- `test-readonly-mounts.sh`：加 `./gitlab/gitlab.rb:/etc/gitlab/gitlab.rb:ro`。
- `test-sso-config.sh`：GitLab OIDC 断言的目标文件从 compose 改为 `platform/gitlab/gitlab.rb`；secret 断言改 `platform/env/gitlab.env` 的 `GITLAB_OIDC_SECRET`。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-compose-style.sh; bash ci/scripts/test-sso-config.sh
```

- [ ] **Step 3: 外置配置**

- 把 compose 里 `GITLAB_OMNIBUS_CONFIG` 的 45 行内容原样搬进 `platform/gitlab/gitlab.rb`；OIDC `secret` 改 `ENV['GITLAB_OIDC_SECRET']`。
- `platform/env/gitlab.env` 写 `GITLAB_OIDC_SECRET=6c1af1f290c7b3747c0589a64759fe27`（与 realm JSON 一致，带 WARNING 注释）。
- compose 删除 `GITLAB_OMNIBUS_CONFIG`，增挂载 `./gitlab/gitlab.rb:/etc/gitlab/gitlab.rb:ro`（排在 `${DOCKER_VOLUME}/gitlab/config:/etc/gitlab` 之后）。
- `.gitlab-ci.yml` 的 `changes` 增加 `platform/gitlab/gitlab.rb`。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-compose-style.sh && bash ci/scripts/test-readonly-mounts.sh && bash ci/scripts/test-sso-config.sh
docker compose --env-file .env.local.example -f platform/docker-compose.yml config -q
```

- [ ] **Step 5: 改文档**

README 凭据轮换表：gitlab secret 位置改 `platform/env/gitlab.env`；runbook 补“改 `gitlab.rb` 后 `docker exec gitlab gitlab-ctl reconfigure`”。

- [ ] **Step 6: 提交**

```bash
git add -A && git commit -m "refactor(gitlab): 配置外置到 gitlab.rb"
```

---

## Task 9: Redis 配置外置（redis.conf）

**Files:**
- Create: `infra/redis/redis.conf`
- Modify: `infra/docker-compose.yml`、`ci/scripts/test-resource-limits.sh`、`ci/scripts/test-readonly-mounts.sh`

**Interfaces:**
- Produces: `command: redis-server /usr/local/etc/redis/redis.conf --requirepass ${REDIS_PASSWORD}`；`redis.conf` 含 `appendonly yes`、`maxmemory 256mb`、`maxmemory-policy allkeys-lru`、`dir /data`。

- [ ] **Step 1: 改测试（会失败）**

`test-resource-limits.sh`：`--maxmemory`/`allkeys-lru` 断言改到 `infra/redis/redis.conf`；删除渲染后 maxmemory 的 3 条断言（改为 `grep -Fq 'redis.conf'` 渲染断言）。
`test-readonly-mounts.sh`：加 `./redis/redis.conf:/usr/local/etc/redis/redis.conf:ro`。

- [ ] **Step 2: 运行确认失败**

```bash
bash ci/scripts/test-resource-limits.sh
```

- [ ] **Step 3: 外置配置**

写 `infra/redis/redis.conf`（内容见上）；compose 的 redis `command` 改为 `redis-server /usr/local/etc/redis/redis.conf --requirepass ${REDIS_PASSWORD}`，增挂载 `./redis/redis.conf:/usr/local/etc/redis/redis.conf:ro`。

- [ ] **Step 4: 运行测试与渲染**

```bash
bash ci/scripts/test-resource-limits.sh && bash ci/scripts/test-readonly-mounts.sh
docker compose --env-file .env.local.example -f infra/docker-compose.yml config -q
```

- [ ] **Step 5: 提交**

```bash
git add -A && git commit -m "refactor(redis): 运行参数外置到 redis.conf"
```

---

## Task 10: 文档收尾与全量验证

**Files:**
- Modify: `README.md`、`CLAUDE.md`、`AGENTS.md`、`skills/glseven-env/references/endpoints.md`、`security/keycloak/README.md`

- [ ] **Step 1: 收尾文档**

- README：核对 29 容器 / 6 域 / 24 端口 / 15 stream / 21 server 块 / 21 hosts / 12 Prometheus job / 10 blackbox 目标；删除所有 etcd、APISIX、Ollama、Open WebUI、devops 域的残留句；迁移表补全 IP。
- CLAUDE.md / AGENTS.md：域数、容器数、端口数、启动批次、路径。
- `skills/glseven-env/references/endpoints.md`：删 etcd、Ollama、Open WebUI、APISIX 行。
- `security/keycloak/README.md`：删 open-webui client 说明。
- 全仓 grep 残留：`grep -rn 'devops/\|apisix\|etcd\|ollama\|open-webui' --include='*.md' --include='*.sh' --include='*.yml' .`，除历史 `docs/superpowers/specs|plans` 外应仅剩“已下线”说明。

- [ ] **Step 2: 全量静态验证**

```bash
while IFS= read -r -d '' f; do bash -n "$f"; done < <(git ls-files -z '*.sh')
for t in ci/scripts/test-*.sh; do echo "== $t"; bash "$t"; done
for f in */docker-compose.yml; do docker compose --env-file .env.local.example -f "$f" config -q; done
bash common/check-consistency.sh --strict
git diff --check
```

Expected: 全部通过。

- [ ] **Step 3: 运行时验证（sit 宿主，人工）**

- `bash shutdown.sh --profile sit` → `bash startup.sh --profile sit`；确认 29 个容器、6 个 project、无 devops。
- `docker exec filebeat filebeat test output` 成功；Kibana 按 `container.name`/`level` 过滤。
- `docker exec redis redis-cli -a "$REDIS_PASSWORD" CONFIG GET maxmemory` = `268435456`。
- `docker exec gitlab gitlab-ctl reconfigure` 成功；SSO 登录可用。
- runner 作业 `getent hosts gitlab.glseven.local` 解析到 `172.18.6.1`。
- `ss -ltn` 无 5044/9080/9180/2379/11434。

- [ ] **Step 4: 提交**

```bash
git add -A && git commit -m "docs: 同步栈精简后的结构、端口与迁移说明"
```
