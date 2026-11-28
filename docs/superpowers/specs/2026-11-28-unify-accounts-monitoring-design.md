# 统一账号 / 监控 / 镜像源总体设计与分期

> 状态：待批准（2026-11-28）
> 范围：把已运行但互不相连的目录、认证、监控、仓库组件接入全部服务；分四期实施，每期独立设计稿与实施计划。

## 1. 意图与背景

本仓库已把 27 个容器跑起来，但组件之间仍是孤岛：

- **账号孤岛**：Keycloak（`security` 域）与 OpenLDAP 各自运行，既无联邦，也无任何业务服务接入。Grafana、Nacos、Portainer、Nexus、Open WebUI、MoonTV、RabbitMQ、GitLab 各自维护账号，凭据散落在 env 与首启初始化里。
- **监控半成品**：Prometheus 已抓 7 个目标、Grafana 已接好数据源，但仪表盘目录为空、无告警规则，宿主/容器/数据库指标缺失。
- **日志半成品**：filebeat → logstash → ES 链路已通，Kibana 无预置索引视图，实际不可用。
- **镜像源未统一**：Nexus 只作为 Docker Registry 使用（`localhost:5000`），未承担 npm/pypi/docker 代理职责。

目标：让"登录一次、监控一屏、日志一查、依赖一源"在 `glseven.local` 内成立，且保持仓库既有约束（无应用代码、纯配置、CI 可静态校验）。

用户已确认的决策：

1. 账号架构走 **A：OpenLDAP 为权威目录，Keycloak 联邦 LDAP 作 OIDC 门面**。
2. 告警**暂不推外部**（只做页面可见，后续再加通知渠道）。
3. **Nexus 统一镜像源纳入总览**，作为独立一期。

## 2. 现状盘点（2026-11-28）

### 2.1 账号

| 组件 | 现状 | 接入情况 |
|---|---|---|
| OpenLDAP 1.5.0 | 运行中，base `dc=glseven,dc=com`，仅 `cn=admin` 条目（+ bootstrap ldif） | 仅 phpLDAPadmin 使用 |
| Keycloak 26.7.3 | `start-dev`，MySQL `keycloak` 库，无 realm 导入 | 无任何服务接入 |
| phpLDAPadmin 2.3.11 | 运行中 | LDAP 管理 |
| Grafana 13.2.1 | 本地 admin 账号 | 未接 SSO |
| Open WebUI v0.11.3 | 本地账号，`ENABLE_SIGNUP=true`，admin/admin | 未接 SSO |
| GitLab CE 19.6.1 | 仅 sit 启动，本地 root | 未接 SSO |
| Portainer CE 2.45.0 | 首启创建 admin | 未接 SSO |
| Nexus 3.96.0 | 本地 admin | 未接 LDAP |
| RabbitMQ 4.3.5 | admin/admin | 未接 LDAP |
| Nacos 3.2.4 | 自建账号（`NACOS_AUTH_ENABLE=true`） | 无原生 OIDC/LDAP |
| XXL-Job 3.4.2 | 自建账号 | 无 SSO |
| MoonTV v100.1.3 | 本地 admin/admin | 无 SSO |

### 2.2 监控

- Prometheus 抓取 7 个 job：prometheus、rabbitmq、nacos、apisix、etcd、keycloak、grafana。
- Grafana 已 provision Prometheus 数据源（uid `prometheus`），**仪表盘目录为空**。
- 无 alerting rules、无 Alertmanager、无通知渠道。
- 缺 exporter：宿主（node-exporter）、容器（cAdvisor）、MySQL / Redis / MongoDB。
- 文件内已明确不接入：kafka（需 JMX exporter）、elk ES（需插件）、moontv（无端点）。

### 2.3 日志

- filebeat 以 `filestream + container parser` 采集全部容器日志，排除自身与 nginx，直发 `elk:5044`。
- logstash 仅覆盖了 beats 输入（明文），默认输出到 ES。
- Kibana 无 data view，索引 `filebeat-*` 无人消费。

### 2.4 镜像源

- Nexus 仅启用 Docker Registry（`nexus3:5000` 经 portal stream）。
- 无 npm / pypi / maven 代理仓库。

## 3. 目标 / 非目标 / 反目标

**目标**

- 一套用户目录（OpenLDAP）驱动全站身份；用户密码只存一处。
- 支持 OIDC 的服务统一登录（SSO）；仅支持 LDAP 的服务直连目录。
- 监控从"能抓"升级为"能看、能报"：仪表盘可读、告警规则可查、状态页面可见。
- 日志在 Kibana 中可查（最小可用）。
- Nexus 成为 npm / pypi / docker 的统一代理源。

**非目标**

- 不引入生产级高可用（Keycloak 继续 `start-dev`、单节点）。
- 不做 TLS/证书体系（沿用全栈 HTTP 的开发定位）。
- 不给没有原生能力的服务开发适配插件（Nacos、XXL-Job、MoonTV、Kibana 不强行接 SSO）。
- 不做外部告警推送（用户已选"暂不推外部"）。
- 不引入 Kubernetes / 服务网格 / 额外可观测性平台。

**反目标（做了就算失败）**

- 为了统一登录而让任何既有服务启动失败或无法本地兜底登录。
- 在应用层重复实现 LDAP 校验，导致密码出现第二副本。
- 仪表盘靠导入数千行社区 JSON 堆出来，无法维护。
- 监控组件新增宿主端口 / 破坏"nginx 是唯一宿主端口持有者"的架构。

## 4. 约束

- **分层 Compose**：七个域各自独立 project，跨域不写 `depends_on`，靠批次时序 + `restart: always`。
- **nginx（portal）唯一宿主端口持有者**：新增内部组件一律不加 `ports:`；若确需宿主入口，必须走 portal。
- **env 分层**：服务级 `<域>/env/<service>.env` 经 `env_file` 引入；需要 Compose 插值的值（`${REDIS_PASSWORD}`、`${DOCKER_VOLUME}`）必须放当前档案 `.env.<profile>`。
- **凭据模式**：仓库允许开发默认凭据，但必须带 `# WARNING:` 注释；`.env.*` 档案 gitignore。
- **双环境**：本机（Apple Silicon）与家用服务器共用编排；镜像必须考虑 arm64，`sebp/elk` 已在 Apple Silicon 跳过。
- **CI 等价校验**：提交前必须通过 `docker compose config -q`、`bash ci/scripts/test-*.sh`、`common/check-consistency.sh --strict`、`git diff --check`；脚本兼容 macOS Bash 3.2。
- **同步点**：新增容器需同步 compose、portal 配置（或加入 `INTERNAL_ONLY` 豁免）、导航卡片（如有 UI）、README `/etc/hosts`。
- **执行环境**：当前开发机无 Docker CLI，`compose config` 与运行时验证无法在此执行；静态检查（shell 语法、`test-*.sh`、`check-consistency.sh`、`git diff --check`）可本地跑，`compose config` 由 CI 或宿主执行，运行时验收由用户在宿主执行。
- **域名解析（2026-11-28 确认）**：`*.glseven.local` 已由通配 DNS 指向测试服务器（用户简称 `31.100`），浏览器不再需要 `/etc/hosts`。容器间解析仍走 Docker DNS（服务名 + 下文 `keycloak.glseven.local` 别名），与宿主机 DNS 无关。README 的 hosts 初始化说明降级为"离线/本地兜底"。

## 5. 方案选择（记录）

### 5.1 账号架构

| 方案 | 描述 | 取舍 | 结论 |
|---|---|---|---|
| **A** | OpenLDAP 权威目录 + Keycloak 联邦 LDAP + 应用按能力接 OIDC/LDAP | 密码只存 LDAP；OIDC 覆盖现代应用；LDAP 兜住 Nexus/RabbitMQ；多一层 Keycloak 配置 | **已选** |
| B | Keycloak 唯一用户库，不接 LDAP | 配置更少；Nexus/RabbitMQ 失去统一入口；OpenLDAP 沦为摆设 | 与"统一用户目录"目标冲突，否 |
| C | APISIX `openid-connect` 插件网关层统一挡登录 | 覆盖无原生 SSO 的应用；但两次登录、API/CLI 需绕行、身份传不进应用 | 只适合后续补丁，不作主路线 |

### 5.2 监控力度

| 方案 | 描述 | 取舍 | 结论 |
|---|---|---|---|
| **轻量** | 6 个 exporter + Prometheus 规则 + 5 个自写精简仪表盘 | 可维护；覆盖核心指标；不含社区大盘 | **采纳**（推荐后用户未反对） |
| 全量 | 社区大盘全量导入 + 细规则 + 多渠道 | 维护量大，与"避免引入额外组件"取向不符 | 否 |

### 5.3 告警可见性

- 用户选择"暂不推外部"。
- **决定**：不部署 Alertmanager。Prometheus 自带规则评估，告警在 Prometheus `/alerts` 与 Grafana「告警总览」面板可见；待需要推送时再加 Alertmanager + 渠道适配器（飞书需 webhook 桥接容器，邮件需外部 SMTP）。
- 理由：Alertmanager 无 receiver 时只是多一个容器与管理面；YAGNI。

### 5.4 镜像源

- 纳入总览，作为第四期。范围：Docker Hub 代理、npm 代理、PyPI 代理；Maven 代理暂不做（仓库内无 Java 构建，Nacos/XXL-Job 使用预构建镜像）。

## 6. 分期路线

| 期 | 内容 | 依赖 | 交付物 |
|---|---|---|---|
| 一期 | 统一账号（LDAP 目录 + Keycloak realm + 6 个服务接入） | 无 | 本文件 §7 + 实施计划 |
| 二期 | 监控可视化 + 告警页面 | 一期（Keycloak 指标已有，无强依赖） | 独立设计稿 |
| 三期 | Kibana 日志视图 | 无 | 独立设计稿（小） |
| 四期 | Nexus 统一镜像源 | 一期（Nexus 走 LDAP 登录） | 独立设计稿 |

顺序理由：账号是其余各期的身份基础（Grafana/Portainer/Nexus 登录都会变），先落地减少后续返工；监控与镜像源互不阻塞。

## 7. 一期详细设计：统一账号

### 7.1 目标架构

```
浏览器
  │  http://grafana.glseven.local:3000
  ▼
nginx (portal) ──► grafana:3000 ──OIDC──► keycloak:8080 ──LDAP bind──► openldap:389
  │                                        ▲
  │  http://keycloak.glseven.local:8080    │ 容器内解析：网络别名
  └────────────────────────────────────────┘
```

关键设计：**给 keycloak 容器增加网络别名 `keycloak.glseven.local`**：

- 浏览器侧：通配 DNS `*.glseven.local` → 测试服务器（31.100）→ nginx；无需 `/etc/hosts`（本地 profile 离线时仍可手工 hosts 兜底）。
- 容器侧：Docker 内嵌 DNS 把该别名直接解析到 keycloak 容器，容器内调用 OIDC discovery/token 无需经过 nginx。
- 好处：issuer / discovery / 重定向 URL 全链路一致，避免"容器内用服务名、浏览器用域名"导致的 issuer 不匹配。

### 7.2 LDAP 目录结构

在 `security/openldap/bootstrap/` 新增 `10-base-structure.ldif`（与 `admin-entry.ldif` 同机制：fresh 卷自动导入，存量库手动 `ldapadd`）：

```
dc=glseven,dc=com
├── cn=admin                     # 已存在（olcRootDN + 目录条目）
├── ou=people
│   ├── uid=admin                # inetOrgPerson + posixAccount，统一超级管理员 admin/admin123
│   └── uid=demo                 # 普通用户
└── ou=groups
    ├── cn=glseven-admins        # groupOfNames，member: uid=admin,...
    └── cn=glseven-users         # groupOfNames，member: 全部演示用户
```

约定：

- 用户对象类 `inetOrgPerson + organizationalPerson + person + posixAccount`；`uid` 为登录名，`mail`、`givenName`、`sn` 必填。
- 组用 `groupOfNames` + `member`（Nexus 默认组配置可对齐）。
- 密码用 `{SSHA}` 哈希（`slappasswd` 生成）；演示口令写 README，带 WARNING。
- 统一超级管理员为 `uid=admin` / `admin123`；`demo` 为普通用户。各应用本地账号（Grafana admin、Open WebUI admin、Keycloak bootstrap、RabbitMQ admin 等）保持原样，不做口令同步。
- `admin-entry.ldif` 保持不变（已有 uid=admin）。

### 7.3 Keycloak realm

新增 `security/keycloak/import/glseven-realm.json`，compose 改为：

```yaml
command: start-dev --import-realm
volumes:
  - ./keycloak/import:/opt/keycloak/data/import:ro
```

realm 内容：

- realm `glseven`，`sslRequired: none`（HTTP 开发环境），关闭自助注册。
- **User Federation**：`ldap` provider，连接 `ldap://openldap:389`，`usersDn=ou=people,dc=glseven,dc=com`，bind `cn=admin,dc=glseven,dc=com`（开发期沿用 admin；生产建议建只读 bind 账号），`usernameLDAPAttribute=uid`，`uuidLDAPAttribute=entryUUID`，`editMode=READ_ONLY`，`importEnabled=true`。
- **Mappers**：username/email/firstName/lastName + 组映射（`groupOfNames`/`member`，groupsDn=`ou=groups,dc=glseven,dc=com`）。
- **内置 scope**：Keycloak 26 的 realm import 不会自动创建 `profile` / `email` 等内置 scope；JSON 必须显式定义并用客户端只引用已存在的 scope。`components` 中不要写 `parentId`（26.7.3 会拒绝整份导入）。
- **Client scope `groups`**：`oidc-group-membership-mapper`，claim `groups`，`full.path=false`，赋给所有客户端。
- **Clients**（confidential，standard flow）：

  | clientId | redirect URI |
  |---|---|
  | `grafana` | `http://grafana.glseven.local:3000/login/generic_oauth` |
  | `open-webui` | `http://open-webui.glseven.local:8080/oauth/oidc/callback` |
  | `gitlab` | `http://gitlab.glseven.local:8929/users/auth/openid_connect/callback` |
  | `portainer` | `http://portainer.glseven.local:9000/` |

- 不建 realm role；权限用 LDAP 组表达，客户端按组映射。

**导入语义**：`--import-realm` 仅在 realm 不存在时导入；后续修改 realm JSON 不会覆盖已存在 realm。存量调整走 Admin Console 或 partial import，README 记录。

### 7.4 应用接入

| 服务 | 方式 | 配置位置 | 备注 |
|---|---|---|---|
| Grafana | OIDC (`auth.generic_oauth`) | `observability/grafana/conf/config/grafana.ini` | `[server] root_url` 必须显式指向 `http://grafana.glseven.local:3000/`（否则 OAuth 回调退化为 localhost）；`auth_url` 用公网域名，`token_url/api_url` 同域名（靠容器别名解析）；`login_attribute_path = email` 以避免与本地 admin 同名；`role_attribute_path` 按 `glseven-admins` 映射 `GrafanaAdmin`，其余 `Viewer`；保留本地 admin 兜底 |
| Open WebUI | OIDC | `apps/env/open-webui.env` | `ENABLE_SIGNUP=false`（关闭本地注册）、`ENABLE_OAUTH_SIGNUP=true`；`WEBUI_URL` 与 `OPENID_PROVIDER_URL`、`OPENID_REDIRECT_URI` 均显式指定；全新卷首个 OAuth 用户（admin）即管理员，存量卷保留本地 admin 兜底并由其手工提权 |
| GitLab（sit） | OIDC (`openid_connect`) | `devops/docker-compose.yml` 的 `GITLAB_OMNIBUS_CONFIG` | `issuer` 指 realm；`uid_field=preferred_username`；**HTTP issuer 必须 `discovery: false` 并显式给出 authorization/token/userinfo/jwks 端点**（omniauth-openid-connect 的 SWD 发现默认强制 HTTPS）；自动建号不阻塞 |
| Portainer | OAuth/OIDC | Portainer UI 配一次（README 步骤） | 回调为站点根；首次仍用本地 admin 登录后配置 |
| Nexus | LDAP | Nexus UI 配一次（README 步骤） | 用户树 `ou=people`，组 `ou=groups`（`groupOfNames`/`member`） |
| RabbitMQ | LDAP | `infra/rabbitmq/conf.d/10-ldap.conf` + `advanced.config` + `enabled_plugins` 增加 `rabbitmq_auth_backend_ldap` | `auth_backends` 以 `ldap` 优先（统一 admin 生效），`internal` 作为未知用户名回落；tag 映射必须放 `advanced.config`（4.x 不再支持 `tag_queries.*`）；目录 ACL 拒绝普通用户读组，授权查询用 `other_bind` rootDN；管理界面才可登录；同名本地 `admin` 被遮蔽，README 说明 |

不接入（一期明确不动，README 标注原因）：

- Nacos：仅自建账号，3.x 无原生 OIDC/LDAP（如需，走插件或网关，另立项目）。
- XXL-Job：自建账号，无 SSO。
- MoonTV：自建账号。
- Kibana/ES：需开启 xpack security，改动面大，且 Apple Silicon 上 ELK 已跳过。
- Adminer / mongo-express / APISIX Dashboard / Prometheus / iptv / ollama：无统一用户体系或仅有工具级认证。

### 7.5 一期角色映射范围（决定）

一期只要求"能登录"，角色只在 Grafana 生效：

- Grafana：`glseven-admins` → `GrafanaAdmin`，其余 → `Viewer`（`role_attribute_path`）。
- Nexus / RabbitMQ / Portainer / GitLab：一期只验证目录账号可登录，不做管理员组映射。这些应用的权限模型差异大，强行对齐会把 LDAP 组结构绑死在最低公分母上；后续按需逐个加（Nexus 组→角色、RabbitMQ tag、Portainer team sync）。
- 验收口径：登录成功但无管理权限算通过；管理员权限仍可用各应用本地 admin 兜底。

### 7.6 凭据管理

- 每个 client 生成独立随机 secret（32 hex），同时出现在 realm JSON 与消费方配置中；两处均需保持一致。
- `security/keycloak/import/glseven-realm.json` 无法写注释：在 `security/keycloak/README.md` 说明来源与轮换方式。
- 所有开发默认口令按仓库惯例带 `# WARNING:`；生产前轮换清单进 README。

### 7.7 存量环境 vs 全新环境

| 场景 | 行为 |
|---|---|
| 全新（空 LDAP 卷） | bootstrap LDIF 自动导入，Keycloak 首启导入 realm，开箱即用 |
| 存量 LDAP 卷 | 手动 `ldapadd` 导入 `10-base-structure.ldif`（命令写入 README，沿用 admin-entry 先例） |
| 存量 Keycloak 库（已有 realm） | 不覆盖；README 提供删除/重新导入或 partial import 的步骤 |
| 存量应用数据卷 | Grafana/Open WebUI/GitLab 保留本地账号，OAuth 登录为新增入口，不迁移历史用户 |

**已确认（2026-11-28）：不做任何清空重建，一律原地迁移。**

- 迁移前先备份 LDAP：`ldapsearch -x -LLL -D "cn=admin,dc=glseven,dc=com" -w <pw> -b "dc=glseven,dc=com" > backup-$(date +%F).ldif`；Keycloak 库随 MySQL 备份策略。
- 迁移步骤必须可重复执行：LDIF 用 `changetype: add`，重复导入报 `alreadyExists` 属预期，不算失败。
- 回滚 = 回退配置改动，不删除既有条目；Keycloak 若已存在同名 `glseven` realm，先导出确认再决定 partial import，不得直接删除 realm。
- 具体迁移/回滚命令写入一期 README runbook。
- 存量数据位于测试服务器（31.100）的宿主卷；本机未运行环境时只改配置、不执行迁移。

### 7.8 部署与验收责任

| 类别 | 内容 | 执行者 |
|---|---|---|
| 配置改动 | compose / env / conf / LDIF / realm JSON / README | Claude（本仓库内） |
| 静态校验 | shell 语法、`test-*.sh`、`check-consistency.sh --strict`、`git diff --check` | Claude（本机可跑） |
| Compose 渲染 | `docker compose config -q` | CI（MR 流水线）或用户在宿主执行 |
| 运行时验收 | LDAP 导入、各应用 OAuth 登录、角色效果 | 用户在测试服务器（31.100）执行（README 提供命令与预期输出） |
| GitLab 验收 | sit 专属；本次改动 `devops/docker-compose.yml` 会使 CI 跳过自动部署 | 用户在 sit 宿主手工部署后验证 |

说明：本开发机无 Docker CLI，Claude 无法代跑运行时步骤；一期 PR 描述中预留"运行时验收记录"栏，由用户回填证据（命令输出/截图描述）。

### 7.9 验证（一期验收）

> 运行时步骤在测试服务器（31.100）执行；本机只能跑静态检查。域名由通配 DNS 解析，无需 hosts。

1. `docker compose --env-file .env.local -f security/docker-compose.yml config -q` 通过。
2. `ldapsearch -x -H ldap://127.0.0.1:389 -D "cn=admin,dc=glseven,dc=com" -w admin -b "ou=people,dc=glseven,dc=com"` 返回演示用户。
3. 无痕浏览器访问 `http://grafana.glseven.local:3000` → 跳转 Keycloak → 用 `admin` / `admin123` 登录 → 回跳 Grafana 且角色正确（admin 组 → GrafanaAdmin）。
4. Open WebUI、GitLab（sit）、Portainer 各自完成一次 OIDC 登录。
5. `ldapwhoami -x -H ldap://127.0.0.1:389 -D "uid=demo,ou=people,dc=glseven,dc=com" -w <demo>` 成功；Nexus、RabbitMQ 管理界面用该账号登录成功。
6. 本地兜底：Grafana admin、RabbitMQ internal admin 仍可登录。
7. `bash common/check-consistency.sh --strict`、全量 `test-*.sh`、`git diff --check` 通过。

## 8. 二期设计要点：监控可视化 + 告警

> 独立设计稿细化；此处锁定范围与决策。

新增服务（observability 域，全部内部暴露，不占宿主端口）：

| 服务 | 镜像 | 端口 | 说明 |
|---|---|---|---|
| node-exporter | prom/node-exporter | 9100 | 宿主 CPU/内存/磁盘/网络；`pid: host`，挂 `/proc`、`/sys`、`/` 只读 |
| cadvisor | gcr.io/cadvisor/cadvisor | 8080（容器内） | 容器级指标；arm64 可用性实施时验证，不可用则降级跳过并记录 |
| mysqld-exporter | prom/mysqld-exporter | 9104 | 需 MySQL exporter 用户（init.sql 新增；存量库 README 手动 SQL） |
| redis-exporter | oliver006/redis_exporter | 9121 | `REDIS_ADDR=redis://redis:6379`，口令取 `${REDIS_PASSWORD}` |
| mongodb-exporter | percona/mongodb_exporter | 9216 | 连接串含 mongo root 凭据（开发默认，WARNING） |
| blackbox-exporter | prom/blackbox-exporter | 9115 | HTTP/TCP 探针，覆盖全部 26 个服务入口，兼作"打通"验收 |

Prometheus：

- 新增 6 个抓取 job（含 filebeat 自身 5066，顺带补上）。
- 新增 `observability/prometheus/conf/rules/glseven.yml`：实例掉线、宿主 CPU/内存/磁盘阈值、数据库掉线、探针失败、容器 OOM/重启。
- **不部署 Alertmanager**；告警在 Prometheus UI 与 Grafana 面板可见。

Grafana：预置 5 个自写精简仪表盘（总览 / 主机 / 容器 / 数据库 / 可用性），每个控制在数百行以内，提交 JSON 到 `observability/grafana/conf/dashboards/`。

同步点：新增 6 个容器加入 `common/check-consistency.sh` 的 `INTERNAL_ONLY`；README 服务表与说明更新。

## 9. 三期设计要点：Kibana 日志视图

- Kibana 创建 data view `filebeat-*`（一次性 API/README 步骤）。
- logstash 增加可选 filter：解析容器日志 JSON 的 `level` 字段，便于筛选。
- Apple Silicon 上 elk 被跳过，三期验收只在 Linux/AMD64 环境执行。

## 10. 四期设计要点：Nexus 统一镜像源

| 仓库 | 类型 | 访问方式 | 客户端配置 |
|---|---|---|---|
| docker-hub | Docker proxy（registry-1.docker.io） | Nexus 连接器 5001 → portal stream 5001 | Docker Desktop / daemon.json `registry-mirrors: ["http://localhost:5001"]`；Linux 由 preflight 写入，macOS 手动 |
| npm-proxy | npm proxy | `http://nexus3.glseven.local:8081/repository/npm-proxy/` | `.npmrc` |
| pypi-proxy | PyPI proxy | `http://nexus3.glseven.local:8081/repository/pypi-proxy/simple` | `pip.conf` |

- 仓库创建优先走 Nexus REST API 脚本（`common/` 下一次性引导脚本，读首启 `admin.password`），失败则 README 手动步骤兜底。
- 新增 portal stream 5001 需同步 portal compose `ports:`、`stream-conf.d/nexus3.conf`；README `/etc/hosts` 无需变化（端口式访问）。
- Maven 代理暂不做。

## 11. 风险与开放问题

| 风险 | 影响 | 缓解 |
|---|---|---|
| realm JSON 仅首次导入 | 后续改 client/组映射不生效 | README 记录 partial import / 重建 realm 步骤 |
| LDAP bootstrap 仅空卷导入 | 存量环境缺 people/groups | README 提供 `ldapadd` 命令（沿用 admin-entry 先例） |
| Keycloak `start-dev` + HTTP | 非生产形态；部分客户端对 secure cookie 敏感 | 保持开发定位；出现登录回跳问题时按客户端单独调 cookie/secure 参数 |
| Portainer/Nexus 配置只能 UI 一次 | 重建数据卷后丢失，产生漂移 | README 固化步骤；二期评估 API 自动化 |
| client secret 两处重复 | 轮换时易漂移 | 轮换清单 + README；实施时可加静态校验脚本（可选） |
| cAdvisor arm64 可用性未知 | Apple Silicon 上可能无法启动 | 实施时验证；不可用则从 Apple Silicon 子集跳过（沿用 elk 模式） |
| 告警无外部推送 | 无人盯屏时告警不可见 | 用户已确认；后续加 Alertmanager 与渠道适配器 |
| 新增 exporter 增加资源占用 | NAS 内存压力 | 全部设小内存上限；与现有 audit 建议一致 |

## 12. 验收与提交约束

- 每期独立 PR，指向 `develop`；提交信息中文 + conventional 前缀（`feat` 触发 minor 发布）。
- 每期 PR 描述写清：影响服务、可见变化、已做验证（静态校验 + 实际登录/抓取证据）。
- 「测试」三件套照旧：compose 静态渲染、Bash 脚本测试、起环境后的实时探测；每期至少覆盖前两类。

## 13. 留给实施者的决定

- LDAP 演示用户数量与命名（建议 2 个：一个管理员、一个普通用户）。
- Keycloak 组映射的 claim 路径与 Grafana 角色表达式细节。
- exporter 的内存上限具体数值与 cAdvisor 的挂载参数（按宿主实测）。
- 仪表盘面板取舍（以"能定位问题"为准，不追求全量指标）。
- Nexus 仓库创建脚本的实现方式（API vs 文档步骤）。
- 是否为 SSO 配置增加静态一致性测试（realm JSON ↔ 应用 env 的 client id/secret 对齐）。
