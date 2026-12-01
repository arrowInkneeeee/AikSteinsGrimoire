# AikSteinsGrimoire 部署说明

> 下文路径示例中的 `arrowinknee` 为当前机器用户名，换成你自己的即可。

本目录负责把项目以 **systemd + nginx** 方式常驻运行，不使用 Docker（开发期无收益，见文末说明）。

## 服务构成

| 部分 | 端口 | 托管方式 | 访问入口 |
|---|---|---|---|
| 后端（Spring Boot jar） | `9999` | systemd `grimoire.service` | `http://localhost:9999/swagger-ui.html` |
| 前端（Vue 静态站点 + API 反代） | `19999` | nginx | `http://localhost:19999/` |
| MySQL | `3306` | Windows 宿主机 | WSL 内 `127.0.0.1:3306`（mirrored 直通） |

浏览器统一访问 **19999**：页面由 nginx 提供，前端发往 `/grimoire/*`、`/uhv/*` 的请求由 nginx
反代到后端 9999，同源，无 CORS。

> 后端根路径 `/` 没有映射，直接访问会得到 `{"code":404,...}`。这是
> `spring.web.resources.add-mappings: false` + `throw-exception-if-no-handler-found: true`
> 的预期行为，不是故障。

## 一、两个目录的分工（重要）

| 路径 | 角色 | 干什么 |
|---|---|---|
| `/mnt/d/JeBrainsWorkSpace/AikSteinsGrimoire` | **代码区** | `git`、`mvn`、改源码，全在这里 |
| `/home/arrowinknee/AikSteinsGrimoire` | **运行区**（ext4） | `aik-steins-grimoire.jar`、`logs/`、`conf/` |

- 运行区放在 WSL 的 ext4 上，不走 `/mnt/d` 的 DrvFs——后者 I/O 慢、权限位失效、`mvn clean` 还会删掉运行中的 jar。
- **不要在运行区 `git` 或 `mvn`**。

运行区结构：

```
~/AikSteinsGrimoire/
├── aik-steins-grimoire.jar       # 当前运行版本
├── aik-steins-grimoire.jar.bak   # 上一版（回滚用）
├── conf/                         # 外置配置（预留，当前未启用）
└── logs/
```

## 二、首次安装

```bash
cd /mnt/d/JeBrainsWorkSpace/AikSteinsGrimoire
bash deploy/deploy.sh
```

脚本会依次：`mvn package` → 备份 → 替换 jar → 安装并启用 `grimoire.service` → 重启 → 探活。

等价的手工步骤（脚本已自动处理，仅供理解）：

```bash
sudo cp deploy/grimoire.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now grimoire
```

### 关于 Maven 私服（首次构建卡住必读）

你在 Windows 侧的主配置是 `C:\Users\<你的Windows用户名>\.m2\settings.xml`，但 **WSL 里的 Maven 读不到它**
（WSL 的 `~/.m2/settings.xml` 不存在），只会读 `$MAVEN_HOME/conf/settings.xml`。那份里有两个问题：

1. `<localRepository>D:\service\maven\repository</localRepository>` —— Linux 下不是绝对路径，会被当字面
   目录名，依赖写进项目根下的 `D:\service\maven\repository`，且走 DrvFs 极慢；
2. 所有 central 流量 mirror 到内网 Nexus `http://<内网 Nexus 地址>:8212`，该地址当前**不可达**，
   会让 `mvn` 逐个 artifact 等 TCP 超时（实测 10 分钟以上没动静）。

`deploy/settings-local.xml`（本机文件，已在 `.gitignore`，**不进仓库**；模板见
`deploy/settings-local.xml.example`）用相同 mirror id 覆盖它，改指可达镜像；
`deploy.sh` 构建时自动 `-s` 传入，**不修改你的全局配置**。

- 回到能访问内网 Nexus 的环境时：删掉 `deploy.sh` 里 `MAVEN_SETTINGS` 相关的两行即可恢复。
- 首次构建要把依赖从 Central 拉到 `~/.m2`（几百 MB），耗时几分钟属正常。
- 全局 settings 里那条 `Unrecognised tag: 'blocked'` 的 WARNING，是 Maven 3.8+ 语法在 3.6.3 上不识别，无害。

## 三、日常部署

改完代码后，一条命令：

```bash
bash deploy/deploy.sh
```

| 参数 | 用途 |
|---|---|
| 无参数 | 增量构建并部署（最常用） |
| `--clean` | 先 `mvn clean`，改了 `pom.xml` 依赖时用 |
| `--skip-build` | 跳过构建，直接部署现有 `target/` 里的 jar |
| `--no-restart` | 只构建 + 替换文件，不重启服务 |

脚本内置：产物大小校验、探活轮询（最长 90s）、**探活失败自动回滚到 `.bak`**。

## 三之二、前端部署

```bash
bash deploy/deploy-web.sh              # 构建 + 部署
bash deploy/deploy-web.sh --skip-build # 只同步现有 dist/
```

流程：`npm run build` → 同步 `dist/` 到 `~/AikSteinsGrimoire/web` → 安装
`deploy/nginx-grimoire-web.conf` 到 `/etc/nginx/conf.d/` → `nginx -t` + reload → 探活 19999。

两个环境相关的坑：

- **平台原生包**：`node_modules` 里的 rollup/esbuild 二进制跟宿主平台绑定。在 WSL 里构建需要
  linux 版；若之前在 Windows 装过，执行：
  `npm install --no-save --no-package-lock @rollup/rollup-linux-x64-gnu @esbuild/linux-x64`
  （注意：这会让 win32 版被移除，回 Windows 开发前需重新 `npm install`）。
- **nginx 穿越 home**：`/home/arrowinknee` 默认 `750`，nginx 用户读不到。脚本会自动
  `chmod o+x`（只放开穿越，不放开列目录），并在 reload 前用 `sudo -u nginx test -r` 验证。

## 四、回滚

脚本探活失败会自动回滚。手动回滚：

```bash
cd ~/AikSteinsGrimoire
mv -f aik-steins-grimoire.jar.bak aik-steins-grimoire.jar
sudo systemctl restart grimoire
```

## 五、常用命令

```bash
sudo systemctl status grimoire      # 状态
sudo systemctl restart grimoire     # 重启
sudo systemctl stop grimoire        # 停止（IDE 调试前先停，否则 9999 端口冲突）
sudo journalctl -u grimoire -f      # 实时日志
sudo journalctl -u grimoire -n 100  # 最近 100 行
sudo systemctl disable grimoire     # 取消开机自启
```

## 六、常改的参数

**JVM 内存**：改 `deploy/grimoire.service` 里的 `ExecStart`，然后：

```bash
sudo cp deploy/grimoire.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl restart grimoire
```

**端口**：在 `src/main/resources/application.yml` 的 `server.port` 里改（当前 `9999`），
`deploy.sh` 会自动解析该值用于探活，**不需要动 unit 文件**。

**数据库**：MySQL 跑在 Windows 宿主机，WSL 开了 `networkingMode=mirrored`，所以直接用 `127.0.0.1:3306`，无需改 `bind-address`，IP 也不会漂。

**jar 名**：由 `pom.xml` 的 `<finalName>aik-steins-grimoire</finalName>` 决定，**改版本号不影响文件名**，`ExecStart` 不用动。

## 七、故障排查

| 现象 | 原因 / 处理 |
|---|---|
| `status=203/EXEC` | `ExecStart` 路径错了：文件不存在、或大小写不匹配（ext4 区分大小写）。先 `ls -l ~/AikSteinsGrimoire/` 确认 |
| `status=1/FAILURE` + 日志有 `Access denied` | MySQL 账号授权问题：`SELECT user, host FROM mysql.user;`，确认有 `127.0.0.1` / `localhost` 来源的授权 |
| 启动后马上退出 | 看 `journalctl -u grimoire -n 50`，常见是数据库/Redis 连不上、配置项缺失 |
| `NoClassDefFoundError: com/aspose/words/Node` | `aspose-words` 是 system scope，Spring Boot repackage **默认不打进 fat jar**；`pom.xml` 的 `spring-boot-maven-plugin` 需 `<includeSystemScope>true</includeSystemScope>`（已配） |
| Maven 在项目根写出 `D:\...` 字面目录 | 全局 settings 的 `<localRepository>D:\service\maven\repository</localRepository>` 在 Linux 下不是绝对路径；用 `deploy/settings-local.xml` 覆盖（`deploy.sh` 已带 `-s`） |
| `AsposeLicenseUtil: 未配置 Aspose 许可证` | 运行区缺 `config/aspose-license.xml`；`deploy.sh` 会把项目 `config/*.xml` 同步过去（已生效） |
| 端口被占用但 `ss` 查不到 | mirrored 网络模式下 Windows 与 WSL 共享 loopback，占用者可能在 Windows 侧：`netstat -ano \| findstr :9999` |
| 打开终端后立刻访问连不上 | 服务还在启动（Spring Boot 冷启动 10s 左右），等一会或 `journalctl -f` 观察 |
| 时间差 8 小时 | JDBC URL 里不要写 `serverTimezone=UTC`，用 `Asia/Shanghai` |

## 八、为什么不用 Docker（开发期）

- 项目在 `/mnt/d`（DrvFs），`docker build` 每次要把上下文搬进 WSL 的 ext4，几百 MB 起；
- 反馈环从「30–50s」拉长到「50–120s」（构建镜像 + 容器生命周期）；
- 调试多一层（jstack、日志路径、端口映射）；
- Docker 的价值在**交付与复现**（CI 一致、同事一键起、生产隔离），单人本地开发用不上。

需要交付或上生产时再切 Docker Compose，届时这套 systemd 方案可以整体替换，不冲突。
