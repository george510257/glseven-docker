# Keycloak（security 域）

## realm 导入

`security/docker-compose.yml` 以 `start-dev --import-realm` 启动，并把 `security/keycloak/import/` 挂到 `/opt/keycloak/data/import`。Keycloak 只在 realm 不存在时导入 `glseven-realm.json`；**修改 JSON 后不会覆盖已存在的 realm**。

## client 凭据

| client | secret | 消费方 |
|---|---|---|
| grafana | `d348f0c97b724c003df3d8cf565c846c` | `observability/grafana/conf/config/grafana.ini` |
| open-webui | `631f1f2fb643ff78d66d5d82f608117c` | `apps/env/open-webui.env` |
| gitlab | `6c1af1f290c7b3747c0589a64759fe27` | `devops/docker-compose.yml` |
| portainer | `6ea86a3e30bf75fdabab1f8a6e3447d0` | Portainer UI（手动配置） |

均为开发默认值，生产前轮换。改一处必须同步全部消费方；`ci/scripts/test-sso-config.sh` 会校验前三个应用与 realm 的一致性。

## 重新导入（partial import 或删除重建）

`--import-realm` 对已存在的 realm 是 no-op。需要让 JSON 变更生效时，二选一：

- **partial import**：Admin Console → Realm settings → Partial import，或使用 Admin API。
- **删除 realm 后重启 Keycloak**：会丢失 realm 内的本地数据（本设计用户来自 LDAP，但操作前仍应导出备份）：

```bash
docker exec keycloak /opt/keycloak/bin/kcadm.sh config credentials \
  --server http://localhost:8080 --realm master \
  --user admin --password glseven_keycloak_2026
docker exec keycloak /opt/keycloak/bin/kcadm.sh delete realms/glseven
docker compose --env-file .env.sit -f security/docker-compose.yml up -d --force-recreate keycloak
```

> master realm 的 admin 口令由 `security/env/keycloak.env` 的 `KC_BOOTSTRAP_ADMIN_PASSWORD` 在**首次初始化**时设置；存量库沿用旧口令（本仓库为 `glseven_keycloak_2026`）。本地账号不随 SSO 改动。
