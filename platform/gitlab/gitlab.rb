# GitLab omnibus 配置（从 compose 的 GITLAB_OMNIBUS_CONFIG 外置）。
# 只读挂载到 /etc/gitlab/gitlab.rb；改完执行：docker exec gitlab gitlab-ctl reconfigure。
# OIDC client secret 从 platform/env/gitlab.env 的 GITLAB_OIDC_SECRET 读取（与 realm JSON 一致）。

external_url 'http://gitlab.glseven.local:8080'
# external_url 的端口即容器内 omnibus nginx 监听端口；Puma 默认也绑 8080，
# 且 Sidekiq 默认占 8082，均须错开，否则 puma 反复 EADDRINUSE、/-/readiness 恒 502
# （2026-11-22 sit 实测）。
puma['port'] = 8083
gitlab_rails['gitlab_shell_ssh_port'] = 2222
gitlab_rails['time_zone'] = 'Asia/Shanghai'
# 健康端点（/-/readiness）默认仅允许 localhost；门户经 172.18/16 代理，需放行容器网段。
gitlab_rails['monitoring_whitelist'] = ['127.0.0.0/8', '::1', '172.18.0.0/16']
puma['worker_processes'] = 2
sidekiq['concurrency'] = 5
prometheus_monitoring['enable'] = false
registry['enable'] = false
gitlab_kas['enable'] = false
gitlab_pages['enable'] = false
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
      discovery: false,
      client_auth_method: "query",
      uid_field: "preferred_username",
      client_options: {
        scheme: "http",
        host: "keycloak.glseven.local",
        port: 8080,
        authorization_endpoint: "/realms/glseven/protocol/openid-connect/auth",
        token_endpoint: "/realms/glseven/protocol/openid-connect/token",
        userinfo_endpoint: "/realms/glseven/protocol/openid-connect/userinfo",
        jwks_uri: "http://keycloak.glseven.local:8080/realms/glseven/protocol/openid-connect/certs",
        identifier: "gitlab",
        secret: ENV['GITLAB_OIDC_SECRET'],
        redirect_uri: "http://gitlab.glseven.local:8080/users/auth/openid_connect/callback"
      }
    }
  }
]
