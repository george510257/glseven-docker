# 统一账号（一期）实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让 OpenLDAP 成为唯一用户目录，Keycloak 联邦 LDAP 并作为 OIDC 门面，Grafana / Open WebUI / GitLab / Portainer 走 OIDC 登录，Nexus / RabbitMQ 直连 LDAP。

**Architecture:** 用户与组存放在 OpenLDAP（`ou=people` / `ou=groups`）；Keycloak 通过 User Federation 绑定 LDAP，按 realm JSON 首启导入；各应用用 `keycloak.glseven.local:8080` 作为 issuer，容器内靠 Docker 网络别名解析，浏览器靠通配 DNS。所有改动是配置与静态测试，不新增容器、不新增宿主端口。

**Tech Stack:** Docker Compose、OpenLDAP（osixia 1.5.0）、Keycloak 26.7.3、Grafana 13、Open WebUI v0.11.3、GitLab CE 19.6、RabbitMQ 4.3 `rabbitmq_auth_backend_ldap`、Bash 3.2 测试脚本。

**Spec:** `docs/superpowers/specs/2026-11-28-unify-accounts-monitoring-design.md`（一期范围见 §7）

## Global Constraints

- 不新增宿主端口；不新增容器；nginx（portal）仍是唯一宿主端口持有者。
- 所有脚本兼容 macOS Bash 3.2；CI 只有 bash/git/curl，无 jq/python，测试里禁止依赖它们。
- 运行时验收在测试服务器（`31.100`）执行；本机无 Docker CLI，只跑静态检查。
- `*.glseven.local` 由通配 DNS 指向 `31.100`；README 不再要求 `/etc/hosts`（仅作离线兜底说明）。
- **统一超级管理员（2026-11-28 追加）**：SSO 身份为 `uid=admin,ou=people,dc=glseven,dc=com` / `admin123`，属 `glseven-admins`；`demo` 为普通用户。**各应用本地账号与口令一律不动**（Grafana / Open WebUI / Keycloak bootstrap / RabbitMQ / Nexus / Portainer / GitLab 保持现状）。目录 rootDN `cn=admin` 仍是基础设施凭据（密码 `admin`），与 SSO 的 `uid=admin` 是不同 DN。
- 开发默认凭据必须带 `# WARNING:` 注释；本计划固定以下值，改一处必须同步全部消费方：

  | client | secret |
  |---|---|
  | grafana | `d348f0c97b724c003df3d8cf565c846c` |
  | open-webui | `631f1f2fb643ff78d66d5d82f608117c` |
  | gitlab | `6c1af1f290c7b3747c0589a64759fe27` |
  | portainer | `6ea86a3e30bf75fdabab1f8a6e3447d0` |

- 存量环境一律原地迁移，禁止清空 LDAP 卷或 Keycloak 库。
- GitLab 仅 sit 启动；改动 `devops/docker-compose.yml` 会使 CI 跳过 `deploy:sit`，PR 描述中注明需宿主手工部署。
- 提交信息用中文 + conventional 前缀（`feat` / `docs`）。

## Review Focus

1. **OIDC issuer/URL 不一致**：浏览器用域名、容器用服务名时，登录会报 redirect_uri 或 issuer 错误。预期：所有 issuer/auth/token/userinfo URL 都是 `http://keycloak.glseven.local:8080/realms/glseven...`，且 Keycloak 有同名网络别名。测试：Task 2/3/4/5 的 URL 断言。
2. **client secret 漂移**：realm JSON 与三个应用配置不一致会导致 `invalid_client`。预期：四处值完全一致。测试：Task 2–5 的 `realm_secret` 对比。
3. **存量 LDAP 未导入新条目**：Keycloak 联邦能启动但登录无用户。预期：迁移后 `ldapsearch` 返回 people/groups。测试：Task 1 的 LDIF 断言 + Task 7 runbook 的运行时清单。
4. **存量 realm 已存在导致导入被跳过**：改了 JSON 却不生效。预期：README 给出删除/partial import 步骤。测试：Task 2 的 README 断言 + Task 7 runbook。
5. **Open WebUI 管理员归属**：存量卷已有本地 admin 时，OAuth 用户默认不是管理员。预期：README 写明提权步骤。测试：Task 4 的 env 断言 + Task 7 的 README 断言。

## File Structure

**Create**
- `security/openldap/bootstrap/10-base-structure.ldif` — 目录树、演示用户、组
- `security/keycloak/import/glseven-realm.json` — realm、LDAP 联邦、4 个 client、groups scope
- `security/keycloak/README.md` — realm 导入语义、client secret 表、重新导入步骤
- `infra/rabbitmq/conf.d/10-ldap.conf` — LDAP 认证配置
- `ci/scripts/test-sso-config.sh` — SSO 静态一致性测试（增量扩展）

**Modify**
- `security/docker-compose.yml` — keycloak 命令、import 挂载、网络别名
- `observability/grafana/conf/config/grafana.ini` — generic_oauth
- `apps/env/open-webui.env` — OIDC 与注册策略
- `devops/docker-compose.yml` — GitLab omniauth OIDC
- `infra/docker-compose.yml` — rabbitmq conf.d 挂载
- `infra/rabbitmq/enabled_plugins` — 启用 LDAP 插件
- `README.md` — SSO 总览、Portainer/Nexus 接入、迁移 runbook、DNS 说明

---

### Task 1: LDAP 目录结构与迁移 runbook

**Files:**
- Create: `security/openldap/bootstrap/10-base-structure.ldif`
- Create: `ci/scripts/test-sso-config.sh`
- Modify: `README.md`（新增「统一账号（SSO）」章节的「目录结构与存量迁移」小节）

**Interfaces:**
- Consumes: 既有 `security/openldap/bootstrap/admin-entry.ldif` 的 base DN `dc=glseven,dc=com`。
- Produces: DN 约定 `ou=people,dc=glseven,dc=com`、`ou=groups,dc=glseven,dc=com`、`uid=admin`、`uid=demo`、`cn=glseven-admins`、`cn=glseven-users`；测试脚本辅助函数 `fail`、`pass`、`realm_secret`、`assert_client` 供后续任务追加断言。

- [ ] **Step 1: 创建测试脚本骨架与 LDAP 断言**

创建 `ci/scripts/test-sso-config.sh`，内容如下（后续任务在文件末尾追加段落，不修改已有部分）：

```bash
#!/usr/bin/env bash
# SSO 配置一致性测试：realm JSON ↔ 各应用配置。
# 仅依赖 bash/grep/awk，兼容 macOS Bash 3.2（CI 与本地等价）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

REALM="$ROOT/security/keycloak/import/glseven-realm.json"
LDIF="$ROOT/security/openldap/bootstrap/10-base-structure.ldif"
GRAFANA_INI="$ROOT/observability/grafana/conf/config/grafana.ini"
WEBUI_ENV="$ROOT/apps/env/open-webui.env"
GITLAB_COMPOSE="$ROOT/devops/docker-compose.yml"
KEYCLOAK_COMPOSE="$ROOT/security/docker-compose.yml"
RABBIT_COMPOSE="$ROOT/infra/docker-compose.yml"
RABBIT_PLUGINS="$ROOT/infra/rabbitmq/enabled_plugins"
RABBIT_LDAP="$ROOT/infra/rabbitmq/conf.d/10-ldap.conf"
README="$ROOT/README.md"

# 从 realm JSON 提取指定 client 的 secret。
# 依赖排版约定：clients 数组内每个对象的 "clientId" 与 "secret" 各占一行，且 clientId 在前。
realm_secret() {
  awk -v want="$1" '
    /"clientId"[[:space:]]*:/ {
      line=$0
      sub(/.*"clientId"[[:space:]]*:[[:space:]]*"/, "", line)
      sub(/".*/, "", line)
      cid=line
    }
    /"secret"[[:space:]]*:/ && cid==want {
      line=$0
      sub(/.*"secret"[[:space:]]*:[[:space:]]*"/, "", line)
      sub(/".*/, "", line)
      print line
      exit
    }
  ' "$REALM"
}

assert_client() {
  client="$1"
  grep -q "\"clientId\"[[:space:]]*:[[:space:]]*\"$client\"" "$REALM" ||
    fail "realm missing client $client"
  secret="$(realm_secret "$client")"
  [ -n "$secret" ] || fail "realm client $client has no secret"
  [ "${#secret}" -ge 16 ] || fail "realm client $client secret too short"
  pass "realm client $client"
}

# ---- LDAP ----
[ -f "$LDIF" ] || fail "missing $LDIF"
for dn in "ou=people,dc=glseven,dc=com" "ou=groups,dc=glseven,dc=com" \
          "uid=admin,ou=people,dc=glseven,dc=com" "uid=demo,ou=people,dc=glseven,dc=com" \
          "cn=glseven-admins,ou=groups,dc=glseven,dc=com" "cn=glseven-users,ou=groups,dc=glseven,dc=com"; do
  grep -q "^dn: $dn$" "$LDIF" || fail "LDIF missing dn: $dn"
done
grep -q '^member: uid=admin,ou=people,dc=glseven,dc=com$' "$LDIF" || fail "LDIF missing admin membership"
pass "LDAP structure"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: missing .../security/openldap/bootstrap/10-base-structure.ldif`

- [ ] **Step 3: 创建 LDIF**

创建 `security/openldap/bootstrap/10-base-structure.ldif`，内容如下（密码为开发默认，README 标注 WARNING）：

```ldif
# Glseven 基础目录结构：people/groups 与演示用户。
# fresh 卷由 osixia 种子通道自动导入；存量库手动导入命令见 README「统一账号（SSO）」。
# 口令均为开发默认：admin=admin123（统一超级管理员），demo=Demo@2026（普通用户）。

dn: ou=people,dc=glseven,dc=com
objectClass: organizationalUnit
ou: people

dn: ou=groups,dc=glseven,dc=com
objectClass: organizationalUnit
ou: groups

dn: uid=admin,ou=people,dc=glseven,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
objectClass: posixAccount
objectClass: top
uid: admin
cn: Glseven Admin
sn: Admin
givenName: Glseven
displayName: Glseven Admin
mail: admin@glseven.local
uidNumber: 10001
gidNumber: 10000
homeDirectory: /home/admin
userPassword: {SSHA}U4IMduXTiDxBYhWDp7YvuOty8UgKG/8l

dn: uid=demo,ou=people,dc=glseven,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
objectClass: posixAccount
objectClass: top
uid: demo
cn: Demo User
sn: User
givenName: Demo
displayName: Demo User
mail: demo@glseven.local
uidNumber: 10002
gidNumber: 10000
homeDirectory: /home/demo
userPassword: {SSHA}PFBxcH6Ja8qp2fNzOZvAxB/gXx+kFzLf

dn: cn=glseven-admins,ou=groups,dc=glseven,dc=com
objectClass: groupOfNames
cn: glseven-admins
description: Glseven administrators
member: uid=admin,ou=people,dc=glseven,dc=com

dn: cn=glseven-users,ou=groups,dc=glseven,dc=com
objectClass: groupOfNames
cn: glseven-users
description: Glseven users
member: uid=admin,ou=people,dc=glseven,dc=com
member: uid=demo,ou=people,dc=glseven,dc=com
```

- [ ] **Step 4: README 增加迁移小节**

在 `README.md` 的「存量环境迁移」章节内追加子小节「### 统一账号：LDAP 目录导入（存量卷）」：

```bash
# 迁移前备份（在测试服务器 31.100 执行）
docker exec openldap ldapsearch -x -LLL -D "cn=admin,dc=glseven,dc=com" -w admin \
  -b "dc=glseven,dc=com" > "backup-ldap-$(date +%F).ldif"

# 导入（重复执行报 alreadyExists 属预期）
docker cp security/openldap/bootstrap/10-base-structure.ldif openldap:/tmp/
docker exec openldap ldapadd -x -D "cn=admin,dc=glseven,dc=com" -w admin \
  -f /tmp/10-base-structure.ldif

# 验证
docker exec openldap ldapsearch -x -LLL -D "cn=admin,dc=glseven,dc=com" -w admin \
  -b "ou=people,dc=glseven,dc=com" uid cn mail
```

同小节注明：统一超级管理员 `admin` / `admin123`、普通用户 `demo` / `Demo@2026`，带 `WARNING` 提示生产前修改；并注明各应用本地账号（Grafana admin、Open WebUI admin、Keycloak bootstrap、RabbitMQ admin 等）保持原样，不随 SSO 改动。

- [ ] **Step 5: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 输出包含 `ok: LDAP structure`，退出码 0。

- [ ] **Step 6: 提交**

```bash
git add security/openldap/bootstrap/10-base-structure.ldif ci/scripts/test-sso-config.sh README.md
git commit -m "feat(sso): 增加 LDAP 目录结构与存量迁移说明"
```

---

### Task 2: Keycloak realm 导入与网络别名

**Files:**
- Create: `security/keycloak/import/glseven-realm.json`
- Create: `security/keycloak/README.md`
- Modify: `security/docker-compose.yml`（keycloak 服务）
- Modify: `ci/scripts/test-sso-config.sh`（文件末尾追加）

**Interfaces:**
- Consumes: Task 1 的 LDAP DN 约定。
- Produces: issuer `http://keycloak.glseven.local:8080/realms/glseven`；client id/secret 表（Global Constraints）；容器别名 `keycloak.glseven.local`。

- [ ] **Step 1: 追加 Keycloak 断言**

在 `ci/scripts/test-sso-config.sh` 末尾追加：

```bash
# ---- Keycloak realm / compose ----
[ -f "$REALM" ] || fail "missing $REALM"
grep -q '"realm"[[:space:]]*:[[:space:]]*"glseven"' "$REALM" || fail "realm name must be glseven"
for client in grafana open-webui gitlab portainer; do
  assert_client "$client"
done
grep -q -- '--import-realm' "$KEYCLOAK_COMPOSE" || fail "keycloak must import realm"
grep -q 'keycloak.glseven.local' "$KEYCLOAK_COMPOSE" || fail "keycloak network alias missing"
grep -q '/opt/keycloak/data/import' "$KEYCLOAK_COMPOSE" || fail "realm import mount missing"
grep -q 'partial import' "$ROOT/security/keycloak/README.md" || fail "keycloak README missing partial import note"
pass "keycloak realm"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: missing .../security/keycloak/import/glseven-realm.json`

- [ ] **Step 3: 创建 realm JSON**

创建 `security/keycloak/import/glseven-realm.json`（保持 `"clientId"` 与 `"secret"` 各占一行、clientId 在前——测试脚本依赖此排版）：

```json
{
  "realm": "glseven",
  "enabled": true,
  "sslRequired": "none",
  "registrationAllowed": false,
  "loginWithEmailAllowed": true,
  "duplicateEmailsAllowed": false,
  "accessTokenLifespan": 300,
  "clients": [
    {
      "clientId": "grafana",
      "name": "Grafana",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "d348f0c97b724c003df3d8cf565c846c",
      "standardFlowEnabled": true,
      "implicitFlowEnabled": false,
      "directAccessGrantsEnabled": false,
      "serviceAccountsEnabled": false,
      "redirectUris": ["http://grafana.glseven.local:3000/login/generic_oauth"],
      "webOrigins": ["http://grafana.glseven.local:3000"],
      "defaultClientScopes": ["web-origins", "acr", "profile", "roles", "email", "groups"],
      "optionalClientScopes": ["address", "phone", "offline_access", "microprofile-jwt"]
    },
    {
      "clientId": "open-webui",
      "name": "Open WebUI",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "631f1f2fb643ff78d66d5d82f608117c",
      "standardFlowEnabled": true,
      "implicitFlowEnabled": false,
      "directAccessGrantsEnabled": false,
      "serviceAccountsEnabled": false,
      "redirectUris": ["http://open-webui.glseven.local:8080/oauth/oidc/callback"],
      "webOrigins": ["http://open-webui.glseven.local:8080"],
      "defaultClientScopes": ["web-origins", "acr", "profile", "roles", "email", "groups"],
      "optionalClientScopes": ["address", "phone", "offline_access", "microprofile-jwt"]
    },
    {
      "clientId": "gitlab",
      "name": "GitLab",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "6c1af1f290c7b3747c0589a64759fe27",
      "standardFlowEnabled": true,
      "implicitFlowEnabled": false,
      "directAccessGrantsEnabled": false,
      "serviceAccountsEnabled": false,
      "redirectUris": ["http://gitlab.glseven.local:8929/users/auth/openid_connect/callback"],
      "webOrigins": ["http://gitlab.glseven.local:8929"],
      "defaultClientScopes": ["web-origins", "acr", "profile", "roles", "email", "groups"],
      "optionalClientScopes": ["address", "phone", "offline_access", "microprofile-jwt"]
    },
    {
      "clientId": "portainer",
      "name": "Portainer",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "6ea86a3e30bf75fdabab1f8a6e3447d0",
      "standardFlowEnabled": true,
      "implicitFlowEnabled": false,
      "directAccessGrantsEnabled": false,
      "serviceAccountsEnabled": false,
      "redirectUris": ["http://portainer.glseven.local:9000/"],
      "webOrigins": ["http://portainer.glseven.local:9000"],
      "defaultClientScopes": ["web-origins", "acr", "profile", "roles", "email", "groups"],
      "optionalClientScopes": ["address", "phone", "offline_access", "microprofile-jwt"]
    }
  ],
  "clientScopes": [
    {
      "name": "groups",
      "description": "LDAP group membership claim",
      "protocol": "openid-connect",
      "attributes": {
        "include.in.token.scope": "true",
        "display.on.consent.screen": "false"
      },
      "protocolMappers": [
        {
          "name": "groups",
          "protocol": "openid-connect",
          "protocolMapper": "oidc-group-membership-mapper",
          "consentRequired": false,
          "config": {
            "full.path": "false",
            "id.token.claim": "true",
            "access.token.claim": "true",
            "userinfo.token.claim": "true",
            "claim.name": "groups"
          }
        }
      ]
    }
  ],
  "components": {
    "org.keycloak.storage.UserStorageProvider": [
      {
        "name": "openldap",
        "providerId": "ldap",
        "parentId": "glseven",
        "config": {
          "enabled": ["true"],
          "priority": ["0"],
          "vendor": ["other"],
          "connectionUrl": ["ldap://openldap:389"],
          "startTls": ["false"],
          "useTruststoreSpi": ["ldapsOnly"],
          "connectionPooling": ["true"],
          "pagination": ["true"],
          "usersDn": ["ou=people,dc=glseven,dc=com"],
          "authType": ["simple"],
          "bindDn": ["cn=admin,dc=glseven,dc=com"],
          "bindCredential": ["admin"],
          "usernameLDAPAttribute": ["uid"],
          "rdnLDAPAttribute": ["uid"],
          "uuidLDAPAttribute": ["entryUUID"],
          "userObjectClasses": ["inetOrgPerson, organizationalPerson, person"],
          "editMode": ["READ_ONLY"],
          "syncRegistrations": ["false"],
          "importEnabled": ["true"],
          "searchScope": ["2"],
          "validatePasswordPolicy": ["false"],
          "allowKerberosAuthentication": ["false"],
          "debug": ["false"],
          "useKerberosForPasswordAuthentication": ["false"]
        },
        "subComponents": {
          "org.keycloak.storage.ldap.mappers.LDAPStorageMapper": [
            {
              "name": "username",
              "providerId": "user-attribute-ldap-mapper",
              "config": {
                "user.model.attribute": ["username"],
                "ldap.attribute": ["uid"],
                "read.only": ["true"],
                "always.read.value.from.ldap": ["false"],
                "is.mandatory.in.ldap": ["true"]
              }
            },
            {
              "name": "email",
              "providerId": "user-attribute-ldap-mapper",
              "config": {
                "user.model.attribute": ["email"],
                "ldap.attribute": ["mail"],
                "read.only": ["true"],
                "always.read.value.from.ldap": ["true"],
                "is.mandatory.in.ldap": ["false"]
              }
            },
            {
              "name": "firstName",
              "providerId": "user-attribute-ldap-mapper",
              "config": {
                "user.model.attribute": ["firstName"],
                "ldap.attribute": ["givenName"],
                "read.only": ["true"],
                "always.read.value.from.ldap": ["true"],
                "is.mandatory.in.ldap": ["false"]
              }
            },
            {
              "name": "lastName",
              "providerId": "user-attribute-ldap-mapper",
              "config": {
                "user.model.attribute": ["lastName"],
                "ldap.attribute": ["sn"],
                "read.only": ["true"],
                "always.read.value.from.ldap": ["true"],
                "is.mandatory.in.ldap": ["false"]
              }
            },
            {
              "name": "groups",
              "providerId": "group-ldap-mapper",
              "config": {
                "groups.dn": ["ou=groups,dc=glseven,dc=com"],
                "group.name.ldap.attribute": ["cn"],
                "group.object.classes": ["groupOfNames"],
                "preserve.group.inheritance": ["true"],
                "membership.ldap.attribute": ["member"],
                "membership.attribute.type": ["DN"],
                "membership.user.ldap.attribute": ["uid"],
                "mode": ["READ_ONLY"],
                "user.roles.retrieve.strategy": ["LOAD_GROUPS_BY_MEMBER_ATTRIBUTE"],
                "ignore.missing.groups": ["false"],
                "groups.path": ["/"]
              }
            }
          ]
        }
      }
    ]
  }
}
```

- [ ] **Step 4: 创建 Keycloak 运维说明**

创建 `security/keycloak/README.md`，包含：

- realm 导入语义：`--import-realm` 仅在 realm 不存在时导入；改 JSON 不会覆盖已存在 realm。
- client secret 表（Global Constraints 的四个值）与各自消费方文件。
- 重新导入步骤（partial import 或删除重建）：

```bash
docker exec keycloak /opt/keycloak/bin/kcadm.sh config credentials \
  --server http://localhost:8080 --realm master \
  --user admin --password glseven_keycloak_2026
docker exec keycloak /opt/keycloak/bin/kcadm.sh delete realms/glseven
docker compose --env-file .env.sit -f security/docker-compose.yml up -d --force-recreate keycloak
```

- 注明删除 realm 会丢失 realm 内的本地数据（本设计不存本地用户，用户来自 LDAP），操作前先导出。
- 文中必须出现「partial import」字样（测试断言）。

- [ ] **Step 5: 修改 Keycloak compose**

在 `security/docker-compose.yml` 的 `keycloak` 服务中：

```yaml
    command: ["start-dev", "--import-realm"]
    volumes:
      - ./keycloak/import:/opt/keycloak/data/import:ro
    networks:
      glseven:
        ipv4_address: 172.18.3.3
        aliases:
          - keycloak.glseven.local
```

保留原有 `image`、`container_name`、`hostname`、`restart`、`env_file`、`healthcheck`。

- [ ] **Step 6: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 包含 `ok: keycloak realm`，退出码 0。

- [ ] **Step 7: 提交**

```bash
git add security/keycloak/import/glseven-realm.json security/keycloak/README.md security/docker-compose.yml ci/scripts/test-sso-config.sh
git commit -m "feat(sso): 导入 Keycloak glseven realm 与 OIDC 客户端"
```

---

### Task 3: Grafana 接入 OIDC

**Files:**
- Modify: `observability/grafana/conf/config/grafana.ini`
- Modify: `ci/scripts/test-sso-config.sh`（末尾追加）

**Interfaces:**
- Consumes: issuer 与 `grafana` client secret（Task 2）。
- Produces: Grafana 的 SSO 登录入口；`glseven-admins` → `GrafanaAdmin` 角色映射。

- [ ] **Step 1: 追加 Grafana 断言**

```bash
# ---- Grafana ----
grep -q '^\[auth.generic_oauth\]$' "$GRAFANA_INI" || fail "grafana generic_oauth section missing"
grep -q '^enabled = true$' "$GRAFANA_INI" || fail "grafana generic_oauth not enabled"
grep -q '^client_id = grafana$' "$GRAFANA_INI" || fail "grafana client_id must be grafana"
grep -q "^client_secret = $(realm_secret grafana)$" "$GRAFANA_INI" || fail "grafana client_secret mismatch"
grep -q '^auth_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth$' "$GRAFANA_INI" || fail "grafana auth_url"
grep -q '^token_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/token$' "$GRAFANA_INI" || fail "grafana token_url"
grep -q '^api_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/userinfo$' "$GRAFANA_INI" || fail "grafana api_url"
grep -q "role_attribute_path = .*glseven-admins.*GrafanaAdmin" "$GRAFANA_INI" || fail "grafana role mapping"
pass "grafana OIDC"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: grafana generic_oauth section missing`

- [ ] **Step 3: 修改 grafana.ini**

在 `observability/grafana/conf/config/grafana.ini` 末尾追加：

```ini
[auth]
# 保留本地登录表单作为兜底；SSO 走 Keycloak。
disable_login_form = false

[auth.generic_oauth]
name = Keycloak
enabled = true
allow_sign_up = true
client_id = grafana
# WARNING: 开发默认 client secret，生产前轮换（与 security/keycloak/import/glseven-realm.json 保持一致）。
client_secret = d348f0c97b724c003df3d8cf565c846c
scopes = openid profile email groups
auth_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth
token_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/token
api_url = http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/userinfo
login_attribute_path = preferred_username
name_attribute_path = name
email_attribute_path = email
role_attribute_path = contains(groups[*], 'glseven-admins') && 'GrafanaAdmin' || 'Viewer'
role_attribute_strict = false
allow_assign_grafana_admin = true
```

- [ ] **Step 4: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 包含 `ok: grafana OIDC`。

- [ ] **Step 5: 提交**

```bash
git add observability/grafana/conf/config/grafana.ini ci/scripts/test-sso-config.sh
git commit -m "feat(sso): Grafana 接入 Keycloak OIDC"
```

---

### Task 4: Open WebUI 接入 OIDC

**Files:**
- Modify: `apps/env/open-webui.env`
- Modify: `ci/scripts/test-sso-config.sh`（末尾追加）

**Interfaces:**
- Consumes: issuer 与 `open-webui` client secret（Task 2）。
- Produces: OIDC 登录与自动建号；关闭本地注册。

- [ ] **Step 1: 追加 Open WebUI 断言**

```bash
# ---- Open WebUI ----
grep -q '^ENABLE_SIGNUP=false$' "$WEBUI_ENV" || fail "open-webui ENABLE_SIGNUP must be false"
grep -q '^ENABLE_OAUTH_SIGNUP=true$' "$WEBUI_ENV" || fail "open-webui ENABLE_OAUTH_SIGNUP must be true"
grep -q '^OAUTH_CLIENT_ID=open-webui$' "$WEBUI_ENV" || fail "open-webui client id"
grep -q "^OAUTH_CLIENT_SECRET=$(realm_secret open-webui)$" "$WEBUI_ENV" || fail "open-webui secret mismatch"
grep -q '^OPENID_PROVIDER_URL=http://keycloak.glseven.local:8080/realms/glseven/.well-known/openid-configuration$' "$WEBUI_ENV" || fail "open-webui discovery url"
grep -q '^OPENID_REDIRECT_URI=http://open-webui.glseven.local:8080/oauth/oidc/callback$' "$WEBUI_ENV" || fail "open-webui redirect uri"
pass "open-webui OIDC"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: open-webui ENABLE_SIGNUP must be false`

- [ ] **Step 3: 修改 open-webui.env**

把 `apps/env/open-webui.env` 中 `ENABLE_SIGNUP=true` 改为 `false`，并追加：

```bash
# 统一账号：关闭本地注册，仅保留 OAuth 自动建号；本地 admin 仍可登录（兜底）。
ENABLE_OAUTH_SIGNUP=true
OAUTH_CLIENT_ID=open-webui
# WARNING: 开发默认 client secret，生产前轮换（与 realm JSON 保持一致）。
OAUTH_CLIENT_SECRET=631f1f2fb643ff78d66d5d82f608117c
OAUTH_SCOPES=openid email profile
OPENID_PROVIDER_URL=http://keycloak.glseven.local:8080/realms/glseven/.well-known/openid-configuration
OPENID_REDIRECT_URI=http://open-webui.glseven.local:8080/oauth/oidc/callback
```

- [ ] **Step 4: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 包含 `ok: open-webui OIDC`。

- [ ] **Step 5: 提交**

```bash
git add apps/env/open-webui.env ci/scripts/test-sso-config.sh
git commit -m "feat(sso): Open WebUI 接入 Keycloak OIDC"
```

---

### Task 5: GitLab 接入 OIDC

**Files:**
- Modify: `devops/docker-compose.yml`
- Modify: `ci/scripts/test-sso-config.sh`（末尾追加）

**Interfaces:**
- Consumes: issuer 与 `gitlab` client secret（Task 2）。
- Produces: GitLab OmniAuth OIDC 登录（仅 sit）。

- [ ] **Step 1: 追加 GitLab 断言**

```bash
# ---- GitLab ----
grep -q 'omniauth_providers' "$GITLAB_COMPOSE" || fail "gitlab omniauth missing"
grep -q 'openid_connect' "$GITLAB_COMPOSE" || fail "gitlab openid_connect missing"
grep -q 'issuer: "http://keycloak.glseven.local:8080/realms/glseven"' "$GITLAB_COMPOSE" || fail "gitlab issuer"
grep -q 'identifier: "gitlab"' "$GITLAB_COMPOSE" || fail "gitlab client id"
grep -q "secret: \"$(realm_secret gitlab)\"" "$GITLAB_COMPOSE" || fail "gitlab secret mismatch"
pass "gitlab OIDC"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: gitlab omniauth missing`

- [ ] **Step 3: 修改 GitLab 配置**

在 `devops/docker-compose.yml` 的 `GITLAB_OMNIBUS_CONFIG` 块内追加（沿用该块 8 空格缩进）：

```ruby
gitlab_rails['omniauth_enabled'] = true
gitlab_rails['omniauth_allow_single_sign_on'] = ['openid_connect']
gitlab_rails['omniauth_block_auto_created_users'] = false
gitlab_rails['omniauth_auto_link_user'] = ['openid_connect']
gitlab_rails['omniauth_providers'] = [
  {
    name: "openid_connect",
    label: "Keycloak",
    args: {
      name: "openid_connect",
      scope: ["openid", "profile", "email"],
      response_type: "code",
      issuer: "http://keycloak.glseven.local:8080/realms/glseven",
      discovery: true,
      client_auth_method: "query",
      uid_field: "preferred_username",
      client_options: {
        identifier: "gitlab",
        secret: "6c1af1f290c7b3747c0589a64759fe27",
        redirect_uri: "http://gitlab.glseven.local:8929/users/auth/openid_connect/callback"
      }
    }
  }
]
```

- [ ] **Step 4: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 包含 `ok: gitlab OIDC`。

- [ ] **Step 5: 提交**

```bash
git add devops/docker-compose.yml ci/scripts/test-sso-config.sh
git commit -m "feat(sso): GitLab 接入 Keycloak OIDC"
```

> CI 提示：本提交改动 `devops/docker-compose.yml`，`deploy:sit` 会被跳过；PR 描述注明需在 sit 宿主手工执行 `bash startup.sh --profile sit` 或 `docker compose ... up -d gitlab`。

---

### Task 6: RabbitMQ 启用 LDAP

**Files:**
- Create: `infra/rabbitmq/conf.d/10-ldap.conf`
- Modify: `infra/rabbitmq/enabled_plugins`
- Modify: `infra/docker-compose.yml`（rabbitmq 服务挂载）
- Modify: `ci/scripts/test-sso-config.sh`（末尾追加）

**Interfaces:**
- Consumes: LDAP DN 约定（Task 1）。
- Produces: `uid=<user>,ou=people,dc=glseven,dc=com` 可登录 RabbitMQ 管理界面与 AMQP；本地 admin 仍可用。

- [ ] **Step 1: 追加 RabbitMQ 断言**

```bash
# ---- RabbitMQ ----
grep -q 'rabbitmq_auth_backend_ldap' "$RABBIT_PLUGINS" || fail "rabbitmq ldap plugin not enabled"
grep -q './rabbitmq/conf.d:/etc/rabbitmq/conf.d' "$RABBIT_COMPOSE" || fail "rabbitmq conf.d mount missing"
[ -f "$RABBIT_LDAP" ] || fail "missing $RABBIT_LDAP"
grep -q '^auth_backends\.1 = internal$' "$RABBIT_LDAP" || fail "rabbitmq internal fallback"
grep -q '^auth_backends\.2 = rabbit_auth_backend_ldap$' "$RABBIT_LDAP" || fail "rabbitmq ldap backend"
grep -q '^ldap\.servers\.1 = openldap$' "$RABBIT_LDAP" || fail "rabbitmq ldap server"
grep -qF 'ldap.user_dn_pattern = uid=${username},ou=people,dc=glseven,dc=com' "$RABBIT_LDAP" || fail "rabbitmq user dn pattern"
pass "rabbitmq LDAP"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: rabbitmq ldap plugin not enabled`

- [ ] **Step 3: 启用插件并新增配置**

`infra/rabbitmq/enabled_plugins` 改为单行：

```
[rabbitmq_management,rabbitmq_prometheus,rabbitmq_mqtt,rabbitmq_web_mqtt,rabbitmq_auth_backend_ldap].
```

创建 `infra/rabbitmq/conf.d/10-ldap.conf`：

```
# LDAP 认证：internal 优先（本地 admin 兜底），未知用户回落到 OpenLDAP。
# ${username} 由 RabbitMQ 在每次登录时替换，不是 shell/compose 变量。
auth_backends.1 = internal
auth_backends.2 = rabbit_auth_backend_ldap

ldap.servers.1 = openldap
ldap.port = 389
ldap.use_ssl = false
ldap.user_dn_pattern = uid=${username},ou=people,dc=glseven,dc=com
```

- [ ] **Step 4: 挂载 conf.d**

在 `infra/docker-compose.yml` 的 `rabbitmq` 服务 `volumes:` 中追加：

```yaml
      - ./rabbitmq/conf.d:/etc/rabbitmq/conf.d:ro
```

- [ ] **Step 5: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 包含 `ok: rabbitmq LDAP`。

- [ ] **Step 6: 提交**

```bash
git add infra/rabbitmq/enabled_plugins infra/rabbitmq/conf.d/10-ldap.conf infra/docker-compose.yml ci/scripts/test-sso-config.sh
git commit -m "feat(sso): RabbitMQ 启用 LDAP 认证"
```

---

### Task 7: Nexus/Portainer 接入说明、README 总览与最终校验

**Files:**
- Modify: `README.md`
- Modify: `ci/scripts/test-sso-config.sh`（末尾追加）

**Interfaces:**
- Consumes: 前六个任务的配置与凭据。
- Produces: 可执行的 Portainer/Nexus 接入步骤、DNS 说明、轮换清单、完整静态校验结果。

- [ ] **Step 1: 追加 README 断言**

```bash
# ---- README / runbook ----
grep -q '统一账号' "$README" || fail "README missing SSO section"
grep -q '31.100' "$README" || fail "README missing wildcard DNS note"
grep -q 'Portainer' "$README" || fail "README missing Portainer OAuth runbook"
grep -q 'Nexus' "$README" || fail "README missing Nexus LDAP runbook"
grep -q '提权' "$README" || fail "README missing open-webui admin promotion note"
pass "README runbook"

printf 'sso config tests: OK\n'
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: `FAIL: README missing SSO section`

- [ ] **Step 3: 更新 README**

在 `README.md` 完成以下修改：

1. 「快速开始」第 2 步改为：`*.glseven.local` 由通配 DNS 解析到测试服务器（31.100），常规使用无需 `/etc/hosts`。**必须保留原有的 `echo '127.0.0.1 portal.glseven.local ...'` 行**（标注为"离线/本地 profile 兜底"）——`common/check-consistency.sh` 依赖该行做子域名覆盖校验，删除会使 `--strict` 失败。
2. 新增「### 统一账号（SSO）」（放在「关键服务要点」下），内容包含：
   - 架构一句话：OpenLDAP 权威目录 → Keycloak 联邦 → 应用 OIDC/LDAP。
   - 账号与口令：统一超级管理员 `admin` / `admin123`，普通用户 `demo` / `Demo@2026`（WARNING）；各应用本地账号保持原样。
   - 接入矩阵：Grafana / Open WebUI / GitLab / Portainer（OIDC），Nexus / RabbitMQ（LDAP），不接入清单（Nacos、XXL-Job、MoonTV、Kibana）。
   - 角色范围：一期只映射 Grafana（`glseven-admins` → GrafanaAdmin），其他应用只验证可登录。
   - Open WebUI 管理员归属：全新卷首个 OAuth 用户即管理员；存量卷由本地 admin 在 UI 中**提权**（Settings → Users → 角色）。
   - 登录入口与本地兜底说明。
3. 新增「#### Portainer OAuth 配置（UI 一次）」：
   - Settings → Authentication → OAuth；Authorization URL `http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth`，Access token URL `.../token`，Resource URL `.../userinfo`，Client ID `portainer`，Client secret 见 `security/keycloak/import/glseven-realm.json` 的 portainer 条目，Scopes `openid profile email`，User identifier `preferred_username`。
   - 保存后注销，用「Login with OAuth」验证；本地 admin 保留。
4. 新增「#### Nexus LDAP 配置（UI 一次）」：
   - Security → LDAP：Protocol LDAP，Hostname `openldap`，Port `389`，Search base `dc=glseven,dc=com`，Authentication `Simple`，Bind DN `cn=admin,dc=glseven,dc=com`，密码见 `security/env/openldap.env`；User relative DN `ou=people`，User subtree 勾选，Object class `inetOrgPerson`，User ID attribute `uid`，Real name `cn`，Email `mail`；Group type `Static`，Group base DN `ou=groups`，Group object class `groupOfNames`，Group ID `cn`，Group member `member`。
   - 保存后 Test connection + Test user login（`demo`）。
5. 新增「#### 凭据轮换清单」：列出四个 client secret 与对应文件（realm JSON、grafana.ini、open-webui.env、devops compose、Portainer UI），以及 LDAP 绑定密码、Keycloak bootstrap 密码。
6. 在「存量环境迁移」小节补充 Keycloak realm 重新导入说明，引用 `security/keycloak/README.md`。

- [ ] **Step 4: 运行测试确认通过**

Run: `bash ci/scripts/test-sso-config.sh`
Expected: 以 `sso config tests: OK` 结束，退出码 0。

- [ ] **Step 5: 运行完整静态校验**

```bash
while IFS= read -r -d '' f; do bash -n "$f"; done < <(git ls-files -z '*.sh')
for t in ci/scripts/test-*.sh; do bash "$t"; done
bash common/check-consistency.sh --strict
git diff --check
```

Expected: 全部退出码 0。`docker compose config` 本机无 Docker，跳过；由 CI 的 validate 作业覆盖。

- [ ] **Step 6: 提交**

```bash
git add README.md ci/scripts/test-sso-config.sh
git commit -m "docs(sso): 补充 Nexus/Portainer 接入与统一账号总览"
```

---

## 运行时验收清单（用户在测试服务器 31.100 执行）

1. `docker compose --env-file .env.sit -f security/docker-compose.yml up -d --force-recreate keycloak openldap`（或 `bash startup.sh --profile sit`）。
2. `ldapsearch` 返回 `uid=admin` / `uid=demo` 与两个组（Task 1 命令）。
3. 无痕浏览器访问 `http://grafana.glseven.local:3000` → Keycloak → `admin` / `admin123` 登录 → Grafana 角色为 Admin。
4. Open WebUI：`http://open-webui.glseven.local:8080` → OAuth 登录成功；若已有本地 admin，登录本地 admin 把 OAuth 用户提为 admin。
5. GitLab（sit）：`http://gitlab.glseven.local:8929` → Keycloak 登录成功（需先手工部署 devops 改动）。
6. Portainer：本地 admin 完成 OAuth 配置 → 注销 → OAuth 登录成功。
7. Nexus：LDAP 配置保存并测试 `demo` 登录成功；本地 admin 仍可登录。
8. RabbitMQ：`http://rabbitmq.glseven.local:15672` 用 `demo` / `Demo@2026` 登录成功；`admin` / `admin` 仍可登录。
9. 反向验证：停掉 openldap 后，本地 admin 仍能登录 Grafana/RabbitMQ/Nexus（兜底未被锁死）。
