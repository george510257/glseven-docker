# glseven-docker 全量升级与安全债清理实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把 29 个镜像全部升到上游最新（含大版本），把所有 tracked 明文凭据收口到 gitignored profile / 运行时生成文件，并在 `192.168.31.100` 按维护窗口完成重建升级与验证。

**Architecture:** 先做“凭证单一来源 + preflight 告警 + 运行时模板渲染”基础设施，再分批升级各域镜像与适配配置（OpenLDAP v2 重写、xxl-job 3.5 schema/properties 等），最后同步文档/技能并生成 runbook 在宿主执行（数据卷按 owner 决定全新重建）。

**Tech Stack:** Docker Compose v2、Bash（兼容 macOS Bash 3.2）、现有 `ci/scripts/test-*.sh` 测试框架、`ci/validate.sh`。

**Spec:** `docs/superpowers/specs/2026-12-27-upgrade-latest-design.md`

## Global Constraints

- 仅 bash / Docker Compose v2；脚本兼容 macOS Bash 3.2（不用关联数组、`mapfile`、`${var,,}`、GNU-only 用法）。
- 口令值保留现有默认值不轮换（仅写入宿主 gitignored `.env.sit`/`.env.local`）；tracked 文件不得残留明文凭据；`.example` 的凭据值用占位符 `CHANGE_ME`。
- `env_file` 不参与 Compose 插值：需要 profile 的变量必须在 compose `environment:` 中以 `${VAR:?}` 显式注入（覆盖 env_file）或由运行时渲染文件提供。
- 保留 compose 中 `${VAR:-弱默认}` fallback（由 preflight 告警覆盖）；不改已否决项（TLS、Alertmanager、硬资源限制、APISIX 等）。
- 目标版本：mysql 26.10.0、redis 8.12.2、mongo 9.0.9、rabbitmq 4.4.2-management、kafka 4.4.0、prometheus v3.17.0、grafana 13.4.1、node-exporter v1.13.1、cadvisor `ghcr.io/google/cadvisor:v0.62.0`、mysqld-exporter v0.21.0、redis_exporter v1.100.0、mongodb_exporter 0.56.0、blackbox-exporter v0.30.0、filebeat 9.6.0（不兼容则 9.5.9）、sebp/elk 9.5.9、openldap 2.6.15、phpldapadmin 2.3.13、keycloak 26.8.4、nacos v3.3.1、xxl-job-admin 3.5.0、nexus3 3.99.2、portainer 2.45.6、adminer 6.3.2、gitlab 19.7.0-ce.0、gitlab-runner v19.7.0、iptv 5.30.0、nginx 1.30.9；mongo-express 1.0.2、moontv v100.1.3 不变。
- 执行主机 `192.168.31.100`；升级期间不自动 `deploy-sit`（改动 `platform/docker-compose.yml` 的提交按现有规则跳过，宿主手动执行 `startup.sh --profile sit`）。
- 每个任务结束运行 `bash ci/validate.sh` 必须通过（需 Docker CLI 时按现有 CI 方式）；commit 信息按 Conventional Commits，中文/英文均可，与仓库历史一致。

## Review Focus

1. 宿主 `.env.sit` 缺少新必填键，或口令含 `$ & / @ : # %` 等字符：`${VAR:?}` 启动拒绝、sed 渲染替换错位、URL 拼接错 → 渲染函数测试（Task 2）与宿主 profile 更新步骤（Task 14）。
2. 生成文件权限/属主与容器运行用户不匹配（rabbitmq 999、keycloak 1000、mysqld-exporter 65534）导致容器读不到配置 → 渲染测试断言 mode 600/目录 700，宿主启动日志验证（Task 14）。
3. Bash 3.2 / macOS 兼容：新脚本与测试只用 POSIX/3.2 语法，`chown` 等失败时按仓库既有 `2>/dev/null || echo WARN` 处理 → 各任务测试在无 GNU 工具时仍通过。
4. tracked 明文清理不彻底（残留于 env/模板/README/skills/注释）或模板仍挂载 tracked 路径导致容器读到 `${...}` 占位符 → 凭据扫描测试（Task 3–6）+ 渲染/挂载测试。
5. `ci/validate.sh` 使用临时 `.env.local.example` 渲染 compose config：新必填变量必须在 `.env.local.example` 中以占位值存在，否则后续任务的 validate 失败 → Task 1 同步两个 example。

---

### Task 1: profile 键扩展与 preflight 安全告警

**Files:**
- Modify: `.env.local.example`、`.env.sit.example`、`common/preflight.sh`（`PROFILE_REQUIRED_KEYS` 41-49、`ensure_profile_file` 82-101）
- Create: `ci/scripts/test-preflight-security.sh`

**Interfaces:**
- 产出：`PROFILE_REQUIRED_KEYS` 新增键（后续任务与 runbook 依赖）；函数 `warn_insecure_profile()`（无参，读 `$PROFILE_FILE`，`SECURITY_STRICT=1` 时 exit 1）。
- 新增键：`MYSQL_ROOT_PASSWORD`、`MYSQL_XXL_PASSWORD`、`MYSQL_NACOS_PASSWORD`、`MYSQL_KEYCLOAK_PASSWORD`、`MYSQL_EXPORTER_PASSWORD`、`MONGO_ROOT_USERNAME`、`MONGO_ROOT_PASSWORD`、`MONGO_EXPRESS_USERNAME`、`MONGO_EXPRESS_PASSWORD`、`RABBITMQ_DEFAULT_USER`、`RABBITMQ_DEFAULT_PASS`、`LDAP_ADMIN_PASSWORD`、`LDAP_ADMIN_PASSWORD_HASH`、`NACOS_SERVICE_PASSWORD`、`NACOS_AUTH_TOKEN`、`NACOS_AUTH_IDENTITY_KEY`、`NACOS_AUTH_IDENTITY_VALUE`、`PHPLDAPADMIN_APP_KEY`、`MOONTV_USERNAME`、`MOONTV_PASSWORD`、`KEYCLOAK_CLIENT_SECRET_GRAFANA`、`KEYCLOAK_CLIENT_SECRET_GITLAB`、`KEYCLOAK_CLIENT_SECRET_PORTAINER`。

- [ ] **Step 1: 写失败测试** `ci/scripts/test-preflight-security.sh`（按 `test-profile.sh` 风格：`set -euo pipefail`、ROOT、`fail()`、`mktemp -d`+trap、结束打印 `preflight security tests: OK`）
  - 断言 `PROFILE_REQUIRED_KEYS` 含上述全部新键；
  - 临时 profile：`PORT_BIND_IP=0.0.0.0` + `REDIS_PASSWORD=glseven_redis_2024` + `MYSQL_ROOT_PASSWORD=root`，`PROFILE_FILE=$tmp/.env.sit`，子 shell 捕获 `warn_insecure_profile` 输出：必须含 `WARN:`、`PORT_BIND_IP`、`REDIS_PASSWORD`、`MYSQL_ROOT_PASSWORD`，且**不含** `glseven_redis_2024`、`=root` 这类值文本；
  - `SECURITY_STRICT=1 warn_insecure_profile` 必须非零退出；
  - 强口令 + `PORT_BIND_IP=127.0.0.1` 的 profile 输出不得含 `WARN:`；
  - `ensure_profile_file` 对有弱口令但键齐全的 profile 仍返回 0（只告警不阻断）。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-preflight-security.sh` → FAIL（函数/键不存在）。
- [ ] **Step 3: 修改 `.env.local.example` / `.env.sit.example`**：加入全部新键（凭据类值写 `CHANGE_ME`；`LDAP_ADMIN_PASSWORD_HASH={SSHA}CHANGE_ME`；`MONGO_ROOT_USERNAME=root`、`RABBITMQ_DEFAULT_USER=admin`、`MOONTV_USERNAME=admin`、`MONGO_EXPRESS_USERNAME=admin`、`NACOS_AUTH_IDENTITY_KEY=glseven-nacos-identity` 这类非敏感默认可保留）；同时把既有凭据示例值（`REDIS_PASSWORD`、`GRAFANA_ADMIN_PASSWORD`、`XXL_JOB_ACCESS_TOKEN`、`KEYCLOAK_ADMIN_PASSWORD`）改为 `CHANGE_ME`（保留键名；如现有测试依赖旧值，随之更新断言）。
- [ ] **Step 4: 修改 `common/preflight.sh`**
  - `PROFILE_REQUIRED_KEYS` 追加新键（`XXL_JOB_ACCESS_TOKEN` 暂保留，Task 12 移除）；
  - 新增 `warn_insecure_profile()`：用 `grep -qE "^[[:space:]]*(export[[:space:]]+)?KEY="` 判断（不要 `source`、不打印值）；WARN 项：`PORT_BIND_IP` ∈ {`0.0.0.0`, `::`} 提示“portal 将向所有网卡发布 24 个宿主端口”；弱口令键值对表：`REDIS_PASSWORD=glseven_redis_2024`、`GRAFANA_ADMIN_PASSWORD=admin`、`XXL_JOB_ACCESS_TOKEN=default_token`、`KEYCLOAK_ADMIN_PASSWORD=glseven_keycloak_2026`、`MYSQL_ROOT_PASSWORD=root`、`MYSQL_XXL_PASSWORD=xxl_job`、`MYSQL_NACOS_PASSWORD=nacos`、`MYSQL_KEYCLOAK_PASSWORD=keycloak`、`MYSQL_EXPORTER_PASSWORD=exporter`、`MONGO_ROOT_PASSWORD=root`、`MONGO_EXPRESS_PASSWORD=admin`、`RABBITMQ_DEFAULT_PASS=admin`、`LDAP_ADMIN_PASSWORD=admin`、`NACOS_SERVICE_PASSWORD=nacos`、`MOONTV_PASSWORD=admin` → 逐 key 输出 `WARN: <KEY> uses an insecure default value in $PROFILE_FILE`（只打 key 名）；tracked 明文扫描清单（`infra/env/mysql.env`、`infra/env/mongo.env`、`infra/env/rabbitmq.env`、`security/env/openldap.env`、`security/env/phpldapadmin.env`、`security/env/keycloak.env`、`platform/env/nacos.env`、`platform/env/mongo-express.env`、`platform/env/gitlab.env`、`apps/env/moontv.env`、`observability/mysqld-exporter/conf/my.cnf`、`infra/rabbitmq/conf.d/10-ldap.conf`、`security/keycloak/import/glseven-realm.json`、`observability/grafana/conf/config/grafana.ini`、`security/openldap/bootstrap/admin-entry.ldif`）对存在文件 `grep -qE '(PASSWORD|SECRET|TOKEN|APP_KEY|client_secret|userPassword|password|bindCredential).*='` 命中后 `WARN:` 列文件名（Task 3-6 改完后此扫描应静默）；`SECURITY_STRICT=1` 时只要有任何 WARN 则 `exit 1`；
  - 在 `ensure_profile_file` 末尾（chmod 之后）调用 `warn_insecure_profile`；保持 `Hint: append ... do not overwrite` 文案不变。
- [ ] **Step 5: 运行通过**：`bash ci/scripts/test-preflight-security.sh` PASS；`bash common/check-consistency.sh --strict` 通过。
- [ ] **Step 6: Commit**：`git add .env.local.example .env.sit.example common/preflight.sh ci/scripts/test-preflight-security.sh && git commit -m "feat(security): add profile keys and insecure-profile preflight warnings"`

---

### Task 2: 运行时配置渲染机制

**Files:**
- Create: `common/runtime-config.sh`、`ci/scripts/test-runtime-config.sh`
- Modify: `startup.sh`（加载并调用渲染）

**Interfaces:**
- 产出（后续任务依赖）：
  - `profile_value <KEY>`：从 `$PROFILE_FILE` 读取 `KEY=` 对应值（去首尾引号），缺失/空返回非零；
  - `render_template <SRC> <DST>`：把 `<SRC>` 中 `${KEY}` 用 `profile_value KEY` 替换写出 `<DST>`（正确转义 `& / \` 等 sed 特殊字符），若结果仍含未解析的 `${...}` 则报错；
  - `render_runtime_config`：遍历数组 `RUNTIME_RENDER_ITEMS`（每项一行 `SRC_RELPATH|DST_ABS_PATH|OWNER:GROUP|MODE`，后续任务追加条目），在 `$SCRIPT_DIR` 下解析源路径，创建 `$DOCKER_VOLUME/runtime`（700）与子目录，渲染文件并 `chmod 600`、尽力 `chown OWNER:GROUP 2>/dev/null || true`；
  - `RUNTIME_RENDER_ITEMS=()` 初始为空数组定义在 `common/runtime-config.sh`。
- 约定：渲染输出目录 `${DOCKER_VOLUME}/runtime/<component>/`；`PROFILE_FILE`、`DOCKER_VOLUME`、`SCRIPT_DIR` 已 export（与 `startup.sh` 现有变量一致）。

- [ ] **Step 1: 写失败测试** `ci/scripts/test-runtime-config.sh`：临时 profile 含 `FOO=s3cr3t&x/y`、带引号值 `BAR="a b"`；断言 `profile_value FOO` 原样输出、缺失键非零退出；临时模板 `password = ${FOO}` 渲染后等于 `password = s3cr3t&x/y` 且不含 `${`；模板含 `${MISSING}` 时 `render_template` 非零退出；`DOCKER_VOLUME=$tmp/vol` 时 `render_runtime_config` 创建 `$tmp/vol/runtime` 且权限 700；不依赖 `chown` 成功（非 root 环境不得失败）；结束打印 `runtime config tests: OK`。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-runtime-config.sh` → FAIL。
- [ ] **Step 3: 实现 `common/runtime-config.sh`**（Bash 3.2：用 `while IFS='|' read -r src dst owner mode` 读 items；`sed` 转义函数处理 `\ & /`；不使用关联数组/`mapfile`）。
- [ ] **Step 4: 接入 `startup.sh`**：在 `load preflight`（约 55 行）之后 `source "$SCRIPT_DIR/common/runtime-config.sh"`；在目录准备循环结束（约 180 行）之后、创建网络（183 行）之前调用 `render_runtime_config`。
- [ ] **Step 5: 运行通过**：`bash ci/scripts/test-runtime-config.sh` PASS；`bash -n startup.sh common/runtime-config.sh` 通过。
- [ ] **Step 6: Commit**：`git add common/runtime-config.sh startup.sh ci/scripts/test-runtime-config.sh && git commit -m "feat(security): add runtime config renderer for profile-backed templates"`

---

### Task 3: infra 凭据收口（mysql init 脚本、mongo、rabbitmq、redis、LDAP 模板）

**Files:**
- Create: `infra/mysql/docker-entrypoint-initdb.d/10-create-users.sh`；Rename: `infra/rabbitmq/conf.d/10-ldap.conf` → `infra/rabbitmq/conf.d/10-ldap.conf.tmpl`
- Delete: `infra/mysql/docker-entrypoint-initdb.d/init.sql`
- Modify: `infra/docker-compose.yml`、`infra/env/mysql.env`、`infra/env/mongo.env`、`infra/env/rabbitmq.env`、`common/runtime-config.sh`（追加 `RUNTIME_RENDER_ITEMS`）
- Test: `ci/scripts/test-credential-config.sh`（新建，供后续任务追加断言）

**Interfaces:**
- Consumes：Task 1 profile 键、Task 2 `render_template`/`render_runtime_config`/`RUNTIME_RENDER_ITEMS`。
- 产出：渲染条目 `infra/rabbitmq/conf.d/10-ldap.conf.tmpl|${DOCKER_VOLUME}/runtime/rabbitmq/10-ldap.conf|999:999`。

- [ ] **Step 1: 写失败测试** `ci/scripts/test-credential-config.sh`（风格同上；结束打印 `credential config tests: OK`）
  - tracked 文件不含明文：`infra/env/mysql.env`、`infra/env/mongo.env`、`infra/env/rabbitmq.env` 不得有 `PASSWORD=`/`PASS=` 非空行；`infra/mysql/docker-entrypoint-initdb.d/init.sql` 不存在且 `10-create-users.sh` 存在并可执行；`infra/rabbitmq/conf.d/10-ldap.conf` 不存在、`.tmpl` 存在且含 `${LDAP_ADMIN_PASSWORD}`；
  - `infra/docker-compose.yml` 含 `MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD:?`、`MYSQL_XXL_PASSWORD`、`MYSQL_NACOS_PASSWORD`、`MYSQL_KEYCLOAK_PASSWORD`、`MYSQL_EXPORTER_PASSWORD`、`MONGO_INITDB_ROOT_USERNAME: ${MONGO_ROOT_USERNAME:?`、`MONGO_INITDB_ROOT_PASSWORD: ${MONGO_ROOT_PASSWORD:?`、`RABBITMQ_DEFAULT_USER: ${RABBITMQ_DEFAULT_USER:?`、`RABBITMQ_DEFAULT_PASS: ${RABBITMQ_DEFAULT_PASS:?`、`REDISCLI_AUTH` 且不再有 `redis-cli -a`；rabbitmq 挂载为 `${DOCKER_VOLUME}/runtime/rabbitmq/10-ldap.conf:/etc/rabbitmq/conf.d/10-ldap.conf:ro`；
  - 渲染冒烟：临时 `PROFILE_FILE`（含全部 Task 1 键值）、`DOCKER_VOLUME=$tmp/vol`，source `common/runtime-config.sh` 后调用 `render_runtime_config`，断言 `$tmp/vol/runtime/rabbitmq/10-ldap.conf` 含 `auth_ldap.other_bind.password = <temp LDAP_ADMIN_PASSWORD>` 且不含 `${`、权限 600。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-credential-config.sh` → FAIL。
- [ ] **Step 3: 实现**
  - `10-create-users.sh`：`#!/usr/bin/env bash` + `set -euo pipefail`；从环境读取 `MYSQL_ROOT_PASSWORD/MYSQL_XXL_PASSWORD/MYSQL_NACOS_PASSWORD/MYSQL_KEYCLOAK_PASSWORD/MYSQL_EXPORTER_PASSWORD`；用 `mysql -uroot -p"$MYSQL_ROOT_PASSWORD"` 建库/建用户/授权，与旧 `init.sql`（4/10/16/20 行）等价：`xxl_job`、`nacos`、`keycloak` 用户与库、`exporter` 用户（按旧文件实际 grants 复制）；`chmod +x`；删除 `init.sql`。
  - `infra/docker-compose.yml` mysql：`environment:` 注入 5 个 `MYSQL_*`（`${VAR:?}`）；mongo：`environment:` 注入 `MONGO_INITDB_ROOT_USERNAME/PASSWORD`；rabbitmq：`environment:` 注入 `RABBITMQ_DEFAULT_USER/PASS`；redis：`environment:` 加 `REDISCLI_AUTH: ${REDIS_PASSWORD:-glseven_redis_2024}`，healthcheck 改 `redis-cli ping | grep -q PONG`；rabbitmq LDAP volume 改 runtime 路径（`:84`）。
  - env 文件只删敏感行（保留其余非敏感键/注释，更新 WARNING 文案指向 profile）。
  - `10-ldap.conf.tmpl`：第 14 行改 `auth_ldap.other_bind.password = ${LDAP_ADMIN_PASSWORD}`，第 1 行注释去掉 `admin/admin123`；`runtime-config.sh` 追加渲染条目（owner `999:999`）。
- [ ] **Step 4: 运行通过**：`bash ci/scripts/test-credential-config.sh`、`bash ci/scripts/test-runtime-config.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 5: Commit**：`git add -A infra ci/scripts/test-credential-config.sh common/runtime-config.sh && git commit -m "feat(security): move infra credentials to profile and render rabbitmq LDAP config"`

---

### Task 4: observability / platform 凭据收口

**Files:**
- Rename: `observability/mysqld-exporter/conf/my.cnf` → `.tmpl`；`observability/grafana/conf/config/grafana.ini` 删 `client_secret` 行
- Modify: `observability/docker-compose.yml`、`platform/docker-compose.yml`、`platform/env/mongo-express.env`、`platform/env/nacos.env`、`platform/env/gitlab.env`、`platform/xxl-job-admin/application.properties`、`common/runtime-config.sh`
- Test: `ci/scripts/test-credential-config.sh`（追加断言）

**Interfaces:**
- Consumes：Task 1 键（`MONGO_ROOT_*`、`MONGO_EXPRESS_*`、`NACOS_*`、`MYSQL_EXPORTER_PASSWORD`、`MYSQL_XXL_PASSWORD`、`KEYCLOAK_CLIENT_SECRET_GRAFANA`、`KEYCLOAK_CLIENT_SECRET_GITLAB`）、Task 2 渲染。
- 产出：渲染条目 `observability/mysqld-exporter/conf/my.cnf.tmpl|${DOCKER_VOLUME}/runtime/mysqld-exporter/my.cnf|65534:65534`。

- [ ] **Step 1: 追加失败断言到 `test-credential-config.sh`**
  - `observability/docker-compose.yml`：grafana 含 `GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET: ${KEYCLOAK_CLIENT_SECRET_GRAFANA:?`；mongodb-exporter 不再含 `root:root`，含 `MONGODB_URI: "mongodb://${MONGO_ROOT_USERNAME:?}:${MONGO_ROOT_PASSWORD:?}@mongo:27017"`；mysqld-exporter 挂载 `${DOCKER_VOLUME}/runtime/mysqld-exporter/my.cnf:/etc/mysqld-exporter/my.cnf:ro`；`grafana.ini` 不含 `client_secret`；`my.cnf` 原文件不存在、`.tmpl` 含 `password=${MYSQL_EXPORTER_PASSWORD}`；
  - `platform/docker-compose.yml`：mongo-express 含 4 个 `ME_CONFIG_*` 环境注入；nacos 含 `MYSQL_SERVICE_PASSWORD: ${NACOS_SERVICE_PASSWORD:?}`、`NACOS_AUTH_TOKEN: ${NACOS_AUTH_TOKEN:?}`、`NACOS_AUTH_IDENTITY_KEY`、`NACOS_AUTH_IDENTITY_VALUE`；gitlab 含 `GITLAB_OIDC_SECRET: ${KEYCLOAK_CLIENT_SECRET_GITLAB:?`；xxl-job-admin 含 `XXL_DB_PASSWORD: ${MYSQL_XXL_PASSWORD:?`；
  - `platform/env/*.env` 不再含上述明文键；`application.properties` 含 `spring.datasource.password=${XXL_DB_PASSWORD}`；
  - 渲染冒烟断言生成的 `mysqld-exporter/my.cnf` 含 `password=<temp MYSQL_EXPORTER_PASSWORD>`。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-credential-config.sh` → FAIL。
- [ ] **Step 3: 实现**（按 Step 1 清单逐文件改；留意 `grafana.ini` 对应 section 确认 `[auth.generic_oauth]`，env 变量名按 Grafana 官方映射；xxl-job 的 `XXL_JOB_ACCESS_TOKEN` 行本任务保留不动，Task 12 处理；mongo-express healthcheck 的 `$$ME_CONFIG_*` 依赖 compose environment，保持）。
- [ ] **Step 4: 运行通过**：`bash ci/scripts/test-credential-config.sh`、`bash ci/validate.sh` PASS（同步修正现有 `test-exposure-config.sh` 等受影响的注入断言）。
- [ ] **Step 5: Commit**：`git add -A observability platform common/runtime-config.sh ci/scripts/test-credential-config.sh && git commit -m "feat(security): move observability and platform credentials to profile"`

---

### Task 5: security 凭据收口（openldap v1 过渡、phpLDAPadmin、keycloak、realm 模板）

**Files:**
- Rename: `security/keycloak/import/glseven-realm.json` → `.tmpl`
- Modify: `security/docker-compose.yml`、`security/env/openldap.env`、`security/env/phpldapadmin.env`、`security/env/keycloak.env`、`common/runtime-config.sh`
- Test: `ci/scripts/test-credential-config.sh`（追加）

**Interfaces:**
- Consumes：`LDAP_ADMIN_PASSWORD`、`PHPLDAPADMIN_APP_KEY`、`MYSQL_KEYCLOAK_PASSWORD`、`KEYCLOAK_CLIENT_SECRET_GRAFANA/GITLAB/PORTAINER`。
- 产出：渲染条目 `security/keycloak/import/glseven-realm.json.tmpl|${DOCKER_VOLUME}/runtime/keycloak/glseven-realm.json|1000:1000`。

- [ ] **Step 1: 追加失败断言**
  - `security/env/openldap.env` 无 `LDAP_ADMIN_PASSWORD=`；compose openldap 含 `LDAP_ADMIN_PASSWORD: ${LDAP_ADMIN_PASSWORD:?`；
  - `security/env/phpldapadmin.env` 无 `LDAP_PASSWORD=`/`APP_KEY=`；compose php-ldap-admin 含 `LDAP_PASSWORD: ${LDAP_ADMIN_PASSWORD:?`、`APP_KEY: ${PHPLDAPADMIN_APP_KEY:?`；
  - `security/env/keycloak.env` 无 `KC_DB_PASSWORD=`；compose keycloak 含 `KC_DB_PASSWORD: ${MYSQL_KEYCLOAK_PASSWORD:?`；
  - `security/keycloak/import/glseven-realm.json` 原文件不存在；`.tmpl` 含 `${KEYCLOAK_CLIENT_SECRET_GRAFANA}`、`${KEYCLOAK_CLIENT_SECRET_GITLAB}`、`${KEYCLOAK_CLIENT_SECRET_PORTAINER}`、`${LDAP_ADMIN_PASSWORD}` 且不含原 3 个 secret 字面量与 `"bindCredential": ["admin"]`；keycloak 挂载 `${DOCKER_VOLUME}/runtime/keycloak/glseven-realm.json:/opt/keycloak/data/import/glseven-realm.json:ro`；
  - 渲染冒烟断言生成 realm 文件占位符全部替换、无 `${`。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-credential-config.sh` → FAIL。
- [ ] **Step 3: 实现**（按清单逐文件改；realm 模板只替换 4 处敏感值，其余 JSON 结构不变；注意 sed 转义已由 `render_template` 处理）。
- [ ] **Step 4: 运行通过**：`bash ci/scripts/test-credential-config.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 5: Commit**：`git add -A security common/runtime-config.sh ci/scripts/test-credential-config.sh && git commit -m "feat(security): move security-domain credentials to profile and template keycloak realm"`

---

### Task 6: apps 凭据收口 + skills/.omc 约定 + 明文残留总扫描

**Files:**
- Modify: `apps/docker-compose.yml`、`apps/env/moontv.env`、`skills/glseven-env/SKILL.md`、`skills/glseven-env/references/endpoints.md`、`skills/glseven-env/references/connect-recipes.md`（如需）、`.omc/skills/glseven-docker-ops/SKILL.md`
- Test: `ci/scripts/test-credential-config.sh`、`ci/scripts/test-skills.sh`

**Interfaces:**
- Consumes：`MOONTV_USERNAME`、`MOONTV_PASSWORD`。
- 产出：`test-credential-config.sh` 末尾“total scan”断言（后续任务改动后仍须保持通过）。

- [ ] **Step 1: 追加失败断言**
  - `apps/env/moontv.env` 无 `USERNAME=`/`PASSWORD=`；`apps/docker-compose.yml` moontv 含 `USERNAME: ${MOONTV_USERNAME:?`、`PASSWORD: ${MOONTV_PASSWORD:?`；
  - total scan：遍历 tracked 的 `*/env/*.env` 与上述曾含明文的文件，断言不含已知默认密文（`root:root`、`password=exporter`、`password: admin`、`bindCredential": ["admin"]`、`ADMIN_PASSWORD: "${XXL_JOB_ACCESS_TOKEN"`、旧 3 个 client secret、`glseven_redis_2024` 等——以仓库实际 git grep 结果为准逐项列出；compose 中保留的 `${VAR:-弱默认}` fallback 允许）；
  - `skills/glseven-env/SKILL.md` 不再出现“默认凭据在 glseven-docker 的 `*/env/*.env`”表述，含 profile 读取约定；`endpoints.md` 不再把 MySQL/Mongo/RabbitMQ/Nacos/OpenLDAP 凭据位置指向 tracked env 文件；`.omc/skills/glseven-docker-ops/SKILL.md` 不再含 `APISIX_ADMIN_KEY`。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-credential-config.sh` → FAIL。
- [ ] **Step 3: 实现**：按清单改；更新 `test-skills.sh` 的动态取值来源（示例值已是 `CHANGE_ME` 占位，不再从 `platform/env/nacos.env` 取 Nacos token；可改用固定哨兵或从 `.env.local.example` 取占位；保持“真实值不出现在 skills/”的断言意图，且不硬编码真实口令）。
- [ ] **Step 4: 运行通过**：`bash ci/scripts/test-credential-config.sh`、`bash ci/scripts/test-skills.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 5: Commit**：`git add -A apps skills .omc ci/scripts && git commit -m "feat(security): finish credential single-source migration and update skill guidance"`

---

### Task 7: 镜像版本基线测试 + observability 无状态组件升级

**Files:**
- Create: `ci/scripts/test-image-versions.sh`
- Modify: `observability/docker-compose.yml`（20、40、62、86、110、128、146、164 行）

**Interfaces:**
- 产出：`test-image-versions.sh` 维护“文件 → 期望 `image:` 行”全量表（31 个服务）；后续升级任务先改期望再改 compose。断言：每个 `image:` 都有明确 tag（无 `:latest`/无 tag）、且清单与实际一致、无重复 image key。

- [ ] **Step 1: 写测试**：全量期望表初值 = 当前所有镜像（含 Task 3-6 未改动的镜像；注意 grafana.ini/realm 等不受影响），但本任务 8 个目标为：`observability/docker-compose.yml` prometheus `prom/prometheus:v3.17.0`、grafana `grafana/grafana:13.4.1`、node-exporter `prom/node-exporter:v1.13.1`、cadvisor `ghcr.io/google/cadvisor:v0.62.0`、mysqld-exporter `prom/mysqld-exporter:v0.21.0`、redis-exporter `oliver006/redis_exporter:v1.100.0`、mongodb-exporter `percona/mongodb_exporter:0.56.0`、blackbox-exporter `prom/blackbox-exporter:v0.30.0`。
- [ ] **Step 2: 运行确认失败**：`bash ci/scripts/test-image-versions.sh` → FAIL（列出 8 处不一致）。
- [ ] **Step 3: 改 compose 8 处 image 行**（cadvisor 同时切换仓库 gcr.io → ghcr.io）。
- [ ] **Step 4: 运行通过**：`bash ci/scripts/test-image-versions.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 5: Commit**：`git add observability/docker-compose.yml ci/scripts/test-image-versions.sh && git commit -m "chore(deps): upgrade observability images and add image version test"`

---

### Task 8: ELK 与 filebeat 升级

**Files:** `observability/docker-compose.yml`（184、215 行）、`ci/scripts/test-image-versions.sh`

- [ ] **Step 1: 先改测试期望**：filebeat `docker.elastic.co/beats/filebeat:9.6.0`、elk `sebp/elk:9.5.9` → 运行 `bash ci/scripts/test-image-versions.sh` FAIL。
- [ ] **Step 2: 改两处 image 行** → 测试 PASS；`bash ci/validate.sh` PASS。
- [ ] **Step 3: Commit**：`git commit -am "chore(deps): upgrade filebeat to 9.6.0 and elk to 9.5.9"`

---

### Task 9: infra 镜像升级与 kafka healthcheck 适配

**Files:** `infra/docker-compose.yml`（20、38、54、76、94 行及 kafka healthcheck 行）、`ci/scripts/test-image-versions.sh`

- [ ] **Step 1: 改测试期望**：mysql `mysql:26.10.0`、redis `redis:8.12.2`、mongo `mongo:9.0.9`、rabbitmq `rabbitmq:4.4.2-management`、kafka `apache/kafka:4.4.0` → 测试 FAIL。
- [ ] **Step 2: 改 compose image 行**；检查 kafka healthcheck 命令：若 `docker run --rm --entrypoint sh apache/kafka:4.4.0 -c 'ls /opt/kafka/bin | grep -E "kafka-broker-api-versions|kafka-cluster"'` 显示旧脚本不存在，则把 healthcheck 改为 `kafka-cluster.sh api-versions --bootstrap-server localhost:9092`（如 Docker 不可用则保留旧命令并在 runbook 验证项标注，不得猜测其他路径）。
- [ ] **Step 3: 运行通过**：`bash ci/scripts/test-image-versions.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 4: Commit**：`git commit -am "chore(deps): upgrade infra images to latest"`

---

### Task 10: security 镜像升级与 OpenLDAP 2.6.15 重写

**Files:** `security/docker-compose.yml`（21-50 openldap 段、54、76 行）、`security/env/openldap.env`、`security/openldap/bootstrap/*`、`ci/scripts/test-sso-config.sh`、`ci/scripts/test-image-versions.sh`

**Interfaces:**
- Consumes：`LDAP_ADMIN_PASSWORD`、`LDAP_ADMIN_PASSWORD_HASH`（profile）。
- 产出：openldap 服务监听 389/636（消费方 `portal/conf/stream-conf.d/openldap.conf`、`security/env/phpldapadmin.env`、`infra/rabbitmq/conf.d/10-ldap.conf.tmpl`、`security/keycloak/import/glseven-realm.json.tmpl` 保持指向 `openldap:389`/`ldaps 636` 不变）。

- [ ] **Step 1: 更新测试**：`test-image-versions.sh` 期望 openldap `osixia/openldap:2.6.15`、phpldapadmin `phpldapadmin/phpldapadmin:2.3.13`、keycloak `keycloak/keycloak:26.8.4`；在 `test-sso-config.sh` 增加断言：openldap compose 卷目标为 `/var/lib/openldap/openldap-data` 与 `/etc/openldap/slapd.d`、env 含 `OPENLDAP_BOOTSTRAP_ORGANIZATION`/`OPENLDAP_BOOTSTRAP_SUFFIX`/`OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?...}` 与显式 `OPENLDAP_URLS`（含 `ldap://:389` 与 `ldaps://:636`）、seed LDIF 挂载到 `/container/services/openldap-bootstrap/assets/ldif/data/custom:ro`、不再含 `LDAP_SEED_INTERNAL_LDIF_PATH`/`LDAP_REMOVE_CONFIG_AFTER_SETUP`/旧卷路径 `/var/lib/ldap`、`/etc/ldap/slapd.d`；keycloak 仍 `start-dev --import-realm` 且挂载 runtime realm 路径。运行测试确认 FAIL。
- [ ] **Step 2: 实现 openldap 2.6.15 配置**
  - 依镜像文档/启动实测确认 v2 变量名（`docker run --rm --entrypoint sh osixia/openldap:2.6.15 -c 'ls /container/services/openldap-bootstrap 2>/dev/null; command -v ldapsearch; command -v container'`）；compose `environment:`：`OPENLDAP_BOOTSTRAP_ORGANIZATION`、`OPENLDAP_BOOTSTRAP_SUFFIX`（`dc=glseven,dc=com`）、`OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?}`、`OPENLDAP_BOOTSTRAP_CONFIG_ROOT_PASSWORD_HASHED: ${LDAP_ADMIN_PASSWORD_HASH:?}`、`OPENLDAP_URLS: "ldap://:389 ldaps://:636 ldapi:///"`（若镜像用不同变量名按镜像文档调整并同步测试）；TLS：按旧行为挂自签证书或 `OPENLDAP_BOOTSTRAP_TLS=true`（实施时验证 636 可连）；`env/openldap.env` 更新为非敏感 bootstrap 变量（删除 `LDAP_ADMIN_PASSWORD`）；healthcheck：实测定为 `ldapsearch -x -H ldap://127.0.0.1:389 -b '' -s base -o ldif-wrap=no > /dev/null 2>&1` 或其 toolbox 等价写法；保留 `extends: *healthy` 与固定 IP。
  - seed LDIF：bootstrap 已建 base 与 rootDN；把 `security/openldap/bootstrap/` 改写为 custom LDIF（保留 demo 用户条目 `uid=demo` + 原哈希口令，删除重复 base/admin 条目；如 `admin-entry.ldif` 不再需要则删除，更新目录/注释），挂载到 v2 custom 路径。
  - phpLDAPadmin 2.3.13、keycloak 26.8.4 仅改 image；检查 keycloak 26.8 breaking 对当前 realm 配置无影响（本仓 realm 未用 X.509/SMTP/initiating_idp，记录在 PR 说明即可）。
- [ ] **Step 3: 运行通过**：`bash ci/scripts/test-sso-config.sh`、`test-image-versions.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 4: Commit**：`git commit -am "feat(security): upgrade openldap to 2.6.15 and security images"`

---

### Task 11: platform 镜像升级（nacos/nexus/portainer/adminer/gitlab/runner）

**Files:** `platform/docker-compose.yml`（26、60、77、91、122、148 行）、`ci/scripts/test-image-versions.sh`

- [ ] **Step 1: 改测试期望**：nacos `nacos/nacos-server:v3.3.1`、nexus `sonatype/nexus3:3.99.2`、portainer `portainer/portainer-ce:2.45.6`、adminer `adminer:6.3.2`、gitlab `gitlab/gitlab-ce:19.7.0-ce.0`、runner `gitlab/gitlab-runner:v19.7.0` → FAIL。
- [ ] **Step 2: 改 6 处 image 行** → PASS。
- [ ] **Step 3: 运行通过**：`bash ci/scripts/test-image-versions.sh`、`bash ci/validate.sh` PASS。
- [ ] **Step 4: Commit**：`git commit -am "chore(deps): upgrade platform images to latest"`

---

### Task 12: xxl-job 3.5.0 升级（schema + properties + 全局 token 退役）

**Files:** `platform/docker-compose.yml`（44、47-48 行）、`platform/xxl-job-admin/application.properties`（34-35、52 行等）、`infra/mysql/docker-entrypoint-initdb.d/tables_xxl_job.sql`、`.env.local.example`、`.env.sit.example`、`common/preflight.sh`（键列表与弱口令表）、`ci/scripts/test-image-versions.sh`、`ci/scripts/test-exposure-config.sh`、`ci/scripts/test-preflight-security.sh`

**Interfaces:**
- Consumes：`MYSQL_XXL_PASSWORD`、Task 4 的 `XXL_DB_PASSWORD` 注入。
- 产出：profile 键变化 —— 移除 `XXL_JOB_ACCESS_TOKEN`，新增 `XXL_JOB_GROUP_ACCESS_TOKEN`（用于 runbook 中配置每个执行器的 `xxl_job_group.access_token`）。

- [ ] **Step 1: 更新测试**：`test-image-versions.sh` 期望 `xuxueli/xxl-job-admin:3.5.0`；`test-exposure-config.sh` 移除对 `XXL_JOB_ACCESS_TOKEN` 注入的断言，改为断言 compose 不再含 `xxl.job.accessToken`/`XXL_JOB_ACCESS_TOKEN`；`test-preflight-security.sh` 断言 `XXL_JOB_ACCESS_TOKEN` 不在 `PROFILE_REQUIRED_KEYS`、`XXL_JOB_GROUP_ACCESS_TOKEN` 在其中。运行确认 FAIL。
- [ ] **Step 2: 取官方 3.5.0 文件**：从 `https://raw.githubusercontent.com/xuxueli/xxl-job/v3.5.0/doc/db/tables_xxl_job.sql` 与 `.../xxl-job-admin/src/main/resources/application.properties` 获取参考，替换 `tables_xxl_job.sql`（保留仓库文件头注释风格），逐项对照更新 `application.properties`（移除 `xxl.job.accessToken` 行；确认 mapper/datasource 等属性被 3.5.0 支持）。
- [ ] **Step 3: 改 compose**：image `3.5.0`；`environment:` 删除 `XXL_JOB_ACCESS_TOKEN` 行，保留 Task 4 的 `XXL_DB_PASSWORD: ${MYSQL_XXL_PASSWORD:?}`。
- [ ] **Step 4: 更新 profile 键清单**：examples 与 `PROFILE_REQUIRED_KEYS` 删 `XXL_JOB_ACCESS_TOKEN`、加 `XXL_JOB_GROUP_ACCESS_TOKEN=CHANGE_ME`；preflight 弱口令表移除该键。
- [ ] **Step 5: 运行通过**：`bash ci/validate.sh` 全部 PASS。
- [ ] **Step 6: Commit**：`git commit -am "feat(platform): upgrade xxl-job-admin to 3.5.0 with per-executor token schema"`

---

### Task 13: apps / portal 升级与文档漂移修正

**Files:** `apps/docker-compose.yml`（38 行）、`portal/docker-compose.yml`（22 行）、`portal/conf/nginx.conf`（46 行注释）、`README.md`（206、213-221、351 行及 hosts/端口相关若受影响）、`security/keycloak/README.md`（11-13、27、32 行）、`ci/scripts/test-image-versions.sh`、`ci/scripts/test-doc-consistency.sh`（如需）

- [ ] **Step 1: 改测试期望**：iptv `akiralereal/iptv:5.30.0`、nginx `nginx:1.30.9`（其余 29 个镜像此时应全部为新版本）→ FAIL。
- [ ] **Step 2: 改 image 行** → 测试 PASS。
- [ ] **Step 3: 文档修正**
  - `portal/conf/nginx.conf:46` 注释“17 条转发”→“15 条转发”；
  - `README.md`：轮换清单更新（凭据来源统一指向 profile/运行时生成文件 `$DOCKER_VOLUME/runtime/...`；删 `README:206` 指向 `security/env/openldap.env` 的旧说法；Keycloak bootstrap 改为 profile `KEYCLOAK_ADMIN_PASSWORD` 经 `security/docker-compose.yml` 注入、仅空库首次生效；补 MySQL 各用户、Mongo root、Mongo Express、RabbitMQ 默认用户、Nacos、XXL-JOB 执行器 token、Grafana admin、Keycloak client secrets、Portainer UI OIDC 手工项）；`README:351` OpenLDAP 说明更新到 2.6.15；`README:115` exporter 口令来源；`README:168-169,314,331,318,323,327` 中默认口令示例改为说明“当前 dev 默认值见 profile（示例占位 CHANGE_ME）”并去掉依赖 tracked 明文的指引；
  - `security/keycloak/README.md`：删 3 个 secret 明文（改为 profile 键名说明），`--password glseven_keycloak_2026` 改 `--password "$KEYCLOAK_ADMIN_PASSWORD"`，bootstrap 说明改为 profile 注入。
  - 检查 `test-doc-consistency.sh` / `test-exposure-config.sh` 对文档的断言并按需更新。
- [ ] **Step 4: 运行通过**：`bash ci/validate.sh` PASS。
- [ ] **Step 5: Commit**：`git commit -am "feat(upgrade): bump apps/portal images and fix credential docs drift"`

---

### Task 14: 升级 runbook 与在 192.168.31.100 执行

**Files:**
- Create: `docs/runbooks/2026-12-27-full-upgrade.md`
- Host: `192.168.31.100`（仓库部署目录默认 `/vol1/1000/glseven-docker`，`--profile sit`）

**Interfaces:**
- Consumes：前面所有任务；宿主 `.env.sit`（gitignored）；现有 `startup.sh`/`shutdown.sh`/`backup.sh`/`ci/smoke-test.sh`。
- 产出：升级完成记录（执行结果、各组件验证结论、如有回退记录）。

- [ ] **Step 1: 写 runbook**（结构固定，命令可复制执行）
  1. **前置**：`ssh 192.168.31.100 'hostname; docker version --format "{{.Server.Version}}"; df -h /vol1'`；确认访问与磁盘；确认当前分支/commit；提示维护窗口停机。
  2. **把新版本拉到宿主**：按仓库流程将分支合并/推送到 `develop` 后，在宿主 `git -c safe.directory=/vol1/1000/glseven-docker ... fetch/checkout <sha>`（`deploy:sit` 因改动 `platform/docker-compose.yml` 自动跳过，不要依赖流水线启动）。
  3. **更新宿主 `.env.sit`**（保留现有口令值，只在文件末尾追加缺失键）：`MYSQL_ROOT_PASSWORD=root`、`MYSQL_XXL_PASSWORD=xxl_job`、`MYSQL_NACOS_PASSWORD=nacos`、`MYSQL_KEYCLOAK_PASSWORD=keycloak`、`MYSQL_EXPORTER_PASSWORD=exporter`、`MONGO_ROOT_USERNAME=root`、`MONGO_ROOT_PASSWORD=root`、`MONGO_EXPRESS_USERNAME=admin`、`MONGO_EXPRESS_PASSWORD=admin`、`RABBITMQ_DEFAULT_USER=admin`、`RABBITMQ_DEFAULT_PASS=admin`、`LDAP_ADMIN_PASSWORD=admin`、`LDAP_ADMIN_PASSWORD_HASH=<用镜像命令生成: docker run --rm --entrypoint slappasswd osixia/openldap:2.6.15 -s admin>`、`NACOS_SERVICE_PASSWORD=nacos`、`NACOS_AUTH_TOKEN=<原 platform/env/nacos.env:19 的值>`、`NACOS_AUTH_IDENTITY_KEY=glseven-nacos-identity`、`NACOS_AUTH_IDENTITY_VALUE=Kx7Qm2Wv9Rn4Tz`、`PHPLDAPADMIN_APP_KEY=base64:JuwqTpSGIF7MzSy8IZTR1mElOXV4tSGZfyQiX44Rb88=`、`MOONTV_USERNAME=admin`、`MOONTV_PASSWORD=admin`、`KEYCLOAK_CLIENT_SECRET_GRAFANA=d348f0c97b724c003df3d8cf565c846c`、`KEYCLOAK_CLIENT_SECRET_GITLAB=6c1af1f290c7b3747c0589a64759fe27`、`KEYCLOAK_CLIENT_SECRET_PORTAINER=6ea86a3e30bf75fdabab1f8a6e3447d0`、`XXL_JOB_GROUP_ACCESS_TOKEN=<新随机值>`；删除旧的 `XXL_JOB_ACCESS_TOKEN`（如存在）；`grep` 校验键齐全、权限 600。
  4. **备份与快照**：`bash backup.sh --profile sit`；`bash shutdown.sh --profile sit`；对 `$DOCKER_VOLUME/{mysql,redis,mongo,rabbitmq,kafka,prometheus,grafana,elk,nexus3,portainer,gitlab,gitlab-runner,openldap,phpldapadmin,iptv}` 做 `tar czf $DOCKER_VOLUME/../pre-upgrade-20261227-<name>.tgz` 或整体重命名目录为 `*.pre-20261227`（直接重建，快照留底）。
  5. **启动**：`bash startup.sh --profile sit`；观察 preflight 告警（弱口令 WARN 预期出现）；新数据卷走全新初始化/渲染文件生成。
  6. **验证清单**（每项命令 + 期望）：`docker ps` 全部 healthy；`docker exec nginx nginx -t`；`docker compose --env-file .env.sit -f <域>/docker-compose.yml config -q`；`bash ci/smoke-test.sh`；MySQL `SELECT VERSION()` 得 `26.10.0` 及 4 个用户存在；Mongo `db.version()`/FCV 9.0 与 `mongodb_exporter` `/metrics`；RabbitMQ `rabbitmqctl list_feature_flags`/队列与 LDAP 登录；Kafka topics 与 `kafka-features.sh describe`；Prometheus targets 与 rules、Grafana 登录/OIDC（Grafana client secret 由 env 注入）、Kibana/ES 与 filebeat `test output`（若 9.6.0 失败改 9.5.9 后重跑）；OpenLDAP `ldapsearch` 389/636、phpLDAPadmin 登录、Keycloak admin 登录与 OIDC 三客户端（Portainer 需在 UI 手工配置 OIDC client id `portainer` + secret 来自 `KEYCLOAK_CLIENT_SECRET_PORTAINER`）、RabbitMQ LDAP 登录；Nacos readiness/登录、XXL-JOB admin 登录与 `xxl_job_group.access_token` 更新为 `$XXL_JOB_GROUP_ACCESS_TOKEN`、Nexus 状态与 LDAP/仓库、GitLab readiness/登录、runner online、Adminer、Mongo Express、MoonTV、IPTV 1905、门户导航与 15 条 stream。
  7. **回滚**：按组件停服务 → 恢复快照/旧目录（重命名回原名）→ 切回上一个 commit（旧镜像/旧配置）→ `startup.sh`；注明不可逆项只能整卷恢复；`deploy:sit:rollback` 不适用于本次数据迁移。
  8. **收尾**：记录各组件版本与验证结果；删除/归档快照按需；恢复 CI 正常部署状态。
- [ ] **Step 2: 在 192.168.31.100 执行**：按 runbook 逐步执行并记录每步输出；任何组件启动/健康失败先按其回滚步骤处理，再回报 owner（无法 ssh 或缺少权限时停止并告知 owner）。spec 的“未核实清单”在此逐项确认并写入 runbook 的执行记录（filebeat 9.6.0 兼容、OpenLDAP v2 healthcheck/seed、Kafka healthcheck、MySQL 驱动、Nacos schema 等）。
- [ ] **Step 3: 提交 runbook 与结果**：`git add docs/runbooks/2026-12-27-full-upgrade.md && git commit -m "docs(runbook): add full upgrade runbook for 2026-12-27"`（执行记录按需以单独提交/报告形式交给 owner）。

---

## Self-Review 结果

- **Spec 覆盖**：29 镜像目标（Task 7-13）、凭据全部收口（Task 1-6，含 OIDC client secrets、grafana.ini、gitlab.env、moontv.env、APP_KEY、skills）、preflight 告警（Task 1）、文档漂移（Task 13）、OpenLDAP 2.6 重写（Task 10）、xxl-job 3.5 schema/properties/token（Task 12）、kafka healthcheck（Task 9）、宿主执行与验证/回滚（Task 14）；digest 锁定与备份扩展等非目标未安排。
- **步骤粒度/接口一致性**：`profile_value`/`render_template`/`render_runtime_config`/`RUNTIME_RENDER_ITEMS` 在 Task 2 定义，Task 3-5 使用同一名字；profile 键名在 Task 1 统一定义，后续任务只引用；`XXL_JOB_ACCESS_TOKEN` 在 Task 1 暂留、Task 12 移除并替换为 `XXL_JOB_GROUP_ACCESS_TOKEN`，相关测试同任务改。
- **Review Focus 对应测试**：第 1/3/4 项由 Task 2/3/6 测试覆盖；第 2 项由 Task 2/3 渲染测试覆盖 mode 与 owner 配置、runbook 启动日志验证；第 5 项由 Task 1 的 example 更新 + 每任务 `ci/validate.sh` 覆盖。
