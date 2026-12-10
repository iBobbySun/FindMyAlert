# FindMyAlert 真机部署与排障手册（RootHide）

> 适用环境：iPhone14,6 / iOS 15.4，Dopamine **RootHide** 越狱 + TrollStore 2.x，FindMyAlert **v1.0.18 及以上**。
> 本手册由 `docs/` 下三份 Andromeda 手册改写：组件名、路径、label、权限坑和验证命令均已按 FindMyAlert 实测结果修正（2026-12-10 真机验证）。
> 通用的 SSH / TrollStore 操作细节仍可对照 [SSH_GUIDE.md](SSH_GUIDE.md) 与 [TROLLSTORE_SSH_INSTALL.md](TROLLSTORE_SSH_INSTALL.md)。

## 0. 速查表

| 项目 | 值 |
|---|---|
| App bundle id | `com.findmyalert.app` |
| App 内 root helper | `<App>/FindMyAlertRootHelper` |
| App 内 daemon | `<App>/FindMyAlertDaemon` |
| LaunchDaemon label | `com.findmyalert.daemon` |
| daemon 可执行名 | `FindMyAlertDaemon` |
| plist | `<jbroot>/Library/LaunchDaemons/com.findmyalert.daemon.plist` |
| 持久 daemon 二进制 | `<jbroot>/Library/FindMyAlert/FindMyAlertDaemon`（`0755 root:wheel`） |
| 共享状态目录 | `/var/mobile/Library/Preferences/FindMyAlert`（App / daemon 视角） |
| 配置 | `config.json` |
| 事件 / 原始日志 / 抓取 | `events.jsonl`、`raw.jsonl`、`capture.jsonl` |
| 运行状态 | `daemon.pid`、`daemon.status.json` |
| Darwin 通知 | `com.findmyalert.app.configChanged` / `.event` / `.testNotify` |

其中 `<jbroot>` = `/var/containers/Bundle/Application/.jbroot-*`。

**核心原则**

- App 不直接写系统目录；安装/重载 LaunchDaemon 全部通过 root helper。
- daemon 二进制放**包外持久路径**：TrollStore 覆盖安装会更换 App 容器 UUID，plist 指向旧 bundle 时重启必失败。
- App ↔ daemon 的交换文件放 `/var/mobile/Library/Preferences/FindMyAlert`（App 与 launchd daemon 都能看到）。
- helper 必须具备 `com.apple.private.security.storage.AppBundles`，否则写 `.jbroot-*` 返回 `EPERM`（见 §7.1）。

## 1. SSH（USB 隧道）

手机保持解锁并连接 USB：

```bash
idevice_id -l
iproxy 2222 22
```

另开终端：

```bash
ssh -i ~/.ssh/andromeda_debug_ed25519 \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -p 2222 root@127.0.0.1
```

登录后 `id` 应为 `uid=0(root)`。端口占用时先 `pkill -f "iproxy 2222 22"` 再重开。

## 2. 三个命名空间（最容易踩坑）

同一台设备上，不同进程看到的 `/var/mobile` 不是同一份：

| 视角 | `/` | `/var/mobile` | 典型用途 |
|---|---|---|---|
| SSH / 越狱 shell | jbroot | jbroot 私有 var | 跑 ldid、launchctl、读写 `.jbroot-*` |
| App / launchd / daemon | 真实 rootfs | **真实** `/var/mobile` | App 数据、daemon 状态 |
| root helper（App 或 SSH 启动） | 真实 rootfs | **真实** `/var/mobile` | 安装/注册 daemon |

实际影响：

- 从 SSH 查看 **App 和 daemon 真正使用的状态文件**要用：

  ```bash
  R=/rootfs/var/mobile/Library/Preferences/FindMyAlert
  cat "$R/daemon.pid"
  cat "$R/daemon.status.json"
  ```

  SSH 里的 `/var/mobile/Library/Preferences/FindMyAlert` 是 jbroot 私有 var，通常不是 App 看到的那一份。
- 通过 SSH 运行时，helper 也看不到你 scp 到 `/var/mobile/Media` 的文件（那是 shell 的 jbroot 私有 Media）。**给 helper 的输入文件放到 `<jbroot>/Library/FindMyAlert/`**，这个路径所有视角一致。
- daemon 的状态路径就是普通 `/var/mobile/...`，**不要**给它加 jbroot 前缀。
- plist / daemon 路径统一写 `<jbroot>/...`，不要写 `/var/jb`。

## 3. 构建

```bash
./Scripts/build_tipa.sh
# 产物：build/FindMyAlert_v<version>.tipa
```

> 注：2026-12-10 的 RootHide 自启修复已包含在当前源码和 `build/FindMyAlert_v1.0.18.tipa` 中，但版本号尚未 bump；正式发版建议升到 `1.0.19`。

产物中的三个二进制分别用以下 entitlement 签名：

| 二进制 | entitlements |
|---|---|
| `FindMyAlert` | `Entitlements/FindMyAlert.entitlements.plist` |
| `FindMyAlertDaemon` | `Daemon/entitlements.plist` |
| `FindMyAlertRootHelper` | `RootHelper/entitlements.plist` |

打包后校验 helper 权限（必须能看到 `storage.AppBundles`）：

```bash
rm -rf /tmp/fma && unzip -oq build/FindMyAlert_v1.0.18.tipa -d /tmp/fma
ldid -e /tmp/fma/Payload/FindMyAlert.app/FindMyAlertRootHelper \
  | grep -E "storage.AppBundles|no-sandbox|platform-application"
```

## 4. 安装 / 更新 App（TrollStore）

两种方式任选：

- **TrollStore UI**：把 tipa 放到 Files 可见位置（AirDrop / 分享 / `Media/Downloads`），TrollStore 右上角 **+** → 选择 tipa → Install。
- **URL Scheme（可全 SSH）**：按 [TROLLSTORE_SSH_INSTALL.md](TROLLSTORE_SSH_INSTALL.md) §2 操作。FindMyAlert 侧只需要替换：

  ```bash
  TIPA=FindMyAlert_v1.0.18.tipa
  BUNDLE=com.findmyalert.app
  ```

  安装完记得还原 TrollStore 的 `Info.plist` 并 `refresh-all`。

安装后校验版本与 helper 权限：

```bash
A=$(find /var/containers/Bundle/Application -maxdepth 2 -name FindMyAlert.app | head -1)
plutil -p "$A/Info.plist" | grep -E "CFBundleShortVersionString|CFBundleVersion"
ldid -e "$A/FindMyAlertRootHelper" | grep storage.AppBundles
```

> App 覆盖安装不会影响已注册的 LaunchDaemon：plist 指向 `<jbroot>/Library/FindMyAlert/FindMyAlertDaemon`，与 App 容器无关。

## 5. 安装 / 修复自启守护进程

### 5.1 从 App（推荐）

打开 FindMyAlert → 监控页 → **安装自启**。App 通过 `fmaSpawnRoot` 以 root 身份调用：

```text
FindMyAlertRootHelper roothide-install <App>/FindMyAlertDaemon
```

helper 会：

1. 把 daemon 复制到 `<jbroot>/Library/FindMyAlert/FindMyAlertDaemon`；
2. 写 `<jbroot>/Library/LaunchDaemons/com.findmyalert.daemon.plist`；
3. `bootout` → `enable` → `bootstrap`，并等待 daemon 真正启动。

成功返回 JSON 示例：

```json
{"ok":1,"running":true,"pid":12345,
 "daemonPath":"/var/containers/Bundle/Application/.jbroot-XXXX/Library/FindMyAlert/FindMyAlertDaemon",
 "plistPath":"/var/containers/Bundle/Application/.jbroot-XXXX/Library/LaunchDaemons/com.findmyalert.daemon.plist"}
```

### 5.2 从 SSH（不依赖 App UI）

适用于 App 内按钮不可用、或只替换了 daemon 的场景。**不要让 shell 直接把二进制写进持久路径**（见 §7.3），让 helper 复制。

```bash
# 1) 在手机上定位 jbroot
J=$(ssh -i ~/.ssh/andromeda_debug_ed25519 -p 2222 root@127.0.0.1 \
    'ls -d /var/containers/Bundle/Application/.jbroot-* | head -1')

# 2) 解出 tipa（Mac 侧）
rm -rf /tmp/fma && unzip -oq build/FindMyAlert_v1.0.18.tipa -d /tmp/fma

# 3) 上传 daemon 到 jbroot 暂存路径，helper 到 shell 可执行的 Media
ssh -i ~/.ssh/andromeda_debug_ed25519 -p 2222 root@127.0.0.1 \
    "mkdir -p '$J/Library/FindMyAlert'"
scp -P 2222 /tmp/fma/Payload/FindMyAlert.app/FindMyAlertDaemon \
    root@127.0.0.1:"$J/Library/FindMyAlert/Daemon.staged"
scp -P 2222 /tmp/fma/Payload/FindMyAlert.app/FindMyAlertRootHelper \
    root@127.0.0.1:/var/mobile/Media/FMAHelper

# 4) 用 helper 安装（它会用 NSData 复制并注册）
ssh -i ~/.ssh/andromeda_debug_ed25519 -p 2222 root@127.0.0.1 \
    "chmod 755 /var/mobile/Media/FMAHelper && \
     /var/mobile/Media/FMAHelper roothide-install '$J/Library/FindMyAlert/Daemon.staged'"

# 5) 清理暂存文件
ssh -i ~/.ssh/andromeda_debug_ed25519 -p 2222 root@127.0.0.1 \
    "rm -f '$J/Library/FindMyAlert/Daemon.staged' /var/mobile/Media/FMAHelper"
```

tipa 里的 helper 已经在 Mac 上用 ldid 签好，可以直接从 `/var/mobile/Media` 执行（实测可用）。

如果 helper 是自己用 clang 编译的，需先在 jbroot **外面**（如 `/var/mobile/Media`）用设备端 ldid 重签：

```bash
scp -P 2222 RootHelper/entitlements.plist root@127.0.0.1:/var/mobile/Media/fma-roothelper.ent
ssh -i ~/.ssh/andromeda_debug_ed25519 -p 2222 root@127.0.0.1 \
  '/usr/bin/ldid -S/var/mobile/Media/fma-roothelper.ent /var/mobile/Media/FMAHelper'
```

## 6. 验证

```bash
J=$(ls -d /var/containers/Bundle/Application/.jbroot-* | head -1)
LC="$J/usr/bin/launchctl"
R=/rootfs/var/mobile/Library/Preferences/FindMyAlert
```

### 6.1 服务状态

```bash
"$LC" print system/com.findmyalert.daemon
```

应看到：

- `state = running`
- `program = <jbroot>/Library/FindMyAlert/FindMyAlertDaemon`
- `properties = ... runatload ...`

### 6.2 运行状态与心跳

```bash
cat "$R/daemon.pid"
cat "$R/daemon.status.json"
```

`daemon.status.json` 中 `pid` 应与 `launchctl print` 一致，`streamActive` 应为 `true`。

### 6.3 强制重启

```bash
"$LC" kickstart -k system/com.findmyalert.daemon
```

### 6.4 KeepAlive（崩溃自动拉起）

```bash
PID=$(cat "$R/daemon.pid"); kill -9 "$PID"; sleep 12
"$LC" print system/com.findmyalert.daemon | grep -E "state|runs|pid"
```

launchd 默认有 ~10 秒节流，等待 10–12 秒后应看到新的 pid、`runs` 加 1。

### 6.5 模拟启动时加载

```bash
"$LC" bootout system/com.findmyalert.daemon
"$LC" bootstrap system /Library/LaunchDaemons/com.findmyalert.daemon.plist
sleep 2
"$LC" print system/com.findmyalert.daemon | grep -E "state|pid"
```

> 真正的「重启后自启」还需要用户重新运行 Dopamine 激活越狱；launchd 在越狱环境恢复后按 `RunAtLoad` 加载本服务。

### 6.6 日志

launchd 模式下 daemon 的 stdout/stderr 是 `/dev/null`，`daemon.log` 基本为空；daemon 用 `os_log` 输出。Mac 侧实时查看：

```bash
idevicesyslog -u <UDID> | grep -i FindMyAlert
```

应能看到 `FindMyAlertDaemon started pid=...` 与日志流自检行。

## 7. 常见错误

### 7.1 `写入 LaunchDaemon plist 失败` / 写 `.jbroot-*` 返回 EPERM

原因：root helper 缺少 `com.apple.private.security.storage.AppBundles`。仅有 `platform-application`、`no-sandbox`、`absolute-path.read-write /` 时，root 进程写 jbroot 也会被沙盒拒绝（errno 1）。

处理：确认 `RootHelper/entitlements.plist` 含该键，重新构建 tipa 并覆盖安装 App；或用新 helper 重装服务。

### 7.2 `last exit code = 78: EX_CONFIG`

原因：`StandardOutPath` / `StandardErrorPath` 指向 launchd 无法创建文件的目录（例如 App bundle 容器）。当前实现固定为 `/dev/null`。

### 7.3 `last exit reason = OS_REASON_EXEC`，daemon 一启动就死

原因：二进制是通过 shell `cat`/`cp` 直接写进 jbroot 的。实测同样的字节，shell 复制后 launchd 报 `OS_REASON_EXEC`（签名/AMFI 校验失败），而 helper 用 `NSData` 读/写复制后可以正常执行。

处理：删掉持久二进制，改用 `roothide-install`（helper 内部 `FMACopyFile`）重新安装。签名必须在 jbroot 外完成（`/var/mobile/Media` 等）。

### 7.4 daemon 在跑，但 `daemon.pid` / `daemon.status.json` 不更新

- 从 SSH 查错目录了：App/daemon 用的是真实 rootfs，请看 `/rootfs/var/mobile/Library/Preferences/FindMyAlert`。
- 检查目录是否存在、属主是否可写（daemon 以 root 运行）。
- 不要给 daemon 的路径加 jbroot 前缀。

### 7.5 `stale: true` 或 App 提示需要重装

`roothide-status` 发现 plist 指向的不是持久路径，或持久二进制不存在。重新执行 §5.1 / §5.2。

### 7.6 `服务已注册，但守护进程未启动`

按顺序看：

1. `"$LC" print system/com.findmyalert.daemon | grep -E "last exit|state"`
2. `idevicesyslog` 是否有 `CODESIGNING` / `OS_REASON_EXEC`；
3. 重新用 helper 安装（确保走 NSData 复制）；
4. 检查 helper 的 entitlements 是否包含 `storage.AppBundles`。

### 7.7 launchctl 常见返回码

| 码 | 含义 | 处理 |
|---|---|---|
| `113` | 未找到服务 | 先 `bootstrap`，或确认 plist 路径 |
| `5` | I/O 错误 | plist 无效 / 权限不对（0644 root:wheel） |
| `37` | 已加载 | 先 `bootout` 再 `bootstrap` |

## 8. 卸载

App 内点「卸载自启」，或 SSH：

```bash
/var/mobile/Media/FMAHelper roothide-uninstall
```

如果 helper 已按 §5.2 第 5 步清理掉，从 tipa 重新解出并按 §5.2 上传后再执行。

helper 会先删除 plist 与持久二进制，再 `bootout` 并清理残留进程（bootout 可能杀掉 daemon，所以放最后）。

共享状态目录 `/var/mobile/Library/Preferences/FindMyAlert` 不会被删除；需要彻底清理时手动删除。

## 9. 安全建议

- daemon 与 helper 都以 root 运行；helper 用完不要留在 `/var/mobile/Media`，调试脚本及时删除。
- `~/.ssh/andromeda_debug_ed25519` 只放 Mac，权限 600；不再调试时从手机 `authorized_keys` 移除对应公钥。
- TrollStore 的 `apple-magnifier` URL Scheme 仅临时开启，安装完立即还原并 `refresh-all`。
- 不要把任意路径/命令写进配置交给 daemon 执行；状态目录不要放明文密钥。

## 附录 A：plist 模板（当前实现）

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.findmyalert.daemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>&lt;jbroot&gt;/Library/FindMyAlert/FindMyAlertDaemon</string>
        <string>--daemon</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
    <key>UserName</key><string>root</string>
    <key>ProcessType</key><string>Background</string>
    <key>EnvironmentVariables</key>
    <dict><key>DISABLE_TWEAKS</key><string>1</string></dict>
    <key>StandardOutPath</key><string>/dev/null</string>
    <key>StandardErrorPath</key><string>/dev/null</string>
</dict>
</plist>
```

说明：

- `KeepAlive.SuccessfulExit=false`：崩溃/非零退出自动拉起，正常停止（SIGTERM → exit 0）保持停止。
- RootHide 的 launchd 会把 `/dev/null` 解析为 `<jbroot>/dev/null`，指向真实 `/dev/null`，可正常工作。
- launchd 可能给 plist 增加 `__Patched` 键，这是 RootHide 的正常行为，不要手动删除。

## 附录 B：helper 命令

| 命令 | 作用 |
|---|---|
| `start <daemonPath>` | plist 存在且指向可执行文件时走 `launchctl bootstrap`，否则 `posix_spawn` 兜底 |
| `stop` | `bootout` + 结束所有 `FindMyAlertDaemon` 进程 |
| `status` | 运行 pid + `daemon.status.json` 快照 |
| `roothide-status` | `detected/jbroot/installed/stale/daemonPath/running/pid` |
| `roothide-install <daemonPath>` | 复制到持久路径、写 plist、bootstrap、等待启动 |
| `roothide-uninstall` | 删除 plist/持久二进制、bootout、清理进程 |
| `test-notify <daemonPath>` | 让 daemon 提交一条测试通知 |

## 附录 C：2026-12-10 实测记录

- 环境：iPhone14,6 / iOS 15.4 / Dopamine RootHide / TrollStore。
- 修复前：`roothide-install` 返回 `{"error":"写入 LaunchDaemon plist 失败"}`；探针确认写 `.jbroot-*` 为 `EPERM`。
- 修复后：
  - plist 注册成功，`state = running`；
  - `kill -9` 后 KeepAlive 自动重启（`runs = 2`，新 pid）；
  - `bootout` + `bootstrap` 成功拉起；
  - `daemon.pid` / `daemon.status.json` 与 App 一致，`streamActive = true`。
