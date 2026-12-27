# Keycloak（security 域）

## realm 导入

`security/docker-compose.yml` 以 `start-dev --import-realm` 启动，并把启动期渲染的 `$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json` 只读挂载到 `/opt/keycloak/data/import/glseven-realm.json`。该文件由 `common/runtime-config.sh` 从模板 `security/keycloak/import/glseven-realm.json.tmpl` 渲染，占位符从 gitignored profile（`.env.local` / `.env.sit`）取值，生成物权限 600、不进 git。Keycloak 只在 realm 不存在时导入；**修改模板或 profile 后不会覆盖已存在的 realm**。

## client 凭据

真实 secret 只在 gitignored profile（示例文件用占位 `CHANGE_ME`），不再写入 tracked 文件；生产前轮换。

| client | profile 键 | 消费方 |
|---|---|---|
| grafana | `KEYCLOAK_CLIENT_SECRET_GRAFANA` | 渲染到 `$DOCKER_VOLUME/runtime/keycloak/glseven-realm.json`；`observability/docker-compose.yml` 以 `GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET` 注入 Grafana |
| gitlab | `KEYCLOAK_CLIENT_SECRET_GITLAB` | 渲染到同一 runtime JSON；`platform/docker-compose.yml` 以 `GITLAB_OIDC_SECRET` 注入 GitLab（仅 sit） |
| portainer | `KEYCLOAK_CLIENT_SECRET_PORTAINER` | 渲染到同一 runtime JSON；Portainer UI 的 OAuth 配置为手工项，改 profile 后需在 UI 同步 |

改一处必须同步全部消费方：先更新 profile，重跑 `bash startup.sh --profile <local|sit>`（或至少重新渲染 runtime JSON）并按需重新导入 realm，再重建对应应用容器。`ci/scripts/test-sso-config.sh` 校验模板占位符与各消费方注入，`ci/scripts/test-credential-config.sh` 校验模板与渲染结果无明文残留。

## 重新导入（partial import 或删除重建）

`--import-realm` 对已存在的 realm 是 no-op。需要让 realm 模板/profile 变更生效时，二选一：

- **partial import**：Admin Console → Realm settings → Partial import，或使用 Admin API。
- **删除 realm 后重启 Keycloak**：会丢失 realm 内的本地数据（本设计用户来自 LDAP，但操作前仍应导出备份）：

```bash
# 先重新渲染 runtime/keycloak/glseven-realm.json 并按批次重启（使用当前 profile）
bash startup.sh --profile sit
# 先 source 当前 profile（如 .env.sit）或手动导出 KEYCLOAK_ADMIN_PASSWORD，使 $KEYCLOAK_ADMIN_PASSWORD 有值
docker exec keycloak /opt/keycloak/bin/kcadm.sh config credentials \
  --server http://localhost:8080 --realm master \
  --user admin --password "$KEYCLOAK_ADMIN_PASSWORD"
docker exec keycloak /opt/keycloak/bin/kcadm.sh delete realms/glseven
docker compose --env-file .env.sit -f security/docker-compose.yml up -d --force-recreate keycloak
```

> master realm 的 admin 口令由 `security/docker-compose.yml` 从 profile 的 `KEYCLOAK_ADMIN_PASSWORD` 注入 `KC_BOOTSTRAP_ADMIN_PASSWORD`，仅在**首次空库初始化**时设置；存量库沿用旧口令。本地账号不随 SSO 改动。
