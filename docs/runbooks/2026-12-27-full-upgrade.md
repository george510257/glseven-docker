# 2026-12-27 全量升级 runbook（glseven-docker → 上游最新 + 安全债清理）

适用主机：`192.168.31.100`（sit，仓库部署目录默认 `/vol1/1000/glseven-docker`，`--profile sit`；宿主 `$DOCKER_VOLUME` 以 `.env.sit` 为准，历史值为 `/vol1/1000/docker_volume`）。设计见 `docs/superpowers/specs/2026-12-27-upgrade-latest-design.md`，首次引导/日常运维见 `docs/runbooks/sit-cicd-bootstrap.md`。

> **凭据约定（本文件受 git 跟踪，不得出现任何口令/密钥明文）**：所有真实凭据只存在于宿主 gitignored 的 `.env.sit`（权限 600）。本手册的命令通过 `envget` 从 `.env.sit` 读取键值，或依赖容器内已注入的环境变量；不要把口令写进命令行历史、脚本或提交。升级不改口令值（保留现有值不轮换），只把缺失键追加到 `.env.sit`。

## 执行状态

- **未在 `192.168.31.100` 执行**（截至 2026-12-27）：从执行工作站以非交互方式 SSH 到 `192.168.31.100` 被拒绝，错误为 `Permission denied (publickey,password)`；因此本次未做任何宿主更改（未 checkout、未改 `.env.sit`、未备份/停服/重建，也未执行任何验证步骤）。
- 本 runbook 由 owner/操作者在维护窗口内、从能够登录宿主的终端（或直接在宿主控制台）逐步执行，并把每步输出与结论写入执行记录（附报告或单独提交给 owner）。
- Step 1 前置探测命令（操作者执行）：

  ```bash
  ssh 192.168.31.100 'hostname; docker version --format "{{.Server.Version}}"; df -h /vol1'
  ```

  **期望输出**：退出码 0；第 1 行宿主 hostname（非空）；第 2 行 Docker Server 版本号（非空，例如 `27.x`/`28.x`）；随后是 `df -h /vol1` 表头与 `/vol1` 一行，`Avail` 足够容纳旧卷快照与新卷并存（见 1.2）。若返回 `Permission denied (publickey,password)`、超时或其他登录错误：停止执行并告知 owner，不要尝试交互式口令登录。

## 1. 前置

> 维护窗口：Step 4 的 `shutdown.sh` 到 Step 5 的 `startup.sh` 完成期间全栈停机（GitLab 首次 reconfigure 可能需要 5-15 分钟）。开始前确认 owner 已批准维护窗口、暂停/改手动触发 GitLab CI 自动 `deploy:sit`，并通知使用方。

### 1.1 访问与基础环境探测（在可登录宿主的工作站执行）

```bash
ssh 192.168.31.100 'hostname; docker version --format "{{.Server.Version}}"; df -h /vol1'
```

补充探测（同机、可一次执行）：

```bash
ssh 192.168.31.100 'set -e
  echo "compose=$(docker compose version --short)"
  echo "openssl=$(command -v openssl || echo MISSING)"
  echo "sudo=$(command -v sudo || echo MISSING)"
  ls -ld /vol1/1000/glseven-docker
  git -c safe.directory=/vol1/1000/glseven-docker -C /vol1/1000/glseven-docker log -1 --oneline'
```

期望：`compose` 为 `v2.40.3`（宿主 compose 版本须与 `.gitlab-ci.yml` 的 `image: docker:28.5.2-cli` 一致，否则 CI 与宿主 config-hash 不一致会全量重建；不一致时按 `docs/runbooks/sit-cicd-bootstrap.md` 同步）；`openssl` 非 `MISSING`（startup 用它生成 OpenLDAP v2 自签 TLS 证书）；`sudo` 可用（启动/停止/目录重命名需要 root）；部署目录存在且属主为部署用户（历史为 `1000:1000`）；git 正常输出当前 commit。

### 1.2 登录宿主、记录升级前状态

以下命令在宿主上执行（建议 `sudo -i` 或确认当前用户可执行 `docker` 且可 `sudo` 执行仓库脚本/目录重命名）：

```bash
ssh 192.168.31.100
cd /vol1/1000/glseven-docker

PROFILE=.env.sit
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
DOCKER_VOLUME="$(envget DOCKER_VOLUME)"
echo "DOCKER_VOLUME=$DOCKER_VOLUME"

git -c safe.directory="$PWD" status --short --branch
PRE_UPGRADE_SHA="$(git -c safe.directory="$PWD" rev-parse HEAD)"
echo "PRE_UPGRADE_SHA=$PRE_UPGRADE_SHA"
printf '%s\n' "$PRE_UPGRADE_SHA" | sudo tee /vol1/1000/pre-upgrade-20261227.sha

# 记录升级前镜像与容器状态（写入执行记录）
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
du -sh "$DOCKER_VOLUME"/* 2>/dev/null
```

- 将 `PRE_UPGRADE_SHA` 写入执行记录（回滚要用）；`/vol1/1000/pre-upgrade-20261227.sha` 供后续步骤/回滚读取。
- 磁盘：旧卷重命名为 `*.pre-20261227` 后新卷会重新生成，验收前旧卷与新卷同时占盘，可用空间应不小于当前 `du -sh "$DOCKER_VOLUME"` 的总量（另加镜像与备份；建议 `df -h /vol1` 剩余至少 20 GiB 并按 `du -sh` 复核）。不足时先扩容或与 owner 确认清理方案，不要跳过快照。
- 记录当前 `.env.sit`（Step 3 之前先备份，回滚用）：

  ```bash
  cp -p "$PROFILE" "${PROFILE}.pre-20261227"
  chmod 600 "${PROFILE}.pre-20261227"
  ```

### 1.3 维护窗口与旧数据确认

- 默认直接重建（owner 已确认存量数据/手工配置无需保留）：全新数据卷 + 全新初始化（MySQL `10-create-users.sh`/`nacos-mysql.sql`/`tables_xxl_job.sql`、Mongo root、RabbitMQ 默认用户、Nacos schema、XXL-JOB 种子、Keycloak realm 导入、OpenLDAP v2 bootstrap、Grafana admin、GitLab/Nexus/Portainer 全新初始化）。旧目录仍以 `*.pre-20261227` 保留留底。
- 确认已暂停 CI 自动部署，或明确知道本次推送 `develop` 的提交包含 `platform/docker-compose.yml` 变更时 `deploy:sit` 会按规则自动跳过（见 Step 2）；升级期间不要让流水线在宿主重建。
- 确认下一步所需的 `LDAP_ADMIN_PASSWORD`、`LDAP_ADMIN_PASSWORD_HASH` 生成命令可用（Step 3.3）。

## 2. 把新版本拉到宿主

由 owner 把本升级分支合并/推送到 `develop`（或按仓库流程发布目标提交）后，在宿主手动把仓库切到 `<MERGED_DEVELOP_SHA>`。**不要依赖 `deploy:sit`**：本次提交修改了 `platform/docker-compose.yml`，按 `.gitlab-ci.yml` 的 `deploy:sit` 规则（`changes: platform/docker-compose.yml` → `when: never`）该作业会自动跳过；且 `deploy-sit.sh` 会在升级中途自动重启服务。

```bash
cd /vol1/1000/glseven-docker
PRE_UPGRADE_SHA="$(sudo cat /vol1/1000/pre-upgrade-20261227.sha)"
echo "升级前: $PRE_UPGRADE_SHA"

# <MERGED_DEVELOP_SHA> 由 owner 在合并后填写（合并到 develop 的提交 SHA，不要写未合并分支的 SHA）
MERGED_DEVELOP_SHA='<MERGED_DEVELOP_SHA>'

git -c safe.directory="$PWD" fetch origin
git -c safe.directory="$PWD" cat-file -e "${MERGED_DEVELOP_SHA}^{commit}" &&
  echo "commit reachable"
git -c safe.directory="$PWD" checkout -f "$MERGED_DEVELOP_SHA"
git -c safe.directory="$PWD" log -1 --oneline

# 用 sudo 执行过 git 操作时恢复部署用户属主；.env.sit 保持 600
sudo chown -R 1000:1000 /vol1/1000/glseven-docker
chmod 600 /vol1/1000/glseven-docker/.env.sit
```

说明：

- `checkout -f <sha>` 会进入 detached HEAD，这是 `ci/deploy-sit.sh` 的正常状态；收尾时可切回 `develop`。
- 若 `fetch origin` 的 remote 不是 GitHub（例如仍是 GitLab），按宿主实际 remote 调整；确认 `<MERGED_DEVELOP_SHA>` 可通过 `git cat-file -e`。
- **不要在 Step 2 之后运行 `bash startup.sh` 以外的方式重启容器**：Step 4 会先备份再停服。

## 3. 更新宿主 `.env.sit`

规则（必须遵守）：

1. `.env.sit` 是 gitignored 文件（`.gitignore` 的 `.env.*`，`!*.example` 除外），权限必须 `600`，不要把内容粘贴到仓库或日志。
2. **保留现有值，只在文件末尾追加缺失键**；不得覆盖已有键、不得轮换口令值。若同名键已存在，保持原行不动（值可能与新增默认不同，以宿主现有值为准）。
3. 文件可能包含 `$ & / @ : # %` 等字符的口令：**不要 `source .env.sit`**（会被 shell 展开/截断）；用下方 `envget`（逐行解析，不执行文件），写入用 `printf` 追加原始 `KEY=VALUE` 行，不要加行内注释。`envget` 与 `runtime-config.sh` 的 `profile_value` 行为一致：去掉行尾 CR/空白及最外层一对匹配的单/双引号（Compose `--env-file` 同样去外层引号）；不要把引号当作值的一部分，值本身以引号开头和结尾时不要额外再加引号。值含内部空格直接原样写入；仅需保留首尾空白时才用一对匹配引号包裹。读取器不剥离行内 `#` 之后内容，因此不要写行内注释。
4. 删除旧的 `XXL_JOB_ACCESS_TOKEN`（如存在）；3.5.0 已改用 `XXL_JOB_GROUP_ACCESS_TOKEN`（按执行器配置，写入数据库，不由 compose 注入）。
5. 每次改动后检查：必填键齐全、无重复键、无旧键、权限 600。

### 3.1 键清单与缺失时取值来源

`common/preflight.sh` 的 `PROFILE_REQUIRED_KEYS` 共 30 个键。任务 brief 的 Step 3 列出其中 24 个；另 6 个为宿主已有必填键，缺了同样会让 `startup.sh` preflight 失败，一并核对/补齐。Compose 还使用非必填键 `KAFKA_EXTERNAL_HOST`（缺失时 fallback `127.0.0.1` 会导致局域网 Kafka 客户端 advertised 地址错误），也要核对。

**A. 宿主已有必填键与宿主配置（已存在则保留，缺失时按来源补）**

| 键 | 缺失时取值/来源（不得轮换口令） |
|---|---|
| `PORT_BIND_IP` | sit 期望 `0.0.0.0`（非凭据；缺失时写入 `0.0.0.0`） |
| `DOCKER_VOLUME` | 现有值优先（历史为 `/vol1/1000/docker_volume`；示例 `/docker/glseven` 不用于 sit） |
| `DOCKER_ROOT_DIR` | 现有值优先（fnOS 常见 `/vol1/docker`，非凭据） |
| `KAFKA_EXTERNAL_HOST` | 现有值优先；缺失时 sit 写 `192.168.31.100`（非凭据，Compose 使用） |
| `REDIS_PASSWORD` | 现有值；缺失时取升级前 `infra/docker-compose.yml` 的 `${REDIS_PASSWORD:-...}` fallback（`git show "$PRE_UPGRADE_SHA":infra/docker-compose.yml`） |
| `GRAFANA_ADMIN_PASSWORD` | 现有值；缺失时取升级前 `observability/docker-compose.yml` 的 `GF_SECURITY_ADMIN_PASSWORD` fallback |
| `KEYCLOAK_ADMIN_PASSWORD` | 现有值；缺失时取升级前 `security/docker-compose.yml` 的 `KC_BOOTSTRAP_ADMIN_PASSWORD` fallback |

**B. brief 列出的 24 个键（已有则保留；缺失时按来源补齐）**

| 键 | 缺失时取值/来源 |
|---|---|
| `MYSQL_ROOT_PASSWORD` | 升级前 `infra/env/mysql.env` 的 `MYSQL_ROOT_PASSWORD` |
| `MYSQL_XXL_PASSWORD` | 升级前 `infra/mysql/docker-entrypoint-initdb.d/init.sql` 中 `xxl_job` 用户口令 |
| `MYSQL_NACOS_PASSWORD` | 同上升级前 `init.sql` 中 `nacos` 用户口令 |
| `MYSQL_KEYCLOAK_PASSWORD` | 同上升级前 `init.sql` 中 `keycloak` 用户口令 |
| `MYSQL_EXPORTER_PASSWORD` | 同上升级前 `init.sql` 中 `exporter` 用户口令 |
| `MONGO_ROOT_USERNAME` | 非凭据；现有值/缺失时 `root` |
| `MONGO_ROOT_PASSWORD` | 升级前 `infra/env/mongo.env` 的 `MONGO_INITDB_ROOT_PASSWORD` |
| `MONGO_EXPRESS_USERNAME` | 非凭据；现有值/缺失时 `admin` |
| `MONGO_EXPRESS_PASSWORD` | 升级前 `platform/env/mongo-express.env` 的 `ME_CONFIG_BASICAUTH_PASSWORD` |
| `RABBITMQ_DEFAULT_USER` | 非凭据；现有值/缺失时 `admin` |
| `RABBITMQ_DEFAULT_PASS` | 升级前 `infra/env/rabbitmq.env` 的 `RABBITMQ_DEFAULT_PASS` |
| `LDAP_ADMIN_PASSWORD` | 升级前 `security/env/openldap.env` 的 `LDAP_ADMIN_PASSWORD`（须与 `security/openldap/bootstrap/admin-entry.ldif` 的 SSHA 哈希对应；若现有值不是该哈希对应口令，phpLDAPadmin 登录会失败，先回报 owner） |
| `LDAP_ADMIN_PASSWORD_HASH` | 用 3.3 的 `slappasswd` 命令从**同一个** `LDAP_ADMIN_PASSWORD` 重新生成 `{SSHA}...` |
| `NACOS_SERVICE_PASSWORD` | 升级前 `platform/env/nacos.env` 的 `MYSQL_SERVICE_PASSWORD`（或 `init.sql` 的 `nacos` 用户口令，二者应一致） |
| `NACOS_AUTH_TOKEN` | 升级前 `platform/env/nacos.env` 的 `NACOS_AUTH_TOKEN`（base64 解码后 ≥32 字节） |
| `NACOS_AUTH_IDENTITY_KEY` | 非凭据；`glseven-nacos-identity` |
| `NACOS_AUTH_IDENTITY_VALUE` | 升级前 `platform/env/nacos.env` 的 `NACOS_AUTH_IDENTITY_VALUE` |
| `PHPLDAPADMIN_APP_KEY` | 升级前 `security/env/phpldapadmin.env` 的 `APP_KEY`（保持稳定，勿重新生成） |
| `MOONTV_USERNAME` | 非凭据；现有值/缺失时 `admin` |
| `MOONTV_PASSWORD` | 升级前 `apps/env/moontv.env` 的 `PASSWORD` |
| `KEYCLOAK_CLIENT_SECRET_GRAFANA` | 升级前 `security/keycloak/import/glseven-realm.json` 中 client `grafana` 的 `secret` |
| `KEYCLOAK_CLIENT_SECRET_GITLAB` | 同上 client `gitlab` 的 `secret` |
| `KEYCLOAK_CLIENT_SECRET_PORTAINER` | 同上 client `portainer` 的 `secret`（Portainer UI 手工配置用） |
| `XXL_JOB_GROUP_ACCESS_TOKEN` | **新随机值**：`openssl rand -hex 24`（48 位十六进制；不得为上游种子 `default_token`；Step 6 写入 `xxl_job_group.access_token`） |

### 3.2 通用函数与补齐命令

在 Step 1.2 的同一 shell（或重新定义）执行：

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
PRE_UPGRADE_SHA="$(sudo cat /vol1/1000/pre-upgrade-20261227.sha)"
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
gitget() {
  git -c safe.directory="$PWD" show "$PRE_UPGRADE_SHA:$1" 2>/dev/null |
    grep -E "^[[:space:]]*$2=" | tail -1 | cut -d= -f2-
}
old_init_pw() {
  git -c safe.directory="$PWD" show "$PRE_UPGRADE_SHA:infra/mysql/docker-entrypoint-initdb.d/init.sql" 2>/dev/null |
    sed -n "s/^create user \`$1\`@\`%\` identified with caching_sha2_password by '\(.*\)';/\1/p" | head -1
}
old_realm_secret() {
  git -c safe.directory="$PWD" show "$PRE_UPGRADE_SHA:security/keycloak/import/glseven-realm.json" 2>/dev/null |
    grep -A6 "\"clientId\": \"$1\"" | sed -n 's/.*"secret": "\([^"]*\)".*/\1/p' | head -1
}
add_missing() {
  key="$1"; value="$2"
  if [ -z "$value" ]; then
    printf 'SKIP %s: 来源为空，请从现有部署/备份手工取得后重试\n' "$key" >&2
    return 1
  fi
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$PROFILE"; then
    printf 'keep %s\n' "$key"
  else
    printf '%s=%s\n' "$key" "$value" >> "$PROFILE"
    printf 'added %s\n' "$key"
  fi
}
```

补齐已有键（已存在则自动 `keep`；缺失才追加）：

```bash
add_missing PORT_BIND_IP 0.0.0.0
add_missing DOCKER_ROOT_DIR "$(envget DOCKER_ROOT_DIR)"
add_missing KAFKA_EXTERNAL_HOST 192.168.31.100
add_missing REDIS_PASSWORD "$(git -c safe.directory="$PWD" show "$PRE_UPGRADE_SHA":infra/docker-compose.yml | sed -n 's/.*--requirepass ${REDIS_PASSWORD:-\([^}]*\)}.*/\1/p' | head -1)"
add_missing GRAFANA_ADMIN_PASSWORD "$(git -c safe.directory="$PWD" show "$PRE_UPGRADE_SHA":observability/docker-compose.yml | sed -n 's/.*GF_SECURITY_ADMIN_PASSWORD: ${GRAFANA_ADMIN_PASSWORD:-\([^}]*\)}.*/\1/p' | head -1)"
add_missing KEYCLOAK_ADMIN_PASSWORD "$(git -c safe.directory="$PWD" show "$PRE_UPGRADE_SHA":security/docker-compose.yml | sed -n 's/.*KC_BOOTSTRAP_ADMIN_PASSWORD: ${KEYCLOAK_ADMIN_PASSWORD:-\([^}]*\)}.*/\1/p' | head -1)"
```

> `DOCKER_VOLUME` 必须已存在且非空（缺失时先按实际数据目录写入，例如 `/vol1/1000/docker_volume`）；下面的命令用它。先确认：`[ -n "$(envget DOCKER_VOLUME)" ] && echo "DOCKER_VOLUME=$(envget DOCKER_VOLUME)"`。

补齐 brief 的 24 个键（已有则 `keep`，不会覆盖；口令值来自升级前提交的明文 env/init.sql/旧 realm，只在本机终端读取，不要粘回任何 tracked 文件）：

```bash
add_missing MYSQL_ROOT_PASSWORD "$(gitget infra/env/mysql.env MYSQL_ROOT_PASSWORD)"
add_missing MYSQL_XXL_PASSWORD "$(old_init_pw xxl_job)"
add_missing MYSQL_NACOS_PASSWORD "$(old_init_pw nacos)"
add_missing MYSQL_KEYCLOAK_PASSWORD "$(old_init_pw keycloak)"
add_missing MYSQL_EXPORTER_PASSWORD "$(old_init_pw exporter)"
add_missing MONGO_ROOT_USERNAME root
add_missing MONGO_ROOT_PASSWORD "$(gitget infra/env/mongo.env MONGO_INITDB_ROOT_PASSWORD)"
add_missing MONGO_EXPRESS_USERNAME admin
add_missing MONGO_EXPRESS_PASSWORD "$(gitget platform/env/mongo-express.env ME_CONFIG_BASICAUTH_PASSWORD)"
add_missing RABBITMQ_DEFAULT_USER admin
add_missing RABBITMQ_DEFAULT_PASS "$(gitget infra/env/rabbitmq.env RABBITMQ_DEFAULT_PASS)"
add_missing LDAP_ADMIN_PASSWORD "$(gitget security/env/openldap.env LDAP_ADMIN_PASSWORD)"
add_missing NACOS_SERVICE_PASSWORD "$(gitget platform/env/nacos.env MYSQL_SERVICE_PASSWORD)"
add_missing NACOS_AUTH_TOKEN "$(gitget platform/env/nacos.env NACOS_AUTH_TOKEN)"
add_missing NACOS_AUTH_IDENTITY_KEY glseven-nacos-identity
add_missing NACOS_AUTH_IDENTITY_VALUE "$(gitget platform/env/nacos.env NACOS_AUTH_IDENTITY_VALUE)"
add_missing PHPLDAPADMIN_APP_KEY "$(gitget security/env/phpldapadmin.env APP_KEY)"
add_missing MOONTV_USERNAME admin
add_missing MOONTV_PASSWORD "$(gitget apps/env/moontv.env PASSWORD)"
add_missing KEYCLOAK_CLIENT_SECRET_GRAFANA "$(old_realm_secret grafana)"
add_missing KEYCLOAK_CLIENT_SECRET_GITLAB "$(old_realm_secret gitlab)"
add_missing KEYCLOAK_CLIENT_SECRET_PORTAINER "$(old_realm_secret portainer)"
```

> 若升级前提交里某路径已不存在（例如旧 env 已被清理），命令会提示 `SKIP ...: 来源为空`；此时从宿主现有 `.env.sit`、部署记录或备份中取对应既有值手工追加（同样只在该键缺失时追加），不要凭猜测填新值。

### 3.3 生成并追加 `LDAP_ADMIN_PASSWORD_HASH`

先确认 OpenLDAP 镜像内 `slappasswd` 的可用路径（compose 使用 `osixia/openldap:2.6.15`，未覆盖 entrypoint）：

```bash
docker pull osixia/openldap:2.6.15
docker run --rm --entrypoint slappasswd osixia/openldap:2.6.15 -h 2>&1 | head -5
# 若上一条返回 executable file not found / 无输出，再查绝对路径：
docker run --rm --entrypoint sh osixia/openldap:2.6.15 -c 'command -v slappasswd || ls -l /usr/sbin/slappasswd /usr/bin/slappasswd 2>/dev/null'
```

用与 `LDAP_ADMIN_PASSWORD` 相同的值生成哈希（口令经容器环境传入、不出现在宿主进程 argv；若上一步发现 `slappasswd` 在绝对路径下，把 `-c 'slappasswd -s "$LDAP_PW"'` 中的 `slappasswd` 换成该绝对路径；`-s` 选项生成 `{SSHA}...`）：

```bash
LDAP_PW="$(envget LDAP_ADMIN_PASSWORD)"
export LDAP_PW
[ -n "$LDAP_PW" ] || echo 'ERROR: LDAP_ADMIN_PASSWORD missing'
LDAP_HASH="$(docker run --rm -e LDAP_PW --entrypoint sh osixia/openldap:2.6.15 -c 'slappasswd -s "$LDAP_PW"')"
case "$LDAP_HASH" in
  '{SSHA}'*) printf 'LDAP hash generated (length %s)\n' "${#LDAP_HASH}" ;;
  *) echo "ERROR: unexpected slappasswd output: $LDAP_HASH"; LDAP_HASH="" ;;
esac
add_missing LDAP_ADMIN_PASSWORD_HASH "$LDAP_HASH"
```

> 该哈希注入 OpenLDAP v2 的 `OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED` / `OPENLDAP_BOOTSTRAP_CONFIG_ROOT_PASSWORD_HASHED`（仅空卷首启生效）。哈希必须由与 `LDAP_ADMIN_PASSWORD` 相同的值生成。若宿主 `.env.sit` 中已存在 `LDAP_ADMIN_PASSWORD_HASH`（`add_missing` 会 `keep`），先确认它与当前 `LDAP_ADMIN_PASSWORD` 配对；若 LDAP 启动后 rootDN bind 失败，用 3.3 的 `slappasswd` 从同一口令重新生成并在备份 profile 后替换（旧哈希盐不同但对应同一口令也有效）。若宿主现有 `LDAP_ADMIN_PASSWORD` 与 `admin-entry.ldif` 内 SSHA 哈希不对应，phpLDAPadmin 登录会失败；见 6.2.10。

### 3.4 生成并追加 `XXL_JOB_GROUP_ACCESS_TOKEN`，删除旧键

```bash
XXL_TOKEN="$(openssl rand -hex 24)"
add_missing XXL_JOB_GROUP_ACCESS_TOKEN "$XXL_TOKEN"
unset XXL_TOKEN

# 删除退役的全局 token 键（若有）；下一行正则只匹配完全等于 XXL_JOB_ACCESS_TOKEN 的键
if grep -qE '^[[:space:]]*(export[[:space:]]+)?XXL_JOB_ACCESS_TOKEN=' "$PROFILE"; then
  cp -p "$PROFILE" "${PROFILE}.with-old-xxl.$(date +%s)"   # 可选留底（已 gitignore，600）
  sed -i -E '/^[[:space:]]*(export[[:space:]]+)?XXL_JOB_ACCESS_TOKEN=/d' "$PROFILE"
  echo "removed retired XXL_JOB_ACCESS_TOKEN"
else
  echo "no retired XXL_JOB_ACCESS_TOKEN"
fi

chmod 600 "$PROFILE"
```

### 3.5 校验 `.env.sit`

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
chmod 600 "$PROFILE"
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }

# 1) 必填键齐全（对照 common/preflight.sh 的 PROFILE_REQUIRED_KEYS，期望无输出）
bash -c 'source common/preflight.sh
  for k in "${PROFILE_REQUIRED_KEYS[@]}"; do
    grep -qE "^[[:space:]]*(export[[:space:]]+)?${k}=[^[:space:]]" .env.sit || echo "MISSING $k"
  done'

# 2) 无重复键（期望无输出）
grep -vE '^[[:space:]]*(#|$)' "$PROFILE" |
  sed -E 's/^[[:space:]]*(export[[:space:]]+)?//' | cut -d= -f1 | sort | uniq -d

# 3) 旧键已删除（期望 0）
grep -cE '^[[:space:]]*(export[[:space:]]+)?XXL_JOB_ACCESS_TOKEN=' "$PROFILE" || true

# 4) 权限与关键非凭据键
stat -c '%a %U:%G %n' "$PROFILE"
printf 'PORT_BIND_IP=%s\n' "$(envget PORT_BIND_IP)"
printf 'KAFKA_EXTERNAL_HOST=%s\n' "$(envget KAFKA_EXTERNAL_HOST)"
printf 'DOCKER_VOLUME=%s\n' "$(envget DOCKER_VOLUME)"

# 5) Nacos token base64 解码后 >= 32 字节（只打印字节数）
envget NACOS_AUTH_TOKEN | base64 -d | wc -c
# 6) 确认没有把口令写进仓库：credential 扫描应通过
bash ci/scripts/test-credential-config.sh
```

期望：必填检查无输出；重复键无输出；旧键计数 `0`；`600`；`PORT_BIND_IP=0.0.0.0`；`KAFKA_EXTERNAL_HOST=192.168.31.100`；`DOCKER_VOLUME` 为宿主实际目录；`wc -c` ≥ 32；`credential config tests: OK`。若 `MISSING` 出现，回到 3.1/3.2 补齐后重跑。

## 4. 备份与快照

### 4.1 停机前备份（旧容器仍在运行时）

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
DOCKER_VOLUME="$(envget DOCKER_VOLUME)"
echo "DOCKER_VOLUME=$DOCKER_VOLUME"

# 官方备份脚本：MySQL 全库 + Mongo archive + GitLab config（存在时）
bash backup.sh --profile sit
# 记录输出目录（$DOCKER_VOLUME/backup/<YYYYmmdd-HHMMSS>/，含 MANIFEST.txt/mysql.sql/mongo.archive.gz）
ls -l "$DOCKER_VOLUME/backup" | tail -5
```

可选留档（按 owner 需要；均可从旧卷快照找回，非必需）：

```bash
# RabbitMQ 定义导出（旧 4.3.5 容器，若运行中）
docker exec rabbitmq rabbitmqctl export_definitions /tmp/definitions.json &&
  docker cp rabbitmq:/tmp/definitions.json "$DOCKER_VOLUME/backup/rabbitmq-definitions-20261227.json"

# LDAP v1 目录导出（旧 osixia 1.5.0 容器，若运行中；口令从旧容器环境读，打印不落盘）
docker exec openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_ADMIN_PASSWORD" -b "dc=glseven,dc=com"' \
  > "$DOCKER_VOLUME/backup/ldap-v1-20261227.ldif"

# GitLab 应用级备份（旧容器运行中；输出在 /var/opt/gitlab/backups，即 $DOCKER_VOLUME/gitlab/data 内，也会随目录快照保留）
docker exec gitlab gitlab-backup create
```

### 4.2 停服

```bash
cd /vol1/1000/glseven-docker
sudo bash shutdown.sh --profile sit
docker ps --format '{{.Names}}' | grep -E '^(mysql|mongo|redis|rabbitmq|kafka|prometheus|grafana|elk|filebeat|openldap|keycloak|nacos|xxl-job-admin|nexus3|portainer|adminer|mongo-express|gitlab|gitlab-runner|moontv|iptv|nginx|php-ldap-admin)$' || echo 'all glseven containers stopped'
docker network inspect glseven >/dev/null 2>&1 && echo 'network glseven still exists (可能被其他 stack 占用)' || echo 'network glseven removed'
```

期望：`shutdown.sh` 按 PORTAL→DEFERRED→BASE 逆序停止，输出 `✓ ... services stopped` / `- ... not running`，最后提示所有服务已停止（或网络被其他 project 占用）；同名容器检查输出 `all glseven containers stopped`。

### 4.3 旧数据卷重命名快照（直接重建）

按 owner 决定直接重建：把旧数据目录整体重命名为 `*.pre-20261227` 留底（不删除、不 tar；等验收通过后再归档/删除）。真实 top-level 目录来自各域 compose 的 `${DOCKER_VOLUME}/...` 挂载与 `common/runtime-config.sh` 的 `RUNTIME_RENDER_ITEMS`：

- `mysql`（含 `data`、`conf.d`）
- `redis`（`data`）
- `mongo`（`data/db`、`data/configdb`）
- `rabbitmq`（`data`）
- `kafka`（`data`、`secrets`、`shared-config`）
- `prometheus`（`data`）
- `grafana`（`data`）
- `elk`（`data`）
- `nexus3`（`data`）
- `portainer`（`data`）
- `gitlab`（`config`、`logs`、`data`）
- `gitlab-runner`（`config`、`home`）
- `openldap`（v1 的 `data`、`config`，以及 `certs` 旧自签证书）
- `phpldapadmin`（`sessions`、`logs`）
- `iptv`（`data`、`migu`）
- `nacos`（`logs`）
- `xxl-job-admin`（`logs`）
- `runtime`（`rabbitmq/10-ldap.conf`、`mysqld-exporter/my.cnf`、`keycloak/glseven-realm.json` 渲染生成物；一并改名确保启动时重新渲染）

**不要重命名**：`$DOCKER_VOLUME/backup`（4.1 备份输出）、`$DOCKER_VOLUME/backup` 上级及任何与本次无关的宿主目录。

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
DOCKER_VOLUME="$(envget DOCKER_VOLUME)"
echo "DOCKER_VOLUME=$DOCKER_VOLUME"
ls -la "$DOCKER_VOLUME"

for d in mysql redis mongo rabbitmq kafka prometheus grafana elk nexus3 portainer gitlab gitlab-runner openldap phpldapadmin iptv nacos xxl-job-admin runtime; do
  if [ -e "$DOCKER_VOLUME/$d" ] && [ ! -e "$DOCKER_VOLUME/$d.pre-20261227" ]; then
    sudo mv "$DOCKER_VOLUME/$d" "$DOCKER_VOLUME/$d.pre-20261227"
    echo "snapshot $d -> $d.pre-20261227"
  elif [ -e "$DOCKER_VOLUME/$d.pre-20261227" ]; then
    echo "WARN: $DOCKER_VOLUME/$d.pre-20261227 already exists, check before continuing"
  else
    echo "skip $d (absent)"
  fi
done

ls -d "$DOCKER_VOLUME"/*.pre-20261227
```

期望：每个存在过的目录都出现对应 `*.pre-20261227`，且原目录名不再存在；`backup` 目录保持原样。若已有同名 `*.pre-20261227`，停止并确认是否为重复执行，不要覆盖旧快照。

## 5. 启动

```bash
cd /vol1/1000/glseven-docker

# 启动前先渲染检查六域 compose（使用宿主 profile；期望全部静默退出 0）
for d in infra observability security platform apps portal; do
  echo "== $d"
  docker compose --env-file .env.sit -f "$d/docker-compose.yml" config -q || { echo "FAIL: $d config"; break; }
done
```

> 若 `config -q` 报某个 `${KEY:?...}` 缺失，回到 Step 3 补齐 `.env.sit`（缺失键/空值），不要用环境变量临时绕过。

正式启动（建议在 `tmux`/`screen` 中执行，保留完整输出）：

```bash
cd /vol1/1000/glseven-docker
sudo bash startup.sh --profile sit 2>&1 | sudo tee /vol1/1000/startup-20261227.log
echo "startup exit: ${PIPESTATUS[0]}"
```

`startup.sh` 顺序与预期输出：

1. **Preflight**：修复目录权限；`ensure_profile_file` 校验 30 个必填键并 `chmod 600 .env.sit`；`warn_insecure_profile` 输出弱口令/`PORT_BIND_IP` 告警（**预期出现**：`WARN: PORT_BIND_IP 绑定全部网卡...` 与若干 `WARN: <KEY> uses an insecure default value...`，键名对应现有默认口令，本次不轮换；只告警不阻断）。**不应出现**：`Error: <KEY> is missing or empty`、`WARN: tracked file ... still contains plaintext credentials`（升级后 tracked 文件已清干净，若出现说明代码不对，停止并回报）；若设置了 `SECURITY_STRICT=1` 会因弱口令退出，本次不要设置。随后 `vm.max_map_count`、孤儿网桥、ghcr/quay 镜像预拉（`ghcr.io/google/cadvisor:v0.62.0`、`ghcr.io/moontechlab/lunatv:v100.1.3` 缺失时经代理拉取）、发布端口占用检查、Docker 日志轮转、一致性检查（第 8 步只告警）。
2. **目录与 TLS**：`DIR_SPECS` 创建目录并设置属主（nexus3=200、prometheus=65534、grafana=472、elk=991、kafka=1000、phpldapadmin=82、openldap=911、gitlab=998 等，模式 755）；`ensure_openldap_tls_certs` 用宿主 `openssl` 在 `$DOCKER_VOLUME/openldap/certs/` 生成自签 `tls.crt`/`tls.key`/`ca.crt`（属主 911:911；非 root 无法 chown 时会 WARN 并放宽 key 644，Linux 上应以 root 执行）。
3. **渲染运行时配置**：`render_runtime_config` 从模板 + `.env.sit` 生成 `runtime/rabbitmq/10-ldap.conf`（999:999, 600）、`runtime/mysqld-exporter/my.cnf`（65534:65534, 600）、`runtime/keycloak/glseven-realm.json`（1000:1000, 600），runtime 根目录 700。若报 `profile key ... is missing or empty` 或 `unresolved ${...}` 立即停止（检查 Step 3 的键值与 `LDAP_ADMIN_PASSWORD`/`MYSQL_EXPORTER_PASSWORD` 是否含目标 config 特殊字符；sed 元字符已由渲染函数转义）。
4. **网络与批次**：创建 `glseven` 网络；启动 BASE（infra + observability）；等待 MySQL healthy（最长 120s，超时 `Error: MySQL did not become healthy...` 会中止）；启动 DEFERRED（security + platform + apps）；最后 PORTAL（nginx）。GitLab/Runner 属 platform 且仅 sit 启动。
5. 结束输出 `所有服务已启动！`。新数据卷首次初始化可能较慢（GitLab 首次 reconfigure 5-15 分钟、Nacos/Keycloak 迁移 1-3 分钟、ELK bootstrap 1-2 分钟）；继续执行 Step 6。任一组件启动/健康检查失败：先按 Step 7 回滚（默认 7.1 整栈回滚；仅当满足 7.2 前提且故障局限单个组件时才用 7.2），再回报 owner，不要反复盲目重建。

## 6. 验证清单

所有命令在宿主 `/vol1/1000/glseven-docker` 执行；`envget` 与 Step 3 相同。curl 统一带 `Host` 头访问 `127.0.0.1` 对应发布端口（等价于浏览器配置 hosts 后访问对应域名；`PORT_BIND_IP=0.0.0.0`）。**不要把口令打印到终端输出**；需要口令的交互步骤用 `read -r -s` 或从 `envget` 取。

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
DOCKER_VOLUME="$(envget DOCKER_VOLUME)"
LDAP_PW="$(envget LDAP_ADMIN_PASSWORD)"
curl_host() { curl -sSL -o /dev/null -w '%{http_code} %{url_effective}\n' -H "Host: $1" "http://127.0.0.1:$2$3"; }
```

### 6.1 全局：容器健康、nginx、compose、smoke、门户

```bash
# 容器状态（29 个容器；无健康检查的容器显示 Up 即可：portainer、gitlab-runner、node-exporter、cadvisor、mysqld-exporter、redis-exporter、mongodb-exporter、blackbox-exporter）
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'

# 所有带健康检查的容器必须 healthy（期望无输出；若仍在启动等待几十秒）
for c in mysql redis mongo rabbitmq kafka prometheus grafana filebeat elk openldap php-ldap-admin keycloak nacos xxl-job-admin nexus3 adminer mongo-express gitlab moontv iptv nginx; do
  s="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)"
  [ "$s" = healthy ] || echo "NOT healthy: $c -> ${s:-no-healthcheck/missing}"
done

# nginx 配置语法
docker exec nginx nginx -t

# 六域 compose config 再验证（宿主 profile）
for d in infra observability security platform apps portal; do
  docker compose --env-file .env.sit -f "$d/docker-compose.yml" config -q && echo "OK $d" || echo "FAIL $d"
done

# 运行时渲染文件：存在、属主/权限、独立运行权限（600/700），无未解析占位符（${username} 除外）
sudo stat -c '%u:%g %a %n' "$DOCKER_VOLUME/runtime" \
  "$DOCKER_VOLUME/runtime/rabbitmq/10-ldap.conf" \
  "$DOCKER_VOLUME/runtime/mysqld-exporter/my.cnf" \
  "$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json"
# 期望：runtime 目录 700；10-ldap.conf 999:999 600；my.cnf 65534:65534 600；glseven-realm.json 1000:1000 600
for f in "$DOCKER_VOLUME/runtime/rabbitmq/10-ldap.conf" "$DOCKER_VOLUME/runtime/mysqld-exporter/my.cnf" "$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json"; do
  grep -n '\${' "$f" | grep -v '\${username}' || echo "no unresolved placeholder: $f"
done
# 确认内容不是占位符/CHANGE_ME（只看计数，不打印值）
grep -c 'CHANGE_ME' "$DOCKER_VOLUME/runtime/rabbitmq/10-ldap.conf" "$DOCKER_VOLUME/runtime/mysqld-exporter/my.cnf" "$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json"
# 期望三个文件均为 0

# smoke（需 curlimages/curl:8.23.0；首次会拉取）
docker pull curlimages/curl:8.23.0 || true
SMOKE_TIMEOUT=600 bash ci/smoke-test.sh
# 期望：所有 glseven 网络内带健康检查容器 healthy；nginx -t OK；portal 与 gitlab readiness 均 HTTP 200；输出 Smoke: OK

# 门户导航：15 张卡片 + 15 条 stream 转发
grep -c 'class="card' portal/html/index.html                 # 期望 15
grep -hEo 'listen [0-9]+' portal/conf/stream-conf.d/*.conf | sort -u | wc -l   # 期望 15
for p in 2222 3306 6379 27017 5673 1883 15675 9092 29092 389 636 8848 9848 5000 5001; do
  timeout 3 bash -c "</dev/tcp/127.0.0.1/$p" 2>/dev/null && echo "OK stream $p" || echo "FAIL stream $p"
done
# 期望 15 行全部 OK stream <port>；门户根 200，裸 IP 走 catchall 302
curl_host portal.glseven.local 8080 /                              # 期望 200
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/    # 期望 302（default_server → 门户）
```

- 门户浏览器验收：配置好 README 中的 hosts 后打开 `http://portal.glseven.local:8080`，逐一点击 15 张卡片（Adminer、mongo-express、RabbitMQ、phpLDAPadmin、Keycloak、Nacos、XXL-JOB、Nexus、GitLab、Portainer、Prometheus、Grafana、Kibana、MoonTV、iPTV），确认目标可达。
- 记录 `docker ps` 中的实际镜像 tag，与设计目标版本总表核对（29 个镜像；`mongo-express:1.0.2`、`ghcr.io/moontechlab/lunatv:v100.1.3` 不升级）。

### 6.2 分组件验证

#### 6.2.1 MySQL（`mysql:26.10.0`，全新卷）

```bash
docker exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -B -e "SELECT VERSION();"'
# 期望：26.10.0

# 实际创建的用户（10-create-users.sh：xxl_job / nacos / keycloak / exporter），以及 root/系统用户
docker exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT user, host FROM mysql.user ORDER BY user, host;"'
# 期望至少：xxl_job@%，nacos@%，keycloak@%，exporter@%（均为 %）；root@（localhost 或 %）；mysql.infoschema/mysql.session/mysql.sys@localhost

# 库、表与种子数据
docker exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SHOW DATABASES; SELECT COUNT(*) AS nacos_tables FROM information_schema.tables WHERE table_schema=\"nacos_devtest\"; SELECT COUNT(*) AS xxl_tables FROM information_schema.tables WHERE table_schema=\"xxl_job\";"'
# 期望：有 xxl_job / nacos_devtest / keycloak；nacos_tables=13；xxl_tables=8

# init 日志与运行日志（不应有 ERROR/fatal；init 应出现 10-create-users.sh / nacos-mysql.sql / tables_xxl_job.sql）
docker logs mysql 2>&1 | grep -iE 'docker-entrypoint-initdb|ERROR|Fatal' | tail -40
```

- 未核实项「MySQL 26.10 的 LTS/Innovation 标签归属、JDBC 驱动兼容性」：本项记录 `SELECT VERSION()` 与镜像 tag `mysql:26.10.0`；三个 JDBC 消费方分别在 6.2.9（Nacos）、6.2.15（Keycloak）、6.2.16（XXL-JOB）确认日志无 `Public Key Retrieval`/`Access denied`/`CommunicationsException`/`SQLSyntaxErrorException` 类驱动/认证错误并记录结论。若失败先看对应组件日志与 MySQL 日志，停止并回报（不要改 compose/init 脚本后硬推）。
- 存量升级注意（本次全新卷不适用）：MySQL 26.10 不支持降级到 9.7，只能恢复快照。

#### 6.2.2 Redis（`redis:8.12.2`）

```bash
docker exec redis redis-cli ping                                 # 期望 PONG
docker exec redis redis-cli info server | grep redis_version    # 期望 redis_version:8.12.2
docker exec redis redis-cli config get maxmemory                # 期望 268435456
docker exec redis redis-cli config get maxmemory-policy         # 期望 allkeys-lru
docker run --rm --network glseven curlimages/curl:8.23.0 -fsS http://redis-exporter:9121/metrics | grep -m1 '^redis_up 1'
```

#### 6.2.3 MongoDB（`mongo:9.0.9`，全新卷）与 mongodb-exporter / mongo-express

```bash
docker exec mongo sh -c 'mongosh --quiet --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --eval "db.version()"'
# 期望：9.0.9

docker exec mongo sh -c 'mongosh --quiet --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --eval "JSON.stringify(db.adminCommand({getParameter:1, featureCompatibilityVersion:1}))"'
# 期望：featureCompatibilityVersion.version 为 9.0（全新卷初始化即为 9.0）
# 如显示 8.0（异常），记录并回报；仅在确认无 9.0 特性时才能降级 FCV

docker run --rm --network glseven curlimages/curl:8.23.0 -fsS http://mongodb-exporter:9216/metrics | grep -m1 '^mongodb_up 1'
# 期望：mongodb_up 1；若为 0/连接失败，检查 mongodb-exporter 日志与 MONGO_ROOT_* 是否与 mongo 一致
```

- mongo-express（`1.0.2` 不变，需回归 Mongo 9.0 兼容）：打开 `http://mongo-express.glseven.local:8081`，用 profile 的 `MONGO_EXPRESS_USERNAME` / `MONGO_EXPRESS_PASSWORD`（basic auth）登录，确认能列出数据库与集合；失败看 `docker logs mongo-express`，记录为「MongoDB 9.0 与 mongo-express 1.0.2 兼容性」未核实项结论并回报，不自行改镜像版本。
- 未核实项「MongoDB 9.0 与 mongodb_exporter 0.56.0/mongo-express 1.0.2」结论写入执行记录。
- 注意：Mongo 单版本降级 9.0→8.0 需 FCV 降回且无 9.0 特性，否则还原快照。

#### 6.2.4 RabbitMQ（`rabbitmq:4.4.2-management`，全新卷）

```bash
docker exec rabbitmq rabbitmqctl version                         # 期望 4.4.2
# 未核实项：内置 Erlang/OTP 版本（4.4 最低要求 Erlang 27）
docker exec rabbitmq rabbitmqctl eval 'erlang:system_info(otp_release).'   # 期望 "27" 或更高
docker exec rabbitmq rabbitmqctl list_feature_flags
# 期望所有 feature flag 的 state 为 enabled（全新卷默认启用）；若有 disabled：docker exec rabbitmq rabbitmqctl enable_feature_flag all（不可逆；全新卷本来也应全开）
docker exec rabbitmq rabbitmqctl list_users                      # 期望有本地默认用户（RABBITMQ_DEFAULT_USER，缺失则查日志/初始化）
docker exec rabbitmq rabbitmqctl list_queues                     # 期望命令成功（空队列列表也可）
docker exec rabbitmq rabbitmqctl list_exchanges | head -20
docker exec rabbitmq rabbitmqctl status | grep -iE 'listener|interface' -A10
# 期望含 5672(AMQP)、15672(HTTP)、1883(MQTT)、15675(MQTT-WS)、15692(prometheus)；若 status 不显示端口，用宿主端口检查与 rabbitmq-diagnostics listeners
# LDAP 配置渲染与插件（不打印口令）
docker exec rabbitmq sh -c 'test -s /etc/rabbitmq/conf.d/10-ldap.conf && echo ldap-conf-ok'
docker exec rabbitmq sh -c 'grep -q "^auth_ldap.other_bind.password = " /etc/rabbitmq/conf.d/10-ldap.conf && ! grep -q "LDAP_ADMIN_PASSWORD" /etc/rabbitmq/conf.d/10-ldap.conf && echo ldap-rendered-ok'
docker exec rabbitmq rabbitmq-plugins list -e | grep -E 'rabbitmq_auth_backend_ldap|rabbitmq_mqtt|rabbitmq_web_mqtt|rabbitmq_prometheus'
# 宿主 stream 端口
for p in 5673 1883 15675; do timeout 3 bash -c "</dev/tcp/127.0.0.1/$p" 2>/dev/null && echo "OK $p" || echo "FAIL $p"; done
# 管理 UI（15672）与 LDAP 登录
curl_host rabbitmq.glseven.local 15672 /    # 期望 200（登录页）
```

- **LDAP 登录验收**：浏览器打开 `http://rabbitmq.glseven.local:15672`，用户名 `admin`、口令 `LDAP_ADMIN_PASSWORD`（来自 profile）；`10-ldap.conf` 配置 LDAP 优先且同名本地账号被 LDAP 遮蔽，登录成功并在 Admin 页可见 `administrator` 标签即验证 LDAP 链路（`advanced.config` 的组映射）。若登录失败：核对渲染文件（6.1）、`docker logs rabbitmq | grep -i ldap`、OpenLDAP 6.2.13 是否健康、以及是否仍存在同名的旧本地用户冲突（记录并回报）。
- 验证队列/交换机/绑定可创建与消费（UI 或 `rabbitmqadmin` 可选）；`rabbitmq_prometheus` 由 Prometheus 抓取（6.2.7）。
- 4.4 注意：不再解析 `x-amqp-1.0-*`/`x-basic-*` 注解；Management API `/api/auth/hash_password/{pwd}` 改 POST；OIDC discovery 更严格（未用）。全新卷无 `export_definitions` 恢复/feature flag 迁移步骤；若曾用于存量，启动后 `enable_feature_flag all` 不可逆。

#### 6.2.5 Kafka（`apache/kafka:4.4.0`，KRaft，全新卷）

```bash
# 未核实项：kafka-broker-api-versions.sh 在 4.4.0 是否仍存在/可用（精确探测命令）
docker exec kafka sh -c 'ls /opt/kafka/bin/kafka-broker-api-versions.sh'
docker exec kafka sh -c 'ls /opt/kafka/bin/kafka-cluster.sh'

# 手动验证 4.4 的替代命令
docker exec kafka /opt/kafka/bin/kafka-cluster.sh api-versions --bootstrap-server localhost:9092 | head -5
# 期望输出 broker API 版本列表（命令成功）

# 当前 healthcheck 结果与日志
docker inspect -f '{{.State.Health.Status}}' kafka        # 期望 healthy
docker logs kafka 2>&1 | grep -iE 'error|exception|fatal' | tail -20

# 元数据版本与 topics（全新卷无需 upgrade；若 metadata.version 不是 4.4 再执行 upgrade --release-version 4.4，执行后不可降级）
docker exec kafka /opt/kafka/bin/kafka-features.sh --bootstrap-server localhost:9092 describe
docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list
# 期望：metadata.version 为 4.4 对应版本（如 4.4-IV2/4.4）；topics 列表命令成功（可能仅有 __consumer_offsets 或为空）

# 宿主/局域网入口与 advertised 主机
timeout 3 bash -c '</dev/tcp/127.0.0.1/29092' && echo 'OK 29092'
docker exec kafka sh -c 'printenv KAFKA_ADVERTISED_LISTENERS'
# 期望：PLAINTEXT://kafka:9092,EXTERNAL://192.168.31.100:29092（KAFKA_EXTERNAL_HOST 生效）
```

- **Kafka healthcheck 未核实项处理（精确改法）**：
  - 若上一条 `ls` 显示 `/opt/kafka/bin/kafka-broker-api-versions.sh` **存在**且 healthcheck 为 `healthy`：记录「4.4.0 兼容，无需改动」。
  - 若该脚本缺失或 healthcheck 一直 `unhealthy`：在宿主把 `infra/docker-compose.yml` 第 129 行（kafka 服务 healthcheck）从

    ```yaml
          test: ["CMD-SHELL", "/opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092 > /dev/null 2>&1"]
    ```

    改为

    ```yaml
          test: ["CMD-SHELL", "/opt/kafka/bin/kafka-cluster.sh api-versions --bootstrap-server localhost:9092 > /dev/null 2>&1"]
    ```

    可复制命令：

    ```bash
    sed -i 's|/opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092|/opt/kafka/bin/kafka-cluster.sh api-versions --bootstrap-server localhost:9092|' infra/docker-compose.yml
    docker compose --env-file .env.sit -f infra/docker-compose.yml up -d --force-recreate kafka
    docker inspect -f '{{.State.Health.Status}}' kafka        # 期望 healthy
    ```

    改动必须**回传提交到仓库**（不要只留在宿主工作树），并在执行记录写明原因；若 `kafka-cluster.sh api-versions` 也失败，停止并回报 owner。
- 4.4 metadata 变更（IBP_4_4_IV2）不可降级；本次全新卷不回滚 metadata，回滚走旧 `kafka.pre-20261227` 目录。不要用 4.4 `kafka-storage.sh` 重新 format 已有数据目录。

#### 6.2.6 Prometheus（`prom/prometheus:v3.17.0`）

```bash
docker exec prometheus promtool check config /etc/prometheus/prometheus.yml   # 期望 SUCCESS
curl_host prometheus.glseven.local 9090 /-/healthy                            # 期望 200
# 12 个抓取 job 全部 up（无 down/unknown）
curl -sS -H 'Host: prometheus.glseven.local' http://127.0.0.1:9090/api/v1/targets |
  grep -o '"health":"[a-z]*"' | sort | uniq -c
# 期望仅见 "health":"up"；blackbox-http/blackbox-tcp、mysqld-exporter、redis-exporter、mongodb-exporter、nacos、keycloak、cadvisor、node-exporter 均应 up
# 规则加载（glseven 组 9 条告警规则：InstanceDown/HostHighCpu/HostHighMemory/HostDiskLow/MySQLDown/RedisDown/MongoDBDown/ProbeFailed/ContainerOOM）
curl -sS -H 'Host: prometheus.glseven.local' http://127.0.0.1:9090/api/v1/rules | grep -o '"name":"[^"]*"' | wc -l   # 期望 >= 9
# 探针成功（blackbox-http 8 个目标 + blackbox-tcp 2 个目标，期望无 0）
curl -sS -H 'Host: prometheus.glseven.local' 'http://127.0.0.1:9090/api/v1/query?query=probe_success' | grep -o '"value":\[[^]]*\]' | head -20
```

- 未核实项提醒：Prometheus 3.17 的 PromQL `info()` 空选择器、relabel 校验；若 `promtool` 或 rules 加载报错，记录并回报。数据卷 `prometheus.pre-20261227` 已留底。

#### 6.2.7 node-exporter / cadvisor / mysqld-exporter / redis_exporter / mongodb_exporter / blackbox-exporter

```bash
CURL='docker run --rm --network glseven curlimages/curl:8.23.0 -fsS'

# node-exporter v1.13.1（distroless，无 shell；验证 --path.* flags 与指标）
docker logs node-exporter 2>&1 | tail -20
$CURL http://node-exporter:9100/metrics | grep -m1 '^node_exporter_build_info'
$CURL http://node-exporter:9100/metrics | grep -m1 '^node_cpu_seconds_total' || echo 'node-exporter metrics missing'
# 期望 build_info 含 1.13.1；无 unknown flag/error 日志；node_cpu_seconds_total 存在（1.13 行为变更需记录）

# cadvisor v0.62.0（镜像源已从 gcr.io 切换 ghcr.io；privileged/挂载不变）
docker inspect cadvisor --format '{{.Config.Image}}'    # 期望 ghcr.io/google/cadvisor:v0.62.0
$CURL http://cadvisor:8080/metrics | grep -m1 '^container_' || echo 'cadvisor metrics missing'
docker logs cadvisor 2>&1 | grep -iE 'error|fatal' | tail -20

# mysqld-exporter v0.21.0（渲染 my.cnf；0.21 部分指标类型变更）
$CURL http://mysqld-exporter:9104/metrics | grep -m1 '^mysql_up 1'
docker logs mysqld-exporter 2>&1 | tail -20
# 期望 mysql_up 1；检查日志无配置/认证错误（渲染文件权限/属主见 6.1）

# redis_exporter v1.100.0
$CURL http://redis-exporter:9121/metrics | grep -m1 '^redis_up 1'

# mongodb_exporter 0.56.0（Mongo 9.0 回归）
$CURL http://mongodb-exporter:9216/metrics | grep -m1 '^mongodb_up 1'

# blackbox-exporter v0.30.0：通过 Prometheus probe_success（6.2.6）或直接 probe
$CURL 'http://blackbox-exporter:9115/probe?target=http://nginx:8080/&module=http_2xx' | grep -m1 '^probe_success 1'
$CURL 'http://blackbox-exporter:9115/probe?target=openldap:389&module=tcp_connect' | grep -m1 '^probe_success 1'
```

- 未核实项「node-exporter 1.13.1 全部 `--path.*` flag」「cadvisor 0.50–0.61 中间 breaking」「mysqld-exporter 0.21 指标类型变更」：观察日志与指标、Grafana 6 个预置仪表盘与规则；若面板/规则因指标改名失效，记录结论并回报（面板 JSON 在仓库，由 owner 决定后续提交）。

#### 6.2.8 ELK（`sebp/elk:9.5.9`）、filebeat（`9.6.0`，不兼容则 `9.5.9`）与 Kibana

```bash
docker inspect -f '{{.State.Health.Status}}' elk                 # 期望 healthy
curl_host elk.glseven.local 9200 /                               # 期望 200 JSON，version.number 为 9.5.9
curl_host elk.glseven.local 5601 /api/status                     # 期望 200（Kibana 可用/就绪）
stat -c '%u %a %n' "$DOCKER_VOLUME/elk/data"                     # 期望属主 991、755
docker logs elk 2>&1 | grep -iE 'bootstrap|error|fatal|exception' | tail -30
# 期望无 ES bootstrap 致命错误；Kibana 接口 200

# filebeat 9.6.0 与 sebp/elk 9.5.9 兼容实测（未核实项）
docker exec filebeat filebeat version                            # 期望 9.6.0（或回退后 9.5.9）
docker exec filebeat filebeat test output --strict.perms=false   # 期望 "talk to server... OK" 且 ES version 9.5.9
docker inspect -f '{{.State.Health.Status}}' filebeat            # 期望 healthy
docker logs filebeat 2>&1 | grep -iE 'error|fail|reject|compat' | tail -20
```

- **filebeat 9.6.0 → 9.5.9 回退（精确改法）**：若 `filebeat test output --strict.perms=false` 报版本/握手不兼容、healthcheck 一直 `unhealthy`，或日志明确拒绝 ES 9.5.9，在宿主把 `observability/docker-compose.yml` 第 186 行改为：

  ```yaml
      image: docker.elastic.co/beats/filebeat:9.5.9
  ```

  可复制命令：

  ```bash
  sed -i 's|image: docker.elastic.co/beats/filebeat:9.6.0|image: docker.elastic.co/beats/filebeat:9.5.9|' observability/docker-compose.yml
  docker pull docker.elastic.co/beats/filebeat:9.5.9
  docker compose --env-file .env.sit -f observability/docker-compose.yml up -d --force-recreate filebeat
  docker inspect -f '{{.State.Health.Status}}' filebeat            # 期望 healthy
  docker exec filebeat filebeat test output --strict.perms=false
  ```

  改动必须**回传提交到仓库**并在执行记录写明原因；若 9.5.9 仍失败，回滚到旧 `elk`/`filebeat` 或回报 owner。

```bash
# 全新 ELK 数据卷不会自动有 Kibana data view：重新执行幂等脚本（默认 localhost:5601，经 nginx 5601 vhost）
KIBANA_URL=http://127.0.0.1:5601 bash common/setup-kibana.sh
# 期望 created data view: filebeat-* 或 data view exists: filebeat-*

# 等 30-60s 后确认日志已写入 ES 并可在 Kibana Discover 看到 filebeat-*（-g 关闭 curl 的 * 通配展开）
sleep 30
curl -g -sS -H 'Host: elk.glseven.local' 'http://127.0.0.1:9200/filebeat-*/_count'
# 期望 hits.total.value > 0；Kibana 打开 http://elk.glseven.local:5601 → Discover → Filebeat，按 container.name/level 检索
```

- 未核实项「sebp/elk 9.5.9 changelog」「filebeat 9.6.0 与 ES 9.5.9 兼容矩阵」结论写入执行记录。ES 数据格式升级后不可降级，回滚只能换回旧 `elk.pre-20261227` 目录（本次全新卷无存量升级，但旧目录保留）。

#### 6.2.9 Grafana（`grafana/grafana:13.4.1`）

```bash
curl_host grafana.glseven.local 3000 /api/health                  # 期望 200（database ok）
docker exec grafana sh -c 'test -n "$GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET" && echo oauth-secret-injected'
docker exec grafana sh -c 'ls /var/lib/grafana/dashboards | wc -l'   # 期望 6
docker logs grafana 2>&1 | grep -iE 'migrat|error|fatal' | tail -30
```

- 登录 `http://grafana.glseven.local:3000`：本地管理员 `admin` + profile 的 `GRAFANA_ADMIN_PASSWORD`（仅首次初始化生效；全新卷生效）；确认 6 个预置仪表盘（Overview/Host/Containers/Databases/Availability/Targets）与数据源 Prometheus。
- **Keycloak OIDC 验收**：退出后用「Sign in with Keycloak」登录（`grafana` client，secret 由 compose 从 `KEYCLOAK_CLIENT_SECRET_GRAFANA` 注入，模板渲染到 runtime realm）；期望跳转 Keycloak 并回到 Grafana；`glseven-admins` 组成员映射为 GrafanaAdmin（`uid=admin`）。失败时检查 Keycloak client secret 是否与 profile/渲染文件一致、Grafana 日志 OAuth 错误、Keycloak 日志，并回报。
- 备份/回滚：14.x/13.x 启动自动 DB 迁移不可逆，回滚用旧 `grafana.pre-20261227`。

#### 6.2.10 OpenLDAP v2（`osixia/openldap:2.6.15`，全新卷）与 phpLDAPadmin（`2.3.13`）

```bash
# 健康与镜像工具（未核实项：v2 镜像内 ldapsearch 是否可用；healthcheck 依赖它）
docker inspect -f '{{.State.Health.Status}}' openldap            # 期望 healthy
docker exec openldap sh -c 'command -v ldapsearch ldapadd ldapwhoami; ldapsearch -V 2>&1 | head -2'
# 期望找到 ldapsearch（healthcheck 正在用 /usr/bin 或 /usr/local/bin 的 ldapsearch）
docker logs openldap 2>&1 | grep -iE 'bootstrap|slapadd|ldif|tls|cert|error|fatal' | tail -40

# TLS 自签证书（由宿主 openssl 经 preflight/startup 的 ensure_openldap_tls_certs 生成）
sudo stat -c '%u:%g %a %n' "$DOCKER_VOLUME/openldap/certs" "$DOCKER_VOLUME/openldap/certs/tls.crt" "$DOCKER_VOLUME/openldap/certs/tls.key" "$DOCKER_VOLUME/openldap/certs/ca.crt"
# 期望目录 911:911 755；tls.crt/ca.crt 911:911 644；tls.key 911:911 600
openssl x509 -in "$DOCKER_VOLUME/openldap/certs/tls.crt" -noout -subject -issuer -dates -ext subjectAltName
# 期望 CN=openldap，SAN 含 DNS:openldap, DNS:localhost, IP:127.0.0.1，有效期约 10 年
```

**fresh-volume bootstrap seed 导入验证**（仅数据/配置目录均为空的首启由 bootstrap 自动导入——本次已重命名旧卷，应为 fresh）：

```bash
LDAP_PW="$(envget LDAP_ADMIN_PASSWORD)"
export LDAP_PW

# base 条目
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "dc=glseven,dc=com" -s base dn'
# 期望 dn: dc=glseven,dc=com

# seed 人员/组/admin 条目（10-base-structure.ldif + admin-entry.ldif）
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "ou=people,dc=glseven,dc=com" "(objectClass=*)" dn uid mail'
# 期望 dn: uid=admin,ou=people,dc=glseven,dc=com；dn: uid=demo,ou=people,dc=glseven,dc=com
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "ou=groups,dc=glseven,dc=com" "(objectClass=*)" dn cn member'
# 期望 cn=glseven-admins、cn=glseven-users 及其 member
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "dc=glseven,dc=com" "(uid=admin)" dn uid'
# 期望返回 uid=admin,ou=people,... 与 cn=admin,dc=glseven,dc=com（后者带 uid=admin，供 PLA 登录）

# 389 与 636（LDAPS）探活
docker exec -e LDAP_PW openldap sh -c 'ldapsearch -x -H ldap://127.0.0.1:389 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "dc=glseven,dc=com" -s base dn'
docker exec -e LDAP_PW -e LDAPTLS_REQCERT=never openldap sh -c 'ldapsearch -x -H ldaps://127.0.0.1:636 -LLL -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -b "dc=glseven,dc=com" -s base dn'
# 期望两者都返回根 DSE/根条目；636 成功说明 TLS 证书与 ldaps://:636 均就绪
for p in 389 636; do timeout 3 bash -c "</dev/tcp/127.0.0.1/$p" 2>/dev/null && echo "OK stream $p" || echo "FAIL stream $p"; done
```

- 若 `ldapsearch` 在镜像内不存在（`command -v` 为空）导致 healthcheck 失败：停止并记录镜像实际可用工具（`docker exec openldap sh -c 'ls /usr/bin /usr/local/bin | head -50'`），把现象回报 owner 再决定探针改法（`security/docker-compose.yml:49` 的 healthcheck 行），不要盲目改探针。
- **非 fresh 卷 / 自动种子未导入时的手动 LDIF 导入路径**（README「统一账号（SSO）」）：

  ```bash
  LDAP_PW="$(envget LDAP_ADMIN_PASSWORD)"; export LDAP_PW
  # base（重复执行报 alreadyExists 属预期）
  docker cp security/openldap/bootstrap/10-base-structure.ldif openldap:/tmp/
  docker exec -e LDAP_PW openldap sh -c 'ldapadd -x -H ldap://127.0.0.1:389 -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -f /tmp/10-base-structure.ldif'
  # PLA 登录条目
  docker cp security/openldap/bootstrap/admin-entry.ldif openldap:/tmp/
  docker exec -e LDAP_PW openldap sh -c 'ldapadd -x -H ldap://127.0.0.1:389 -D "cn=admin,dc=glseven,dc=com" -w "$LDAP_PW" -f /tmp/admin-entry.ldif'
  ```

  全新卷自动导入失败（例如挂载路径/日志报错）时也可用上面两条手动补；先确认 `openldap/data`、`openldap/config` 首启为空（旧目录已改名为 `*.pre-20261227`）。
- **phpLDAPadmin 验收**：

  ```bash
  docker inspect -f '{{.State.Health.Status}}' php-ldap-admin    # 期望 healthy
  curl_host php-ldap-admin.glseven.local 8080 /                  # 期望 200（登录页）
  docker logs php-ldap-admin 2>&1 | tail -20
  ```

  浏览器打开 `http://php-ldap-admin.glseven.local:8080`：USER ID 填 `admin`、口令填 profile 的 `LDAP_ADMIN_PASSWORD`（既有开发默认口令即 `admin-entry.ldif` 的 SSHA 哈希对应口令，口令值以 `.env.sit` 为准，不在此记录）；期望登录成功并看到 `dc=glseven,dc=com` 树、`ou=people`（admin/demo）、`ou=groups`。可新建一个临时条目再删除以验证写权限（rootDN 全权）；登录方式说明见 `security/env/phpldapadmin.env`（uid 模式 `admin` 等效完整 DN `cn=admin,dc=glseven,dc=com`）。若登录报 DN 不存在/认证失败：检查 `admin-entry.ldif` 是否已导入、`LDAP_ADMIN_PASSWORD` 是否与哈希匹配、`docker logs php-ldap-admin`。
- 消费方联调：RabbitMQ LDAP 登录（6.2.4）、Keycloak LDAP federation（6.2.15）、portal 389/636 stream（6.1）均通过后，OpenLDAP v2 才算验收完成。

#### 6.2.11 Keycloak（`keycloak/keycloak:26.8.4`，全新 `keycloak` 库）

```bash
docker inspect -f '{{.State.Health.Status}}' keycloak          # 期望 healthy（首启 Flyway/Liquibase 迁移可能 1-3 分钟）
docker run --rm --network glseven curlimages/curl:8.23.0 -fsS http://keycloak:9000/health/ready
# 期望 JSON 顶层 "status": "UP"
curl -sS -H 'Host: keycloak.glseven.local' http://127.0.0.1:8080/realms/glseven/.well-known/openid-configuration | head -c 200
# 期望 200 且包含 "issuer":"http://keycloak.glseven.local:8080/realms/glseven"
docker logs keycloak 2>&1 | grep -iE 'liquibase|flyway|migration|error|fatal|exception' | tail -40
# 期望迁移完成且无 JDBC/MySQL 驱动错误；若出现 Unknown column/Table doesn't exist、CommunicationsException、Public Key Retrieval 等：记录（MySQL 26.10 驱动兼容未核实项）并回报
```

- 管理台登录：`http://keycloak.glseven.local:8080/admin/`，用户 `admin`、口令为 profile 的 `KEYCLOAK_ADMIN_PASSWORD`（经 `KC_BOOTSTRAP_ADMIN_PASSWORD` 注入；全新 `keycloak` 库首启生效）。
- 验收：Realm `glseven` 已由 `runtime/keycloak/glseven-realm.json`（挂载到 `/opt/keycloak/data/import/glseven-realm.json`）导入；Clients 中存在 `grafana`、`gitlab`、`portainer`；User Federation 中 `openldap` 已配置且 “Test connection”/“Test authentication” 成功，Users 能同步到 LDAP 的 `admin`/`demo`；三个 OIDC 客户端分别通过 Grafana（6.2.9）、GitLab（6.2.17）、Portainer（见下）登录验证。
- **Portainer OIDC（必须手工配置）**：Portainer 重建后不存在持久配置，需在其 UI 手工开启 OIDC——Settings → Authentication → OAuth：Client ID 填 `portainer`，Client secret 填 profile 的 `KEYCLOAK_CLIENT_SECRET_PORTAINER`（与 runtime realm JSON 中 `portainer` client 一致），Authorization/Access token/Resource URL 分别为 `http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/auth`、`.../token`、`.../userinfo`，Scopes `openid profile email`，User identifier 推荐 `email`（详见 README「Portainer OIDC 配置」）；保存后注销并用 “Login with OAuth” 验证。Keycloak realm 中 `portainer` client 的 redirectUris 已含 `http://portainer.glseven.local:9000/`。
- 26.8 breaking 对照（Admin REST 仅 `view-clients` 不回传 secret；RP-initiated logout `initiating_idp`；X.509 CA Subject DN；SMTP StartTLS 强制；mapper 管理限 realm admin；loopback redirect 仅字面 IP）：本次 realm 仅 grafana/gitlab/portainer 三个 OIDC client + LDAP federation，逐项以实际登录验证；若 OIDC 登录失败记录并回报。

#### 6.2.12 Nacos（`nacos/nacos-server:v3.3.1`，全新 `nacos_devtest` schema）

```bash
docker inspect -f '{{.State.Health.Status}}' nacos            # 期望 healthy
docker run --rm --network glseven curlimages/curl:8.23.0 -fsS http://nacos:8080/v3/console/health/readiness
# 期望 readiness 成功（HTTP 200）
curl_host nacos.glseven.local 8080 /                            # 期望 200（控制台）
docker logs nacos 2>&1 | grep -iE 'error|exception|Unknown column|Table .* doesn|SQLSyntaxError|CommunicationsException|Public Key' | tail -40
```

- **MySQL schema/初始化核对**：`infra/mysql/docker-entrypoint-initdb.d/10-create-users.sh` 先建 `nacos_devtest` 库与 `nacos@%` 用户（口令取容器环境 `MYSQL_NACOS_PASSWORD`，由 compose 从 profile `NACOS_SERVICE_PASSWORD` 注入）；随后官方 entrypoint 按文件名顺序执行 `nacos-mysql.sql`（`USE nacos_devtest;` 建 13 张表：`config_info`、`config_info_gray`、`config_tags_relation`、`group_capacity`、`his_config_info`、`tenant_capacity`、`tenant_info`、`users`、`roles`、`permissions`、`pipeline_execution`、`ai_resource`、`ai_resource_version`）。核对命令：

  ```bash
  docker exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=\"nacos_devtest\";"'
  # 期望 13；并可核对某客户端连接用的 nacos 用户能读表：
  docker exec mysql sh -c 'mysql -unacos -p"$MYSQL_NACOS_PASSWORD" -N -e "SELECT COUNT(*) FROM nacos_devtest.config_info;"'
  docker logs mysql 2>&1 | grep -iE 'nacos-mysql|10-create-users|error' | tail -20
  ```

- 未核实项「Nacos 3.3.1 schema DDL 差异与 `MYSQL_SERVICE_*` 兼容」：若 Nacos 启动失败或日志出现 `Unknown column` / `Table 'nacos_devtest.xxx' doesn't exist` / `SQLSyntaxErrorException` / 无法连接 MySQL：从 Nacos 3.3.1 官方发布包（`nacos-server-3.3.1.tar.gz` 的 `conf/mysql-schema.sql`）对比仓库 `infra/mysql/docker-entrypoint-initdb.d/nacos-mysql.sql`，把缺失的 DDL 手工应用到 `nacos_devtest`：

  ```bash
  # 示例：把 3.3.1 新增/变更 DDL 存到 /tmp/nacos-3.3.1-delta.sql 后应用（不要直接覆盖已有表）
  docker exec -i mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" nacos_devtest' < /tmp/nacos-3.3.1-delta.sql
  docker compose --env-file .env.sit -f platform/docker-compose.yml restart nacos
  ```

  同时记录差异并回报 owner（仓库 schema 文件可能需要后续更新提交）。
- 登录与功能：打开 `http://nacos.glseven.local:8080`，首次访问按控制台提示初始化管理员口令（Nacos 3 首次初始化；口令记入部署记录/密码库，不要提交）；登录后新建一个测试配置并回读、确认服务列表/命名空间可用；检查 Prometheus `nacos` job up（6.2.6）。`NACOS_AUTH_TOKEN` 已由 compose 从 profile 注入（6.1/3.5 校验 ≥32 字节）。

#### 6.2.13 xxl-job-admin（`xuxueli/xxl-job-admin:3.5.0`，全新 `xxl_job` schema）

```bash
docker inspect -f '{{.State.Health.Status}}' xxl-job-admin     # 期望 healthy
curl_host xxl-job-admin.glseven.local 8080 /xxl-job-admin/actuator/health   # 期望 200 {"status":"UP"}
docker logs xxl-job-admin 2>&1 | grep -iE 'Invalid bound statement|error|exception|Started' | tail -40
# 期望有 Started 日志、无 mapper（Invalid bound statement）与 JDBC 驱动错误
```

**schema 与上游 3.5.0 核对**（`infra/mysql/docker-entrypoint-initdb.d/tables_xxl_job.sql`）：

```bash
docker exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "
  SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=\"xxl_job\";
  SHOW COLUMNS FROM xxl_job.xxl_job_group;
  SHOW COLUMNS FROM xxl_job.xxl_job_info LIKE \"name\";
  SHOW INDEX FROM xxl_job.xxl_job_log WHERE Key_name=\"i_alarm_status\";
  SELECT id, app_name, name, access_token FROM xxl_job.xxl_job_group ORDER BY id;
  SELECT id, username, role FROM xxl_job.xxl_job_user;"'
# 期望：表数 8；xxl_job_group 有 name/access_token 列且 i_app_name 唯一键；xxl_job_info 有 name 列；
#       xxl_job_log 有 i_alarm_status 索引；2 条执行器种子（xxl-job-executor-sample、xxl-job-executor-sample-ai）初始 access_token=default_token；
#       用户种子 admin（role=1）。
```

- **执行器 access_token 更新**（上游种子是 `default_token`，必须替换为 profile 的 `XXL_JOB_GROUP_ACCESS_TOKEN`；无全局 token，profile 键不注入任何容器，只用于此 SQL）：

  ```bash
  XXL_TOKEN="$(envget XXL_JOB_GROUP_ACCESS_TOKEN)"
  printf "UPDATE xxl_job_group SET access_token = '%s' WHERE app_name IN ('xxl-job-executor-sample','xxl-job-executor-sample-ai');\n" "$XXL_TOKEN" |
    docker exec -i mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" xxl_job'
  # 验证两行都已更新为 profile 值（输出两行 updated=1），且不存在 default_token（输出 0）
  printf "SELECT app_name, access_token = '%s' AS updated FROM xxl_job_group ORDER BY id;\nSELECT COUNT(*) AS still_default FROM xxl_job_group WHERE access_token = 'default_token';\n" "$XXL_TOKEN" |
    docker exec -i mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" xxl_job'
  unset XXL_TOKEN
  ```

- 管理台：打开 `http://xxl-job-admin.glseven.local:8080/xxl-job-admin/`，用上游种子默认管理员 `admin` / `123456`（`tables_xxl_job.sql` 中为 SHA-256 哈希；上游 3.5.0 默认口令）登录，**立即在「用户管理」修改密码**并记入部署记录；确认「执行器管理」中 2 个执行器显示且 AccessToken 已更新；确认无外部执行器（owner 已确认仓库外无执行器/外部消费方；若发现其他执行器，按其 app_name 同样更新 `access_token`）。
- 未核实项「xxl-job 3.5.0 其余 `application.properties` 属性/mapper 路径与外部执行器」：确认 `application.properties` 无 `xxl.job.accessToken`、`mybatis.mapper-locations=classpath:/mapper/**/*Mapper.xml`，启动日志无 mapper/属性错误；外部执行器为无（记录）。若登录报 `Invalid bound statement` 或调度异常，检查日志/mapper 路径并回报。

#### 6.2.14 Nexus（`sonatype/nexus3:3.99.2`，全新卷）

```bash
docker inspect -f '{{.State.Health.Status}}' nexus3             # 期望 healthy
curl_host nexus3.glseven.local 8081 /service/rest/v1/status     # 期望 200
docker logs nexus3 2>&1 | grep -iE 'encrypt|migrat|error|fatal|exception' | tail -40
# 全新卷由 3.99 初始化，自动使用 SHA-256 加密，无 3.96→3.99 存量迁移；确认无启动/迁移异常日志
```

- 初始管理员口令：`docker exec nexus3 cat /nexus-data/admin.password`（只读一次），浏览器打开 `http://nexus3.glseven.local:8081` 用 `admin` + 该口令登录并按提示立即修改；新口令记入密码库/部署记录，不要写进仓库。修改后在 UI 验证 Admin/仓库/凭证可用。
- 全新卷需恢复的宿主配置（旧卷配置不保留，按 bootstrap runbook 重建）：`docker-hosted` 等仓库与 LDAP 配置（README「Nexus LDAP 配置（UI 一次）」：Hostname `openldap`、Port `389`、Search base `dc=glseven,dc=com`、Bind DN `cn=admin,dc=glseven,dc=com`、口令=profile `LDAP_ADMIN_PASSWORD`、User relative DN `ou=people`、Object class `inetOrgPerson`、User ID `uid`、Group base DN `ou=groups`、Group object class `groupOfNames`、Group ID `cn`、Member `${dn}`；Test connection / Test user login `demo`（用 LDAP 现有人员口令））；随后用幂等脚本恢复 Docker Hub/npm/pypi 代理：

  ```bash
  read -r -s -p 'Nexus admin password: ' NEXUS_PASSWORD; echo
  NEXUS_URL=http://127.0.0.1:8081 NEXUS_PASSWORD="$NEXUS_PASSWORD" bash common/setup-nexus-mirrors.sh
  unset NEXUS_PASSWORD
  # 期望 repositories: docker-hub / npm-proxy / pypi-proxy 创建或已存在
  ```

- 验证 `/service/rest/v1/status`、LDAP 登录、仓库/代理/凭证可用；记录未核实项「Nexus 3.96→3.99 直跳路径」（本次为全新卷，直接 3.99.2；存量直跳未演练，记录为「未适用（全新卷）」）。

#### 6.2.15 Portainer（`portainer/portainer-ce:2.45.6`，全新卷）

```bash
docker inspect -f '{{.State.Status}}' portainer                # 期望 running（镜像无探针，无 healthcheck）
curl_host portainer.glseven.local 9000 /                        # 期望 200（或首次设置管理员页）
docker logs portainer 2>&1 | tail -20
```

- 全新卷首次打开 `http://portainer.glseven.local:9000` 会要求在 5 分钟内创建本地 admin 口令；创建后按 6.2.11 的「Portainer OIDC（必须手工配置）」配置 Keycloak OAuth（Client ID `portainer`、secret=profile `KEYCLOAK_CLIENT_SECRET_PORTAINER`），注销后用 OAuth 登录验证；确认端点（local Docker）与 stacks 可见可用。

#### 6.2.16 Adminer（`adminer:6.3.2`）与 mongo-express（`1.0.2`，不变）

```bash
docker inspect -f '{{.State.Health.Status}}' adminer             # 期望 healthy
curl_host adminer.glseven.local 8080 /                           # 期望 200
# 浏览器登录 Adminer：System=MySQL，Server=mysql，Username=root，Password=MYSQL_ROOT_PASSWORD；
# 确认能看到 xxl_job / nacos_devtest / keycloak 库并执行 SELECT VERSION() 得 26.10.0（Adminer 6.1/6.2 breaking 未核实项在此回归）
```

- **mongo-express**（`platform/docker-compose.yml`，沿用 `mongo-express:1.0.2`，见 6.2.3）：`docker inspect -f '{{.State.Health.Status}}' mongo-express` 期望 healthy；`curl_host mongo-express.glseven.local 8081 /` 用 profile `MONGO_EXPRESS_USERNAME`/`MONGO_EXPRESS_PASSWORD` 登录并浏览 Mongo 数据库；若出现 Mongo 9.0 兼容问题（连接/驱动错误）记录并回报，不自行升级到 RC。

#### 6.2.17 GitLab（`gitlab/gitlab-ce:19.7.0-ce.0`，全新卷）与 gitlab-runner（`v19.7.0`）

```bash
docker inspect -f '{{.State.Health.Status}}' gitlab             # 期望 healthy（首次 reconfigure 5-15 分钟）
curl_host gitlab.glseven.local 8080 /-/readiness                # 期望 200
docker exec gitlab cat /opt/gitlab/embedded/service/gitlab-rails/VERSION   # 期望 19.7.0
docker exec gitlab gitlab-ctl status                            # 期望各服务 run/up
docker logs gitlab 2>&1 | grep -iE 'migrat|error|fatal|exception' | tail -40
```

- 全新卷：初始 root 口令 `docker exec gitlab cat /etc/gitlab/initial_root_password`（读取后立即用 root 登录 `http://gitlab.glseven.local:8080` 修改；该文件 24 小时后自动删除）；验证 19.7.0 启动迁移完成日志。
- **全新 GitLab 数据卷会丢失原项目/runner 配置**：按 `docs/runbooks/sit-cicd-bootstrap.md` 重新完成引导（1.2 修改 root 口令、1.3 注册 runner、1.5 Nexus 配置、1.6 建组 `glseven`/项目 `glseven-docker`/push mirror、1.7 首条流水线验证；CI 变量如 `RELEASE_TOKEN` 等在新 GitLab 中需重新配置）；这些属于“恢复正常 CI 部署状态”（Step 8）。
- **Runner**：全新 `gitlab-runner/config` 无 `config.toml`，需按 bootstrap 1.3 用新 GitLab 的 runner token 注册；确认 `config.toml` 中 `url = "http://gitlab:8080"`、`network_mode = "glseven"`、`extra_hosts = ["gitlab.glseven.local:172.18.6.1"]`，三个 host volume 按原路径挂载；`docker exec gitlab-runner gitlab-runner list`、`docker exec gitlab-runner gitlab-runner --version`（期望 19.7.0）；GitLab Admin → Runners 显示 online，并跑一个测试 job 成功。
- **GitLab OIDC**：`platform/gitlab/gitlab.rb` 已配置 Keycloak openid_connect（secret 由 `GITLAB_OIDC_SECRET` 从 profile `KEYCLOAK_CLIENT_SECRET_GITLAB` 注入）；验证 `http://gitlab.glseven.local:8080/users/sign_in` 出现 Keycloak 登录入口并完成 OIDC 回调（首次 reconfigure 自动应用 `gitlab.rb`；若改过 `gitlab.rb` 需 `up -d --force-recreate gitlab` 再 `gitlab-ctl reconfigure`，见 bootstrap runbook 注意）。
- 未核实项「GitLab 19.7 release notes 细项」：确认 19.6.1→19.7.0 直达迁移日志无错误、readiness 200、版本 19.7.0（本次全新卷无存量 DB 迁移，记录为「未适用（全新卷）」）。

#### 6.2.18 MoonTV（`ghcr.io/moontechlab/lunatv:v100.1.3`，不升级）与 iPTV（`akiralereal/iptv:5.30.0`）

```bash
docker inspect -f '{{.State.Health.Status}}' moontv             # 期望 healthy
docker inspect -f '{{.State.Health.Status}}' iptv               # 期望 healthy
curl_host moontv.glseven.local 3000 /                           # 期望 200/302 后页面可达
curl_host iptv.glseven.local 1905 /                             # 期望 200
curl_host iptv.glseven.local 1905 /admin                        # 期望 200/302 后可打开管理后台
curl_host iptv.glseven.local 1905 /interface.m3u                # 期望 200（M3U 输出）
docker logs moontv 2>&1 | tail -20
docker logs iptv 2>&1 | tail -20
```

- MoonTV 登录：`http://moontv.glseven.local:3000`，`MOONTV_USERNAME` / `MOONTV_PASSWORD`（来自 profile）；确认能连 Redis（`REDIS_PASSWORD` 经 `REDIS_URL` 注入）并正常打开页面/播放列表。
- iPTV：浏览器打开 `http://iptv.glseven.local:1905/admin` 确认后台可登录/配置（`iptv/data`、`iptv/migu` 已全新重建）；访问 `/interface.m3u` 确认订阅输出；未核实项「iptv 4.15→4.84 中间变更」记录：后台与订阅输出正常/异常及现象。

#### 6.2.19 门户 nginx（`nginx:1.30.9`）与全部子域入口

```bash
docker exec nginx nginx -t
docker inspect -f '{{.State.Health.Status}}' nginx              # 期望 healthy
# 逐子域探活（HTTP 状态；3xx/401 对登录类入口可接受，重点是无 5xx）
curl_host portal.glseven.local 8080 /                           # 200
curl_host adminer.glseven.local 8080 /                          # 200
curl_host mongo-express.glseven.local 8081 /                    # 401（basic auth 受保护；浏览器用 profile 凭据登录）
curl_host rabbitmq.glseven.local 15672 /                        # 200
curl_host php-ldap-admin.glseven.local 8080 /                   # 200
curl_host keycloak.glseven.local 8080 /realms/glseven/.well-known/openid-configuration   # 200
curl_host nacos.glseven.local 8080 /                            # 200
curl_host xxl-job-admin.glseven.local 8080 /xxl-job-admin/actuator/health   # 200
curl_host nexus3.glseven.local 8081 /service/rest/v1/status     # 200
curl_host gitlab.glseven.local 8080 /-/readiness                # 200
curl_host portainer.glseven.local 9000 /                        # 200
curl_host prometheus.glseven.local 9090 /-/healthy              # 200
curl_host grafana.glseven.local 3000 /api/health                # 200
curl_host elk.glseven.local 9200 /                              # 200
curl_host elk.glseven.local 5601 /api/status                    # 200
curl_host moontv.glseven.local 3000 /                           # 200/302
curl_host iptv.glseven.local 1905 /                             # 200
```

- 15 条 stream 已由 6.1 的 TCP 端口循环验证（2222、3306、6379、27017、5673、1883、15675、9092、29092、389、636、8848、9848、5000、5001）；门户 15 张卡片逐一人工点击确认（6.1）；浏览器逐个打开上述子域（需 README hosts 清单 21 个主机名）确认无 502/504/默认页。

### 6.3 未核实清单逐项结论（执行时填写）

| 未核实项（spec 5.5 / 任务补充） | 验证位置 | 结论（执行时填，2026-12-28 宿主 192.168.31.100 实测） |
|---|---|---|
| MySQL 26.10 的 LTS/Innovation 标签归属、JDBC 驱动兼容性（xxl-job/nacos/keycloak） | 6.2.1、6.2.12、6.2.15、6.2.16 | 通过：mysql:26.10.0 healthy；xxl-job 3.5.0 / Nacos 3.3.1 / Keycloak 26.8.4 均正常连库、建表与启动，无驱动/Public Key Retrieval 错误；Adminer 6.3.2 healthy 200（浏览器登录查询待 owner 人工确认）。 |
| MongoDB 9.0 与 mongodb_exporter 0.56.0 / mongo-express 1.0.2 | 6.2.3、6.2.7 | 通过：mongo 9.0.9 healthy，FCV 9.0，`mongodb_up{cluster_role="mongod"} 1`；mongo-express healthy，未认证 401（浏览器用 profile 凭据登录待 owner 确认）。 |
| RabbitMQ 4.4.2 内置 Erlang 版本、feature flags | 6.2.4 | 通过：OTP 29，37 个 feature flags 已启用；LDAP 登录 admin 成功（`is_internal_user:false`），管理 UI 200，5673/1883/15675 正常。 |
| Kafka 4.4.0 旧 healthcheck 脚本（`kafka-broker-api-versions.sh`）可用性 / `kafka-cluster.sh api-versions` 回退 | 6.2.5 | 通过：`/opt/kafka/bin/kafka-broker-api-versions.sh` 存在，healthcheck 正常，无需回退；`kafka-cluster.sh api-versions` 亦可用；metadata.version 4.4-IV2，29092 可达。 |
| node-exporter 1.13.1 全部 `--path.*` flag | 6.2.7 | 通过：node-exporter 1.13.1 正常启动，`node_exporter_build_info`/`node_cpu_seconds_total` 正常；仅有无害的 udev 目录 WARN。 |
| cadvisor 0.50–0.61 中间 breaking（含 gcr.io→ghcr.io 镜像源） | 6.2.7 | 通过（含修复）：ghcr.io/google/cadvisor:v0.62.0 启动正常，但默认 disk 指标组扫描宿主 overlay2 需 1–2 分钟，导致 `/metrics` 超时、Prometheus cadvisor target down；已加 `--disable_metrics=disk`（commit 7bf13b5），修复后 `/metrics` ~1s、target up，cpu/memory/oom 指标保留（container_fs_* 已禁用，仪表盘/规则未使用）。 |
| filebeat 9.6.0 与 ES 9.5.9 兼容矩阵（失败回退 9.5.9） | 6.2.8 | 通过：filebeat 9.6.0 `filebeat test output` → talk to server OK / version 9.5.9，容器 healthy，无兼容错误；不回退 9.5.9。 |
| sebp/elk 9.5.9 changelog / 启动与 Kibana | 6.2.8 | 通过：ES 9.5.9 healthy（无 bootstrap 致命错误），Kibana `/api/status` 200；`setup-kibana.sh` 首次执行暴露脚本 bug（无 data view 时 pipefail 静默退出），已修（commit 237c9ea）并验证 data view `filebeat-*` 存在；`filebeat-*` 索引 69536 条；`elk/data` 属主 991、权限 705（期望 755，无害偏差）。 |
| Nacos 3.3.1 schema DDL 差异与 `MYSQL_SERVICE_*` 兼容 | 6.2.12 | 通过（含修复）：仓库 schema 缺 3.3.1 新增的 `ai_resource_search_document`、`ai_resource_search_chunk`、`ai_resource_task` 三表，导致日志报 `Table 'nacos_devtest.ai_resource_task' doesn't exist` 与 AI 索引回填失败；已手工应用官方 3.3.1 DDL（现 16 表）并把 DDL 追加到 `infra/mysql/docker-entrypoint-initdb.d/nacos-mysql.sql`（commit a1d93e5），应用后日志无新错误；首启内置 AI 资源导入（2246 条 config）期间出现 19 条 socketTimeout=3000ms 写入超时（瞬时，导入完成）；readiness 200、控制台 200、`MYSQL_SERVICE_*` 兼容。 |
| xxl-job 3.5.0 其余 `application.properties` 属性/mapper 路径与外部执行器 | 6.2.13 | 通过：`/application.properties` 无 `xxl.job.accessToken`，`mybatis.mapper-locations=classpath:/mapper/**/*Mapper.xml`；日志有 Started、无 Invalid bound statement/mapper/JDBC 错误；外部执行器：无（owner 已确认）。 |
| xxl-job 3.5 schema、种子默认管理员口令、执行器 access_token 更新 | 6.2.13 | 通过：8 表；`xxl_job_group` 含 name/access_token 与 `i_app_name` 唯一键，`xxl_job_info` 含 name，`xxl_job_log` 含 `i_alarm_status` 索引；种子 admin(role=1)；2 个执行器 `access_token` 已从 `default_token` 更新为 profile `XXL_JOB_GROUP_ACCESS_TOKEN`（updated=1×2，still_default=0）。默认口令 `admin/123456` 登录后修改待 owner 人工完成。 |
| Nexus 3.96→3.99 直跳路径（本次全新卷）与 SHA-256 加密状态 | 6.2.14 | 通过（全新卷）：nexus3 3.99.2 healthy、`/service/rest/v1/status` 200，全新卷由 3.99 直接初始化，无存量迁移；3.96→3.99 直跳未演练，记为「未适用（全新卷）」。初始管理员口令修改、LDAP 与代理仓库恢复待 owner 人工完成。 |
| GitLab 19.7 release notes 细项 | 6.2.17 | 通过（全新卷）：gitlab 19.7.0-ce.0 healthy、`/-/readiness` 200、VERSION 19.7.0、`gitlab-ctl status` 9 个服务全部 run；19.6.1→19.7.0 存量迁移记为「未适用（全新卷）」。全新卷 bootstrap（root 口令、runner 注册、组/项目/CI 变量）待按 `sit-cicd-bootstrap.md` 完成。 |
| Adminer 6.1/6.2 breaking（6.3.2 登录/查询） | 6.2.16 | 部分确认：adminer 6.3.2 healthy、子域 200；浏览器登录与 `SELECT VERSION()` 待 owner 人工确认。 |
| iptv 4.15→4.84 中间变更（5.30.0） | 6.2.18 | 通过：iptv 5.30.0 healthy，`/`、`/admin`、`/interface.m3u` 均 200；日志显示加载 65 个分组、1101 个频道。 |
| OpenLDAP v2 healthcheck `ldapsearch` PATH、旧 env 兼容性、seed LDIF 实际导入与消费方联调 | 6.2.10、6.2.4、6.2.11 | 通过：`/usr/bin/ldapsearch`（2.6.15）存在，healthcheck healthy；fresh 卷自动导入 base、ou=people（admin/demo）、ou=groups（glseven-admins/glseven-users）、`cn=admin` 带 uid=admin；389/636 绑定均成功；TLS 自签证书 SAN 正确（certs 目录属组 0、证书权限 604，与文档 911:911/644 有偏差但功能正常）；RabbitMQ LDAP 登录成功；Keycloak LDAP federation `openldap` 已同步 admin/demo；phpLDAPadmin healthy 200（浏览器登录待 owner 确认）。 |
| Keycloak 26.8.0 其余 breaking 对照 realm 配置；Portainer OIDC 手工配置 | 6.2.11、6.2.9、6.2.17 | 通过（接口层）：Keycloak 26.8.4 healthy、`/health/ready` UP、OIDC discovery 200；realm `glseven` 已导入，clients 含 `grafana`/`gitlab`/`portainer`，secret 与 profile 一致；LDAP federation 已配置；Grafana oauth secret 已注入、6 个仪表盘；GitLab 登录页含 Keycloak 入口。浏览器端 Grafana/GitLab/Portainer OIDC 登录与 Portainer OIDC 手工配置待 owner 完成。 |
| filebeat 9.6.0 / 回退、OpenLDAP TLS、MySQL 驱动、Nacos schema、Kafka healthcheck 等异常与回退记录 | 6.2.1–6.2.17 | 异常与修复：cadvisor disk 指标（7bf13b5）、Nacos 3.3.1 缺表（a1d93e5，宿主已手工应用 DDL）、setup-kibana 全新卷静默退出（237c9ea）、Nacos 首启 AI 资源导入瞬时超时、ELK data 目录权限 705、OpenLDAP 证书权限 604（后两者无害）；filebeat 无回退；未触发任何回滚。 |
| 所有回滚流程演练（记录是否演练/仅按步骤核对） | Step 7 | 未演练：验收全部通过，仅按 7.1/7.2 步骤核对；旧数据目录 `*.pre-20261227` 与 `.env.sit.pre-20261227` 保留待 owner 确认后归档/删除。 |

### 6.4 执行记录（2026-12-28）

- **宿主**：192.168.31.100（LEGION），部署目录 `/vol1/1000/glseven-docker`，`--profile sit`，Docker 28.5.2 / Compose 2.40.3。
- **起点 / 终点**：升级前 commit `62c007fc6e6f643b88997e9142f893d3147dfd62`（记录于 `/vol1/1000/pre-upgrade-20261227.sha`）；执行时先检出 `89d1ae3`，执行中修复提交 `7bf13b5`（cadvisor）、`a1d93e5`（Nacos schema）、`237c9ea`（setup-kibana），最终宿主工作树为 `237c9ea`（detached HEAD，与 `origin/develop` 一致）。
- **凭据**：`.env.sit` 600、保留原口令并补齐 22 个新键、移除退役 `XXL_JOB_ACCESS_TOKEN`；`LDAP_ADMIN_PASSWORD_HASH` 用 `slappasswd` 生成；`XXL_JOB_GROUP_ACCESS_TOKEN` 用 `openssl rand -hex 24` 生成；`.env.sit.pre-20261227` 与 `.env.sit.with-old-xxl.*` 备份保留（600）。
- **数据卷**：全新卷初始化；旧目录统一改名 `*.pre-20261227`（mysql redis mongo rabbitmq kafka prometheus grafana elk nexus3 portainer gitlab gitlab-runner openldap phpldapadmin iptv nacos xxl-job-admin）；备份在 `/vol1/1000/docker_volume/backup/20261228-054826`、`rabbitmq-definitions-20261227.json`、`ldap-v1-20261227.ldif`。
- **启动**：`shutdown.sh --profile sit` → 6 域 `compose config -q` → `startup.sh --profile sit`（日志 `/vol1/1000/startup-20261227.log`，preflight 仅预期弱口令 WARN，无缺失/明文 WARN）；lunatv 经 `ghcr.nju.edu.cn` 镜像拉取；OpenLDAP TLS 证书由 `ensure_openldap_tls_certs` 生成；runtime 文件权限正确（0:0 700；999:999 600；65534:65534 600；1000:1000 600）。
- **6.1–6.2 结果**：29 个容器全部 Up（有 healthcheck 的全部 healthy）；`nginx -t` OK；`ci/smoke-test.sh` → `Smoke: OK`；门户 15 卡片 / 15 stream 端口全部可达；6.2.1–6.2.19 逐项通过（浏览器人工项见下）。
- **预期外告警/修复**：cadvisor v0.62.0 disk 指标导致抓取超时（7bf13b5）；Nacos 3.3.1 缺 3 张 AI 表（a1d93e5 + 宿主手工 DDL）；`setup-kibana.sh` 全新卷静默退出（237c9ea）；Nacos 首启内置 AI 资源导入 19 条瞬时写入超时；`elk/data` 权限 705、OpenLDAP 证书权限 604（无害偏差，已记录）。
- **待 owner 人工完成（浏览器/一次性口令）**：Portainer 首次管理员创建（5 分钟窗口，超时需重启 portainer 重开）与 OIDC 配置；GitLab root 初始口令修改与按 `docs/runbooks/sit-cicd-bootstrap.md` 完成 runner 注册/组/项目/CI 变量/首条流水线；Nexus 初始管理员口令修改、LDAP 与 `setup-nexus-mirrors.sh`；Nacos 控制台首次管理员口令初始化；xxl-job `admin/123456` 登录后改密；Grafana/GitLab/Portainer 的 Keycloak OIDC 登录验收；Adminer 登录查询；phpLDAPadmin 登录。
- **回滚**：未触发。快照与备份在 owner 确认前保留。

## 7. 回滚

总原则：每个组件 `停止新服务 → 恢复旧目录（*.pre-20261227 改回原名；新失败目录挪开）→ 切回完整旧 commit 工作树（旧 compose/脚本/env/config/init.sql，旧镜像）→ 重新启动`。本次直接重建，旧数据卷未被改写，因此回滚以旧目录 + 旧镜像 tag + 旧完整工作树与旧配置（含 `.env.sit` 备份）为准；**不要执行 `docker system prune`/删除旧镜像**，否则回滚无法离线拉起旧镜像。**不能只回退单个 compose 文件**：旧 commit 的 compose 依赖同树内 tracked 的 `*/env/*.env`、`init.sql` 与旧配置挂载，必须整树恢复。

### 7.1 整栈回滚（推荐，验收失败时）

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
PRE_UPGRADE_SHA="$(sudo cat /vol1/1000/pre-upgrade-20261227.sha)"
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
DOCKER_VOLUME="$(envget DOCKER_VOLUME)"
echo "DOCKER_VOLUME=$DOCKER_VOLUME"

# 1) 停掉新栈（当前仓库/当前 .env.sit）
sudo bash shutdown.sh --profile sit

# 2) 恢复旧数据目录：新目录改名 *.failed-20261227，旧快照改回原名
for d in mysql redis mongo rabbitmq kafka prometheus grafana elk nexus3 portainer gitlab gitlab-runner openldap phpldapadmin iptv nacos xxl-job-admin runtime; do
  if [ -e "$DOCKER_VOLUME/$d.pre-20261227" ]; then
    [ -e "$DOCKER_VOLUME/$d" ] && sudo mv "$DOCKER_VOLUME/$d" "$DOCKER_VOLUME/$d.failed-20261227"
    sudo mv "$DOCKER_VOLUME/$d.pre-20261227" "$DOCKER_VOLUME/$d"
    echo "restored $d"
  fi
done

# 3) 恢复旧 profile（包含退役 XXL_JOB_ACCESS_TOKEN 与旧键值；文件仍为 600）
cp -p .env.sit .env.sit.failed-20261227
cp -p .env.sit.pre-20261227 .env.sit
chmod 600 .env.sit

# 4) 切回升级前 commit（旧 compose/脚本/镜像 tag）并用旧脚本启动
git -c safe.directory="$PWD" checkout -f "$PRE_UPGRADE_SHA"
sudo chown -R 1000:1000 /vol1/1000/glseven-docker
sudo bash startup.sh --profile sit

# 5) 旧版本 smoke 与关键检查
bash ci/smoke-test.sh
```

- 旧镜像若曾在宿主被清理，先 `docker compose --env-file .env.sit -f <域>/docker-compose.yml pull`（旧 commit 的 compose 使用旧 tag）；不要用新版本标签替代。
- 回滚后 `external_url`/GitLab 等仍使用旧数据卷；若旧 GitLab/Keycloak/MySQL 数据目录完整，服务恢复为升级前状态。

### 7.2 按组件回滚（不推荐；须先恢复完整旧工作树，默认仍走 7.1）

**默认采用 7.1 整栈回滚。** 7.2 不是“只换一个 compose 文件”的原地降级：升级前 commit 的旧 compose 依赖同树内 tracked 的 `*/env/*.env`（如 `security/env/keycloak.env` 的 `KC_DB_PASSWORD`、`security/env/openldap.env` 的 `LDAP_ADMIN_PASSWORD`/`LDAP_DOMAIN`、`security/env/phpldapadmin.env` 的 `APP_KEY`、`platform/env/nacos.env` 的 `MYSQL_SERVICE_PASSWORD` 等）、`infra/mysql/docker-entrypoint-initdb.d/init.sql`、旧配置挂载（如 `observability/mysqld-exporter/conf/my.cnf`、`security/keycloak/import/glseven-realm.json`），且旧 `preflight.sh` 仍要求 `.env.sit` 含 `XXL_JOB_ACCESS_TOKEN`。本分支已把这些替换为凭据无关的 stub/模板；因此仅 `git checkout -- "$DOMAIN/docker-compose.yml"` 会让旧服务缺少凭据/配置/挂载文件而启动失败。

只有在**已决定接受混合状态**（其余新组件容器继续运行，但仓库与 `.env.sit` 整体退回旧版本）且故障局限单个旧 commit 中存在同名 service 的组件时，才按以下步骤执行；执行前先恢复**完整旧工作树**与旧 `.env.sit`，绝不要只替换单个 compose 文件。若该组件有状态、其数据已被新版本写入，或跨组件依赖（MySQL ↔ Keycloak/Nacos/XXL-JOB、OpenLDAP ↔ PLA/Keycloak/RabbitMQ、Redis ↔ MoonTV、Mongo ↔ mongo-express/exporter）已被新版本改动，直接采用 7.1 整栈回滚。升级新增、旧 commit 中不存在的服务不适用 7.2。

```bash
cd /vol1/1000/glseven-docker
PROFILE=.env.sit
PRE_UPGRADE_SHA="$(sudo cat /vol1/1000/pre-upgrade-20261227.sha)"
envget() { sed -nE 's/^[[:space:]]*(export[[:space:]]+)?'"$1"'=//p' "$PROFILE" | tail -1 | sed -E 's/\r$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'; }
DOCKER_VOLUME="$(envget DOCKER_VOLUME)"
echo "DOCKER_VOLUME=$DOCKER_VOLUME"

# 示例组件变量：替换为 infra|observability|security|platform|apps|portal 与对应 service/目录名
# DIR 必须与 4.3 的快照目录名一致；SERVICE 必须在旧 commit 的该域 compose 中存在且同名
DOMAIN=platform
SERVICE=nexus3
DIR=nexus3

# 1) 用当前版本停止该服务并移除其新容器（此时仍在新工作树）
sudo docker compose --env-file "$PROFILE" -f "$DOMAIN/docker-compose.yml" stop "$SERVICE"
sudo docker compose --env-file "$PROFILE" -f "$DOMAIN/docker-compose.yml" rm -f "$SERVICE"

# 2) 新目录挪开，旧快照换回
[ -e "$DOCKER_VOLUME/$DIR" ] && sudo mv "$DOCKER_VOLUME/$DIR" "$DOCKER_VOLUME/$DIR.failed-20261227"
sudo mv "$DOCKER_VOLUME/$DIR.pre-20261227" "$DOCKER_VOLUME/$DIR"

# 3) 恢复完整旧工作树（旧 compose + 旧 env/*.env + init.sql + 旧配置挂载/模板）
git -c safe.directory="$PWD" checkout -f "$PRE_UPGRADE_SHA"
# 恢复旧 .env.sit（旧 preflight 需要 XXL_JOB_ACCESS_TOKEN 等旧必填键）
cp -p .env.sit .env.sit.failed-20261227
cp -p .env.sit.pre-20261227 .env.sit
chmod 600 .env.sit
sudo chown -R 1000:1000 /vol1/1000/glseven-docker

# 4) 确认已切回完整旧树（核对旧文件存在；示例）
git -c safe.directory="$PWD" log -1 --oneline
test -f security/env/openldap.env && test -f infra/mysql/docker-entrypoint-initdb.d/init.sql && echo "old tree ok"

# 5) 用旧树/旧 .env.sit 仅启动该旧服务；不要 --remove-orphans（同域其他新容器需保留）
sudo docker compose --env-file .env.sit -f "$DOMAIN/docker-compose.yml" up -d --no-deps "$SERVICE"
```

> 注意：完成第 3 步后仓库与 `.env.sit` 已整体回到 `$PRE_UPGRADE_SHA`，其余组件虽仍运行新版本，但当前工作树不再是升级后的版本；不要再对其余组件做半回滚或混用新 compose。若之后决定改为整栈回滚，按 7.1 恢复其余 `*.pre-20261227` 目录并核对旧树，但不要再次执行 7.1 的 `.env.sit` 交换步骤（7.2 已恢复旧 profile）。按组件回滚后仍要让 `bash ci/smoke-test.sh`（旧树版本）及相关 6.2 项通过，并记录混合状态与涉及组件。

### 7.3 不可逆项与 `deploy:sit:rollback`

- 不可逆/仅整卷恢复项：MySQL 26.10（不支持降级到 9.7，只能恢复 9.7.2 旧快照目录 + 旧镜像）；MongoDB 9.0 FCV/特性（只能整卷恢复）；Elasticsearch 数据格式（整卷恢复）；Nexus 3.99 SHA-256 加密/schema 迁移（整卷恢复）；Grafana DB 迁移（整卷恢复）；RabbitMQ feature flags（整卷恢复）；Kafka metadata/IBP_4_4_IV2（整卷恢复）；xxl-job 3.5 DB schema（旧 `mysql` 快照或已含旧 schema 的备份）；Keycloak Liquibase 迁移（旧 `keycloak` 库/MySQL 快照）；OpenLDAP v2 新目录（旧 v1 目录快照）。本次直接重建时这些“旧”数据都在 `*.pre-20261227` 里，回滚通过 7.1 换回目录 + 旧镜像实现；一旦删除快照，将无法回滚。
- **`deploy:sit:rollback` 不适用于本次数据迁移**：该 CI 作业只做 `git checkout $ROLLBACK_SHA` + `startup.sh`，不会恢复/降级被新版本改写的数据卷，也不能把 `*.pre-20261227` 换回；请使用 7.1/7.2 的人工流程。若只需回退代码而数据已是旧版本，才可在数据恢复后按需使用。

### 7.4 回滚后记录

把回滚原因、范围（整栈/组件）、恢复的 `PRE_UPGRADE_SHA`、快照目录、验证结果写入执行记录并上报 owner；失败的新目录（`*.failed-20261227`）保留到 owner 确认后再删除。

## 8. 收尾

1. **记录版本与验证结果**：从 6.1 `docker ps` 抄录各镜像实际 tag，汇总 6.2 各组件结论与 6.3 未核实项表格；把执行记录（含预期外告警、回退项、未通过项、owner 决策）以报告形式交给 owner（需要时单独提交，不要写进 tracked 文件以外的敏感值所在位置）。
2. **归档/删除快照**（仅在 owner 确认 6.1–6.3 全部通过、无回滚需求后）：
   - 可先压包归档到 `/vol1/backup/`（若空间允许）：`sudo tar -czf /vol1/backup/glseven-pre-20261227-<name>.tgz -C "$DOCKER_VOLUME" "<name>.pre-20261227"`；
   - 或直接删除：`sudo rm -rf "$DOCKER_VOLUME/<name>.pre-20261227"`（以及失败目录 `*.failed-20261227`）；
   - 保留 `$DOCKER_VOLUME/backup/<timestamp>/`（`backup.sh` 输出）与 `/vol1/1000/pre-upgrade-20261227.sha` 至下一个备份周期；`.env.sit.pre-20261227` 与 `.env.sit.failed-20261227` 确认稳定后可删除（均 600、gitignored）。
3. **恢复正常 CI 部署状态**：
   - 若升级期间暂停了 GitLab CI 自动部署，恢复自动触发/定时；确认 `.env.sit` 30 个必填键齐全且为 600（下次 `deploy:sit` 的 preflight 会校验）。
   - 全新 GitLab 数据卷：按 6.2.17 / `docs/runbooks/sit-cicd-bootstrap.md` 重新完成 root 口令修改、runner 注册（`online`）、项目/组与 push mirror、CI 变量（如 `RELEASE_TOKEN`、Nexus 凭据）与首条流水线验证。
   - 全新 Nexus：确认 6.2.14 的仓库/LDAP 恢复完成，GitLab CI 推镜像/拉镜像链路正常。
   - 宿主仓库状态：确保属主 `1000:1000`、`.env.sit` 600；可把 detached HEAD 切回 `develop`（`git -c safe.directory="$PWD" checkout -f develop`；CI 后续部署仍会 checkout 目标 SHA）。之后推一个不触及 `platform/docker-compose.yml`/`platform/gitlab/gitlab.rb`/`platform/env/gitlab.env` 的提交到 `develop`，确认 `validate → deploy:sit → smoke` 自动部署恢复正常（若下一次提交仍触及 platform 文件，CI 仍会按规则跳过，须宿主手工 `startup.sh`）。
4. **后续债**：若 6.2 期间发现需要回传仓库的改动（如 Kafka healthcheck 改用 `kafka-cluster.sh`、filebeat 固定 9.5.9、Nacos 3.3.1 schema delta），整理为单独提交/报告交给 owner；不要把 host 工作树里的临时改动留在未提交状态。

### 执行记录（执行时填写）

| 项 | 结果 / 备注 |
|---|---|
| 执行日期/操作者/维护窗口 | |
| 前置探测（Step 1） | hostname / Docker Server / `df -h /vol1` / openssl / compose |
| `PRE_UPGRADE_SHA` / `MERGED_DEVELOP_SHA` | |
| `.env.sit` 补齐键（仅列键名） | |
| `backup.sh` 输出目录 | |
| `startup.sh` 结果（告警/错误） | |
| 6.1 全局验证 | 29 容器健康 / nginx -t / 6 域 config / smoke / 15 流 / 15 卡片 |
| 6.2 各组件验证结论 | |
| 6.3 未核实清单结论 | |
| 回滚（如有）：组件/原因/结果 | |
| 快照归档/删除时间 | |
| CI 恢复正常状态确认 | |
