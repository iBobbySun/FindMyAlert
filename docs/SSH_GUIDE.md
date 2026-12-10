# Andromeda 真机 SSH 连接手册

> 适用环境：iPhone（示例：iPhone14,6 / iOS 15.4）Dopamine **RootHide** 越狱 + TrollStore，手机已安装 OpenSSH。
> 本文只记录连接与排障，不包含设备密码或私钥。

## 1. 前置条件

- 手机处于**已越狱**状态（RootHide / Dopamine 已激活），OpenSSH 已安装并监听 22 端口。
- Mac 已安装 `libimobiledevice`（含 `iproxy`、`idevice_id`）：
  ```bash
  brew install libimobiledevice
  ```
- 调试私钥（只在 Mac 上）：`~/.ssh/andromeda_debug_ed25519`；对应公钥已加入手机的 `/var/root/.ssh/authorized_keys`。**不要泄露私钥。**

## 2. 通过 USB 建立 SSH 隧道

保持手机解锁并连接 USB，然后在 Mac 的独立终端里运行：

```bash
idevice_id -l
```

确认能看到设备 UDID 后：

```bash
iproxy 2222 22
```

`iproxy` 必须保持运行。另开一个终端登录：

```bash
ssh -i ~/.ssh/andromeda_debug_ed25519 \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -p 2222 root@127.0.0.1
```

登录成功后可执行 `id` 确认是 `uid=0(root)`。

端口被占用或隧道残留时：

```bash
pkill -f "iproxy 2222 22"
```

然后重新启动 `iproxy`。

## 3. 首次配置密钥（如尚未安装）

在 Mac 上生成专用调试密钥：

```bash
ssh-keygen -t ed25519 -f ~/.ssh/andromeda_debug_ed25519 -N ""
cat ~/.ssh/andromeda_debug_ed25519.pub
```

在手机上（NewTerm + `sudo -s`，或 Filza 以 root 编辑）执行：

```bash
mkdir -p /var/root/.ssh
echo '<把上面的公钥整行粘贴到这里>' >> /var/root/.ssh/authorized_keys
chmod 700 /var/root/.ssh
chmod 600 /var/root/.ssh/authorized_keys
```

之后即可用第 2 节的 `ssh -i ...` 免密登录。

## 4. RootHide 命名空间注意事项（重要）

- SSH 登录的是**越狱命名空间**；TrollStore 和普通 App 运行在另一套命名空间。
- `/var/jb` 在 App/全局命名空间可能被掩码成只读的 `/`；RootHide 的真实越狱根在：
  `/var/containers/Bundle/Application/.jbroot-*`
- **App Group 容器是两边都可靠可见的共享通道**，例如：
  `/var/mobile/Containers/Shared/AppGroup/<UUID>`
- 在 `.jbroot-*` 内用 `ldid` 重签二进制可能触发 `SIGKILL - CODESIGNING`；请在 jbroot **外面**（App Group、`/var/mobile/Library`、`/var/mobile/Media` 等）签名，再用 `cat`/读写复制进去。
- 某些 helper 在 SSH 下看不到 App 侧刚创建的文件，优先把交换文件放在 App Group。

## 5. 常用命令

查找 App Group（定时定位的共享目录）：

```bash
find /var/mobile/Containers/Shared/AppGroup -maxdepth 2 \
  -name .com.apple.mobile_container_manager.metadata.plist \
  -exec grep -l group.live.cclerc.geraniumBookmarks {} +
```

设 `G=/var/mobile/Containers/Shared/AppGroup/<UUID>` 后：

```bash
tail -f "$G/daemon.log"
cat "$G/daemon-heartbeat.json"
cat "$G/schedule-state.json"
cat "$G/schedules.json"
```

查看定时定位守护进程：

```bash
/var/jb/bin/launchctl print system/com.son3ra1n.andromeda.scheduler
```

重启守护进程（修改/替换 helper 后）：

```bash
/var/jb/bin/launchctl kickstart -k system/com.son3ra1n.andromeda.scheduler
```

查找 TrollStore：

```bash
find /var/containers/Bundle/Application -maxdepth 2 -name TrollStore.app
```

查找 TrollStore 数据容器（Documents/Inbox 所在的那个）：

```bash
find /var/mobile/Containers/Data/Application -maxdepth 2 \
  -name .com.apple.mobile_container_manager.metadata.plist \
  -exec grep -l com.opa334.TrollStore {} +
```

启动 App / TrollStore：

```bash
uiopen --bundleid com.son3ra1n.andromeda
uiopen --bundleid com.opa334.TrollStore
```

## 6. 常见问题

| 现象 | 处理 |
|---|---|
| `Connection refused` / `kex_exchange_identification: Connection reset` | OpenSSH 未运行或隧道端口不对；检查 OpenSSH 是否启动，重新 `iproxy`。 |
| `Permission denied (publickey,password,...)` | 公钥未安装/权限不对；确认登录用户是 `root`，`authorized_keys` 为 600、目录为 700。 |
| 端口 2222 被占用 | `pkill -f "iproxy 2222 22"` 后重启。 |
| 登录后看不到 App 刚写的文件 | 命名空间差异；改用 App Group 共享目录。 |
| 签名后二进制一运行就被杀（137 / `SIGKILL - CODESIGNING`） | 在 jbroot 内签名会触发 AMFI；在 jbroot 外签名后再复制进去。 |
| 设备锁屏后 `uiopen` 无效 | 解锁手机并保持可用；UI 类操作需要前台。 |

## 7. 安全建议

- 私钥只保存在自己的 Mac，权限 600。
- 不再需要调试时，删除手机 `/var/root/.ssh/authorized_keys` 中对应行，并妥善保管/更换 root 密码。
- OpenSSH 默认端口对局域网开放，建议仅在需要时启用，或限制访问来源。
