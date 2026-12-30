# sit CI/CD 平台 bootstrap 与运维手册

适用：legion（sit）上的 GitLab CE + GitLab Runner 平台。设计见 `docs/superpowers/specs/2026-11-21-sit-cicd-platform-design.md`，流水线定义见 `.gitlab-ci.yml`。

## 1. 首次引导（一次性）

### 1.1 启动 GitLab

```bash
ssh legion
cd /vol1/1000/glseven-docker
git pull --ff-only
sudo bash startup.sh --profile sit
docker inspect -f '{{.State.Health.Status}}' gitlab    # 期望 healthy（首次 5-10 分钟）
```

`startup.sh` 把 GitLab/Runner 放在 `platform` 域，仅 `sit` 档案启动（`PLATFORM_SIT_ONLY_SERVICES` 启动清单排除）；`local` 档案不会启动 GitLab。GitLab 配置在 `platform/gitlab/gitlab.rb`（只读挂载），改完需在容器内执行 `gitlab-ctl reconfigure` 生效。**注意**：`git pull` 会替换文件 inode，而 Docker 的文件级 bind mount 仍指向旧 inode——经 git 更新 `gitlab.rb` 后必须 `docker compose --env-file .env.sit -f platform/docker-compose.yml up -d --force-recreate gitlab`，否则容器读到的还是旧配置。

### 1.2 初始 root 密码

```bash
docker exec gitlab cat /etc/gitlab/initial_root_password
```

登录 `http://gitlab.glseven.local:8080`（用户名 `root`）后立即修改密码；该文件 24 小时后自动删除。

### 1.3 注册 GitLab Runner

1. GitLab 管理区 → CI/CD → Runners → New instance runner，标签 `sit`，取认证 token（`glrt-...`）。
2. 注册并写入运行参数：

```bash
docker exec gitlab-runner gitlab-runner register \
  --non-interactive --url http://gitlab:8080 --token <glrt-...> \
  --executor docker --docker-image docker:28.5.2-cli --tag-list sit
```

3. 编辑 `/vol1/1000/docker_volume/gitlab-runner/config/config.toml`，确认：

```toml
concurrent = 1

[[runners]]
  url = "http://gitlab:8080"
  executor = "docker"
  [runners.docker]
    image = "docker:28.5.2-cli"
    network_mode = "glseven"
    pull_policy = ["if-not-present"]
    extra_hosts = ["gitlab.glseven.local:172.18.6.1"]
    volumes = [
      "/var/run/docker.sock:/var/run/docker.sock",
      "/vol1/1000/glseven-docker:/vol1/1000/glseven-docker",
      "/vol1/1000/docker_volume:/vol1/1000/docker_volume",
      "/vol1/1000/docker_volume/gitlab-runner/cache:/cache"
    ]
```

4. 重启并验证：

> 从旧版本升级：`config.toml` 位于数据目录、不在仓库中，`url` 需手动改为 `http://gitlab:8080`，再执行 `docker restart gitlab-runner`；已有项目的 HTTP remote 同步改到 8080、SSH remote 改到 2222（旧端口已释放）；GitLab 需重建容器并等待首次 reconfigure（约数分钟）。
> **2026-12 迁移额外一步**：存量 `$DOCKER_VOLUME/gitlab-runner/config/config.toml` 的 `extra_hosts` 若仍是 `gitlab.glseven.local:172.18.7.1`，必须改成 `gitlab.glseven.local:172.18.6.1` 再 `docker restart gitlab-runner`，否则作业容器解析到已不存在的旧 IP，checkout 失败。

```bash
docker restart gitlab-runner
docker exec gitlab-runner gitlab-runner list
docker run --rm --network glseven --add-host gitlab.glseven.local:172.18.6.1 \
  curlimages/curl:8.23.0 -sS -o /dev/null -w '%{http_code}\n' \
  http://gitlab.glseven.local:8080/-/readiness    # 期望 200
```

说明：`extra_hosts` 让作业容器解析 GitLab 外部域名（`CI_REPOSITORY_URL` 依赖它）；三个 volume 必须按宿主原路径挂载，否则 compose 的相对路径挂载会失效并触发全量重建。

> **compose 版本必须与宿主一致**（作业镜像内置版本 = 宿主 `docker compose version`，当前均为 v2.40.3，对应 `docker:28.5.2-cli`；`docker:29.x` 内置 v5.7.1）。compose 的 config-hash 算法随大版本变化：作业内版本与容器创建版本不同时，`up -d` 会把每个服务判为「配置漂移」逐个重建——包括 GitLab，于是作业结果回报失败、流水线永远停在 running（resource_group `sit` 被占，后续部署排队）。`ci/deploy-sit.sh` 部署前会用容器 label `com.docker.compose.version` 做一致性检查并直接失败；宿主升级 compose 后须同步改 `.gitlab-ci.yml` 的 `image` 标签，并在宿主跑一次 `startup.sh` 归一化已有容器。

### 1.4 宿主 Docker 允许 Nexus registry

```bash
sudo vi /etc/docker/daemon.json    # 增加 "insecure-registries": ["192.168.31.100:5000"]
sudo systemctl restart docker
docker pull 192.168.31.100:5000/docker-hosted/<测试镜像>   # 验证（需先建仓库并推过一个镜像）
```

### 1.5 Nexus 仓库与镜像源

登录 `http://nexus3.glseven.local:8081`：

- Maven 仓库（releases / snapshots / 聚合组）与 `docker-hosted`（HTTP 连接器 `5000`，用于推送项目镜像；portal 已预留 5000 → nexus3:5000）由脚本幂等创建；其余 `maven-central` 代理也一并创建。
- 仓库与初始化用脚本幂等创建：`docker-hub`（Docker Hub 代理，连接器 5001）、`docker-hosted`、`npm-proxy`、`pypi-proxy`、`maven-central`；脚本同时自动接受 EULA（全新 3.99 未接受时 docker connector 返回 403）、开启匿名访问（默认关闭，npm/pypi 会 401）、把镜像源域名并入 SSRF 白名单（内网 DNS 解析公网域名为私有地址，否则拒绝创建代理仓库），并启用 `DockerToken` realm 以支持 Docker 匿名拉取：

  ```bash
  cd /vol1/1000/glseven-docker
  NEXUS_PASSWORD=<Nexus admin 口令> bash common/setup-nexus-mirrors.sh
  ```

- 验证：`npm-proxy/-/ping` 返回 200、`pypi-proxy/simple/` 返回 200、`http://localhost:5001/v2/` 完成匿名 token 流程；客户端配置见 README「Nexus 统一镜像源（四期）」。
- 记录管理员凭据，供 CI 变量 `NEXUS_USER` / `NEXUS_PASS` 使用。

### 1.6 仓库迁移与 GitHub 镜像

1. GitLab 建组 `glseven`，项目 `glseven-docker`（后续 athena 仓库同组）。
2. 推送全部分支与 tag：

```bash
git remote add gitlab ssh://git@gitlab.glseven.local:2222/glseven/glseven-docker.git
git push gitlab --all
git push gitlab --tags
```

3. 把本地/服务器 clone 的 `origin` 切到 GitLab，GitHub 改名 `backup`：

```bash
git remote rename origin backup
git remote rename gitlab origin
```

4. GitLab 项目 → Settings → Repository → Mirroring repositories：push mirror 到 `https://github.com/george510257/glseven-docker.git`，使用 classic PAT（`repo` 权限），只镜像受保护分支与 tag。

### 1.7 首条流水线验证

推送一次无功能改动的提交到 `develop`，在 GitLab 观察：

```text
validate → deploy:sit → smoke
```

期望：两个作业通过，`environment: sit` 出现部署记录，smoke 输出 `Smoke: OK`。随后验证 annotated tag：

```bash
git -C /vol1/1000/glseven-docker cat-file -t <version>   # 期望 tag
```

## 2. 日常运维

- **部署**：push `develop` 自动执行 `deploy:sit`；改动 `platform/docker-compose.yml` 时该作业被跳过（`when: never`），必须宿主手工执行（CI 部署会重启 GitLab 本体并中断作业）：

  ```bash
  cd /vol1/1000/glseven-docker
  git fetch origin
  git checkout -f develop
  git reset --hard origin/develop
  sudo bash startup.sh --profile sit
  ```
- **回滚**：GitLab web → Run pipeline（分支选 `develop`）→ 手动运行 `deploy:sit:rollback`，变量 `ROLLBACK_SHA` 填目标提交（必须在 develop 历史或 tag 中可达）。
- **发布**：push `main` 触发 `release`，需要项目访问令牌 `RELEASE_TOKEN`（`api` + `write_repository`，masked 变量）。
- **内存**：`docker stats --no-stream`、`free -h`；GitLab 常驻目标 ≤ 3.5 GiB，构建并发固定为 1。紧张时先减 JVM 堆，再考虑调低 fnOS 自带 ES 堆或加内存。

## 3. 备份（手工）

```bash
docker exec gitlab gitlab-backup create
sudo tar -czf /vol1/backup/gitlab-config-$(date +%F).tar.gz \
  -C /vol1/1000/docker_volume/gitlab config
```

`gitlab/config` 含 `gitlab-secrets.json`，与备份包分开保管。恢复流程见 GitLab 官方文档（先恢复 config，再执行 `gitlab-backup restore`）。

## 4. 排障

| 现象 | 处理 |
|---|---|
| 作业 checkout 失败 / `Could not resolve host: gitlab.glseven.local` | 检查 runner `config.toml` 的 `extra_hosts`；用 `docker run --rm --network glseven --add-host gitlab.glseven.local:172.18.6.1 curlimages/curl:8.23.0 -sS -o /dev/null -w '%{http_code}\n' http://gitlab.glseven.local:8080/-/readiness` 验证（期望 200） |
| 部署后容器挂载为空或全量重建 | 检查 runner volume 是否按宿主原路径挂载（不得挂到 `/deploy`） |
| `dubious ownership` | 部署脚本会 `chown -R 1000:1000 /vol1/1000/glseven-docker`；手工操作前确认属主 |
| smoke 报 unhealthy | `docker ps`、`docker logs <容器>`；先修服务再重跑 `deploy:sit` |
| GitLab 502（本机 local） | 预期行为：GitLab/Runner 仅 sit 启动 |
| 内存吃紧 / swap 增长 | 降 JVM 堆、调低 fnOS 自带 ES 堆或加内存；保持 runner 并发 1 |
| Runner offline | `docker logs gitlab-runner`，确认 token、`url = http://gitlab:8080` 与网络 `glseven` |

## 5. 迁移切换清单

1. GitLab 流水线验证通过（第 1.7 节）。
2. 删除 `.github/workflows/`（GitHub Actions 下线）。
3. GitHub 仓库设置中关闭 Actions，仓库仅作 push mirror。
4. 更新团队/个人 clone 的 `origin`（第 1.6 节）。
