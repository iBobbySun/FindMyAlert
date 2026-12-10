# 在 TrollStore / RootHide App 中安装 LaunchDaemon 手册

> 适用：iOS 15.4 Dopamine **RootHide** + TrollStore；任何需要 root 后台任务的 App（示例为 Andromeda 的定时定位 daemon）。
> 目标：让 App 正确安装、更新、卸载一个 launchd 常驻/定时守护进程，并避开 RootHide 的命名空间、签名与权限坑。

## 1. 总体架构（推荐）

```
App（TrollStore 安装，无沙盒/平台权限）
  └─ root helper（spawnRoot / persona uid 0）
       ├─ 解析真实 jbroot 与 App Group
       ├─ 复制 daemon 二进制到持久路径
       ├─ 写 LaunchDaemon plist
       └─ launchctl bootout + bootstrap
launchd（jbroot 命名空间）
  └─ daemon（root）
       ├─ 读 App Group 内的配置/任务
       ├─ 执行后台任务（定位、同步等）
       └─ 写状态/日志/心跳到 App Group
App 读 App Group 状态 → UI 展示
```

原则：

- **App 不直接写系统目录**；所有安装/重载通过 root helper。
- **daemon 不依赖 App 存活**；App 划掉/后台挂起仍执行。
- **App 与 daemon 的交换文件放 App Group 容器**；不要依赖 `/var/mobile/Library`（RootHide 两个命名空间可能不一致）。
- daemon 二进制放到**包外持久路径**；App 更新/TrollStore 重装会换 bundle 容器。

## 2. 文件布局

| 内容 | 建议路径 | 权限/属主 |
|---|---|---|
| daemon 二进制 | `<JBROOT>/Library/<YourApp>/<daemon>` | `0755 root:wheel` |
| plist | `<JBROOT>/Library/LaunchDaemons/<label>.plist` | `0644 root:wheel` |
| 配置/任务 | `<AppGroup>/config.json` | App 可写，daemon 可读 |
| 状态/日志/心跳 | `<AppGroup>/state.json`、`daemon.log`、`daemon-heartbeat.json` | daemon 写，App 读 |

- rootless/RootHide **不要**写 `/Library/LaunchDaemons`（系统卷只读）。
- 不建议把 daemon 只放在 App bundle 内运行：路径随 App 更新变化，且 TrollStore 重装会改容器。

## 3. 解析真实 jbroot（RootHide 核心）

普通 rootless：`/var/jb` 可写，直接用。

RootHide 的 App/全局命名空间里，`/var/jb` 可能被掩码成只读 `/`；真实越狱根在：

```bash
/var/containers/Bundle/Application/.jbroot-*
```

Objective-C 检测示例：

```objc
static NSString* resolveJailbreakPrefix(void) {
    NSFileManager* fm = [NSFileManager defaultManager];
    // 普通 rootless
    if ([fm fileExistsAtPath:@"/var/jb"] &&
        access("/var/jb/Library/LaunchDaemons", W_OK) == 0) {
        return @"/var/jb";
    }
    // RootHide：扫描 .jbroot-*
    for (NSString* root in @[@"/var/containers/Bundle/Application",
                             @"/private/var/containers/Bundle/Application"]) {
        for (NSString* e in [fm contentsOfDirectoryAtPath:root error:nil]) {
            if (![e hasPrefix:@".jbroot-"]) continue;
            NSString* c = [root stringByAppendingPathComponent:e];
            if ([fm fileExistsAtPath:[c stringByAppendingPathComponent:@"Library/LaunchDaemons"]] &&
                ([fm fileExistsAtPath:[c stringByAppendingPathComponent:@"bin/launchctl"]] ||
                 [fm fileExistsAtPath:[c stringByAppendingPathComponent:@"usr/bin/launchctl"]])) {
                return c;
            }
        }
    }
    return @"";
}
```

- 使用 `<JBROOT>/bin/launchctl` 或 `<JBROOT>/usr/bin/launchctl`，优先于系统 `/bin/launchctl`。
- **不要用 `/bin/sh -c "launchctl ..."` 包一层**：RootHide 的 App 命名空间可能没有 `/bin/sh`；直接 `posix_spawn` 调 launchctl，需要输出就管道捕获。
- App Group 容器发现：扫描
  `/var/mobile/Containers/Shared/AppGroup/*/.com.apple.mobile_container_manager.metadata.plist`
  的 `MCMMetadataIdentifier`，匹配你的 `group.*`。

## 4. 安装流程（helper 伪代码）

```objc
NSString* jb = resolveJailbreakPrefix();
NSString* group = resolveAppGroup();          // /var/mobile/Containers/Shared/AppGroup/<UUID>
NSString* helperDest = [jb stringByAppendingPathComponent:@"Library/YourApp/daemon"];
NSString* plistDest  = [jb stringByAppendingPathComponent:@"Library/LaunchDaemons/com.example.daemon.plist"];

// 1. 复制二进制（RootHide 下 copyfile 可能异常，建议读 NSData 再写）
NSData* bin = [NSData dataWithContentsOfFile:sourceHelperPath];
[bin writeToFile:helperDest options:NSDataWritingAtomic error:nil];
chmod(helperDest.fileSystemRepresentation, 0755);

// 2. 写 plist（ProgramArguments 必须是绝对路径）
[plistXML writeToFile:plistDest atomically:YES encoding:NSUTF8StringEncoding error:nil];
chmod(plistDest.fileSystemRepresentation, 0644);

// 3. 重载
launchctl bootout system <plistDest>        // 忽略“未加载”错误
launchctl bootstrap system <plistDest>      // 失败可回退 load -w
launchctl print system/<label>              // 验证已注册
```

- `bootout`/`bootstrap` 失败时回退 `load -w <plist>`；再失败用 `print system/<label>` 判断是否已加载。
- 安装动作要在 helper 的**早期分支**执行，避免加载额外的框架改变进程环境。
- 返回明确的退出码给 App，并把每一步写日志到 App Group，方便诊断。

## 5. plist 模板

常驻轮询（推荐用于动态配置）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.example.daemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>/真实JBROOT/Library/YourApp/daemon</string>
        <string>loop</string>
        <string>com.example.daemon</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>5</integer>
    <key>ProcessType</key><string>Background</string>
    <key>StandardOutPath</key><string>/AppGroup/daemon-stdout.log</string>
    <key>StandardErrorPath</key><string>/AppGroup/daemon-stderr.log</string>
</dict>
</plist>
```

固定时刻触发（launchd 日历）：

```xml
<key>StartCalendarInterval</key>
<array>
  <dict><key>Hour</key><integer>8</integer><key>Minute</key><integer>0</integer></dict>
  <!-- 每周：Weekday 0/7=周日，1=周一… -->
  <dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>7</integer><key>Minute</key><integer>30</integer></dict>
</array>
<key>RunAtLoad</key><false/>
```

注意：

- launchd `StartCalendarInterval` **不回溯**错过的时刻；App 打开时做补执行。
- 日历触发在深度睡眠可能延后；需要精确到分钟且频繁改配置时，用常驻轮询。
- 轮询 daemon **不要**保留 launchd 的“提前量”（例如 +120 秒）；只在 `now >= due` 时执行，否则会提前触发。

## 6. 调度模型选择

| | StartCalendarInterval | 常驻轮询 loop |
|---|---|---|
| 配置变化 | 需重写 plist + bootout/bootstrap | 只改 App Group 文件 |
| 精度 | 分钟级，睡眠可能延后 | 轮询间隔（如 5 秒） |
| 功耗 | 仅到点唤醒 | 常驻轮询，略高 |
| 补执行 | 无 | App/daemon 可做 12h 窗口 |
| RootHide | 兼容，但需正确 jbroot | 兼容，推荐 |

轮询 daemon 建议：

- 每 5 秒读配置、计算 due、执行、更新 `state.json` 与 `daemon-heartbeat.json`；
- 心跳用于 App 判断“已就绪/需要重装”；
- 用 `lastFiredByID` + 时间戳去重；忽略早于任务创建/更新时间的事件；
- 与 App 前台任务冲突时（如路线回放），用 App 写的 heartbeat 让 daemon 主动让位。

## 7. RootHide / 签名 / 权限坑

1. **不要在 `.jbroot-*` 内签名**：ldid 写签名可能触发 `SIGKILL - CODESIGNING`。在 jbroot 外（App Group、`/var/mobile/Library`、`/var/mobile/Media`）签名，再读/写复制进去。
2. **host ldid 签名不一定被接受**：某些二进制需要设备端 ldid 重签；准备一个已验证可运行的签名版本。TrollStore 安装 App 时会重签嵌套二进制，安装后检查 `ldid -e`。
3. **必需权益**：例如定位模拟需要 `com.apple.locationd.simulation`；后台任务/文件访问按需最小化。用 `ldid -e` 校验。
4. **App 命名空间可能没有 `/bin/sh`**：所有系统调用/launchctl 用 posix_spawn 直连。
5. **`/var/mobile/Library` 在两个命名空间可能不一致**：App↔daemon 交换文件放 App Group。
6. **App 更新**：持久 helper 不受影响；App 启动时校验 helper 版本/指纹并重装；bundle 内 helper 可能被 TrollStore 重签。
7. **卸载顺序**：先删 plist/持久二进制，最后 `bootout`（bootout 可能杀掉当前 daemon 进程，放最后）。
8. **自清理**：daemon 启动时检查 App 是否仍安装；卸载后自删 plist/二进制，避免孤儿进程。检查失败时宁可保留，不要误删。
9. **不要写系统卷** `/Library/LaunchDaemons`（rootless/RootHide 只读）。
10. **plist 属主/权限**：plist 0644 root、二进制 0755 root；目录不要 0777（App Group 由系统管理）。

## 8. 调试清单

1. 手动运行 daemon：`sudo <jbroot>/Library/YourApp/daemon <action>`，确认退出码与日志。
2. 手动安装：helper `install` → `launchctl print system/<label>` 应为 `state = running` 或 `not running`（RunAtLoad=false 时正常）。
3. 强制触发：`launchctl kickstart -k system/<label>`。
4. 划掉 App / 后台 / 锁屏：确认 daemon 仍执行。
5. 重启后重新越狱：`RunAtLoad` daemon 自动启动；日历任务错过的由 App 补执行。
6. 查看日志：
   ```bash
   tail -f <AppGroup>/daemon.log
   cat <AppGroup>/state.json
   cat <AppGroup>/daemon-heartbeat.json
   ```
7. 常见 launchctl 错误：`113` 未找到服务、`5` I/O（plist 无效/权限）、`37` 已加载（bootout 后再试）。

## 9. 安全建议

- daemon 以 root 运行：配置格式严格校验，**不要**把任意路径/命令写进配置执行。
- 最小权限原则；不需要时禁用/卸载 daemon。
- plist 和二进制权限固定；App Group 文件不要放敏感明文密钥。
- 调试用 SSH/URL Scheme 用完及时关闭（见 `SSH_GUIDE.md` 与 `TROLLSTORE_SSH_INSTALL.md`）。

## 10. Andromeda 实例

- Label：`com.son3ra1n.andromeda.scheduler`
- 持久 binary：`<jbroot>/Library/Andromeda/GeraniumRootHelper`
- 共享目录：App Group `group.live.cclerc.geraniumBookmarks`
- 模式:常驻轮询（5 秒），配置 `schedules.json`，状态 `schedule-state.json`，心跳 `daemon-heartbeat.json`，日志 `daemon.log`
- 关键修复：RootHide 下解析 `.jbroot-*`；launchctl 直连（无 shell）；轮询移除 2 分钟提前量，严格到点；设备端 ldid 在 jbroot 外签名后复制。
