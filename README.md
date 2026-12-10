# find my (FindMyAlert)

面向 **iOS 15.4（Dopamine roothide 越狱 + TrollStore）** 的独立查找监听通知 App（主屏幕显示名称为 **find my**）。
实时监听系统「查找」App 的设备定位（`findmydeviced`）与联系人位置共享（`fmfd`）触发的远程定位链路，并由本独立 App 发出**完全自定义内容**的系统通知。

## 核心特性

1. **实时查岗监控（低误报）**
   - 独立轻量化后台守护进程 `FindMyAlertDaemon` 通过私有框架 `LoggingSupport.framework` (`OSLogEventLiveStream`) 实时分析 `findmydeviced`、`fmfd`、`findmylocateagent` 以及 `SpringBoard` 的「查找」App 生命周期日志（限 `com.apple.FrontBoard` 子系统）；`apsd`、`locationd`、`runningboardd` 实测没有有效贡献，已从订阅中移除。
   - 多信号时间窗关联状态机 + 噪音过滤（自动忽略 AirTag 信标、常规心跳、本机「查找」App 前后台状态）+ 同类型提醒最小间隔（实时日志页可调，含远程指令重发）。
   - 「查找设备」与「查找联系人」两类通知可分别开关（通知设置页），关闭的类型不再推送通知，也不占用同类型冷却。
2. **完全自定义通知内容**
   - 支持**固定伪装文案**（如快递驿站通知、日程提醒等，原样发送），也支持动态占位符：
     - `{type}`：定位类型（查找设备 / 查找联系人 / 查找位置）
     - `{time}`：触发时间（`HH:mm:ss`）
     - `{date}`：完整日期时间（`yyyy-MM-dd HH:mm:ss`）
     - `{process}`：触发进程名
     - `{detail}`：日志摘要
   - 支持统一文案或按「查找设备」/「查找联系人」分别定制标题与正文。iOS 15 起「查找朋友」已并入「查找」App，系统不再提供独立的「查找朋友」App。
   - 支持通知提示音、时效性通知（Time Sensitive），以及可选锁屏系统弹窗（`CFUserNotification`）。
3. **Dopamine roothide 开机自启**
   - 支持手动一键启停 Root 守护进程，也支持在 App 内一键将守护服务注册到 `.jbroot-*/Library/LaunchDaemons/com.findmyalert.daemon.plist`，实现重启越狱环境后自动后台监控。

## 构建 `.tipa`

依赖环境：macOS + Xcode + Homebrew `ldid`

```bash
# 运行核心检测引擎单元测试
clang -fobjc-arc -Wall -Werror -framework Foundation Daemon/DetectionEngine.m Tests/DetectionEngineTests.m -o /tmp/DetectionEngineTests && /tmp/DetectionEngineTests

# 运行日志流过滤规则单元测试
clang -fobjc-arc -Wall -Werror -framework Foundation Daemon/LiveLogStream.m Tests/LiveLogStreamFilterTests.m -o /tmp/LiveLogStreamFilterTests && /tmp/LiveLogStreamFilterTests

# 构建签名并打包 .tipa
bash Scripts/build_tipa.sh
```

构建产物：`build/FindMyAlert_v1.0.18.tipa`

## 真机安装与使用（iOS 15.4 Dopamine roothide）

1. 将 `build/FindMyAlert_v1.0.18.tipa` 发送到手机，使用 **TrollStore** 安装。
2. 首次打开 **find my**：
   - 允许通知权限（建议在「系统设置 → 通知 → find my」确认横幅、锁屏、声音、时效性通知均开启）。
3. 在 **通知设置** 标签页选择接收哪些查岗类型（默认「查找设备」与「查找联系人」都接收，可只保留一种），并定制你希望显示的通知标题/副标题/正文（支持快捷伪装模板），分别点击「发送 App 测试通知」与「由后台守护进程发送测试通知」确认弹窗正常。
4. 在 **监控** 标签页点击「启动后台监控」；如需开机自启，点击「安装 LaunchDaemon 自启」。
   - **注意**：如需在 TrollStore 中卸载 App，请先在 **监控** 标签页点击「卸载开机自启」。
5. 用另一台设备通过「查找」App 的「设备」或「联系人」定位本机进行实测；可在 **实时日志** 标签页查看命中的系统日志并调整灵敏度（`严格防误报` / `标准推荐` / `高灵敏度`）。

## 实机日志捕获与回放（校准规则）

判定规则需要按实机日志校准。**实时日志** 标签页的「实机日志捕获」可以记录一段限时的日志（订阅范围内的全部日志，包括会被相关性过滤掉的行；`apsd`、`locationd`、`runningboardd` 和「查找」App 已不在订阅范围）：

1. 点「开始 10 分钟全量捕获」（最多 10 分钟或 20000 行；开始新捕获会覆盖上一次的文件）。
2. 用另一台设备做一次设备定位和一次联系人定位；需要验证误报时，再打开本机「查找」App 浏览一下。
3. 点「停止捕获」（或等它自动结束），点「分享捕获文件」把 `capture.jsonl` 导出。
4. 在 Mac 上回放：

```bash
clang -fobjc-arc -Wall -Werror -framework Foundation Daemon/DetectionEngine.m Daemon/LiveLogStream.m Tools/ReplayCapture.m -o /tmp/ReplayCapture
```

```bash
/tmp/ReplayCapture capture.jsonl
```

输出里每一行是引擎对这条日志的处理结果：`triggered`、`suppressed-self-open`、`suppressed-cooldown`、`suppressed-disabled-type`（该类型通知已在设置里关闭）、`push-evidence`、`no-trigger`（命中信号但未达到报警条件）、`no-hit`（未命中信号）、`noise`、`aps-noise`、`self-open-marker`、`self-background-marker`、`filtered`（被日志流过滤）。`captured` 列是抓取当时的处理结果，和新结果不同说明规则改动改变了判定。`--sensitivity strict|balanced|sensitive` 可以按指定档位回放，`--quiet` 只输出统计。`Tests/Fixtures/synthetic_capture.jsonl` 是一份格式示例。
