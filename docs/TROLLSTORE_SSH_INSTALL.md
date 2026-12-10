# 通过 SSH 使用 TrollStore 安装 tipa 手册

> 适用环境：iOS 15.4 Dopamine **RootHide** + TrollStore 2.x，SSH 连接方式见 [SSH_GUIDE.md](SSH_GUIDE.md)。
> 目标：不点手机，用 SSH 把 `.tipa` 交给 TrollStore 完成安装。

## 0. 先说结论与踩坑

- **不要**直接用：
  ```bash
  "$TS/trollstorehelper" install /path/app.tipa force
  ```
  在 RootHide 的 SSH 环境里会返回 **166**：`The IPA file does not exist or is not accessible.`。源码确认 `install` 参数本身没问题（接受 `.ipa/.tipa` 路径，`force` 是单独的字符串参数），问题是 RootHide 把 helper 放进了受限命名空间，看不到你给的文件/容器。
- 可行方式：让 **TrollStore.app 自己**执行安装。推荐 **URL Scheme**（可全 SSH 触发）；也可以走 TrollStore UI 手动选择文件。

## 1. 发现 TrollStore 路径

```bash
TS=$(find /var/containers/Bundle/Application -maxdepth 2 -name TrollStore.app | head -1)
echo "$TS"
```

找到 TrollStore 的数据容器（含 `Documents/Inbox` 的那个）：

```bash
find /var/mobile/Containers/Data/Application -maxdepth 2 \
  -name .com.apple.mobile_container_manager.metadata.plist \
  -exec grep -l com.opa334.TrollStore {} +
```

记作：

```bash
TS_DATA=/var/mobile/Containers/Data/Application/<UUID>
```

## 2. 方案 A：启用 apple-magnifier URL Scheme（推荐）

TrollStore 默认没有在 Info.plist 声明该 Scheme；需要临时写入。

### 2.1 备份

```bash
cp "$TS/Info.plist" /var/mobile/Media/Downloads/TrollStore-Info.plist.bak
```

### 2.2 在 Mac 上修改真实 Info.plist

RootHide 下设备上的 `trollstorehelper url-scheme enable` 可能静默写不进去，建议在 Mac 上改好再传回：

```bash
scp -P 2222 root@127.0.0.1:"$TS/Info.plist" ./TrollStore-Info.plist

python3 - <<'PY'
import plistlib
p = 'TrollStore-Info.plist'
with open(p, 'rb') as f:
    d = plistlib.load(f)
d['CFBundleURLTypes'] = [{
    'CFBundleURLName': 'com.opa334.TrollStore',
    'CFBundleURLSchemes': ['apple-magnifier'],
}]
with open(p, 'wb') as f:
    plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
PY

scp -P 2222 ./TrollStore-Info.plist root@127.0.0.1:"$TS/Info.plist"
```

手机侧修正权限：

```bash
chown _installd:_installd "$TS/Info.plist"
chmod 644 "$TS/Info.plist"
```

### 2.3 刷新 LaunchServices（会 respring）

```bash
"$TS/trollstorehelper" refresh-all
```

手机会短暂回主屏；等 SpringBoard 恢复后再继续。解锁手机。

### 2.4 把 tipa 放进 TrollStore 自己的 Documents

```bash
scp -P 2222 ./YourApp.tipa root@127.0.0.1:"$TS_DATA/Documents/YourApp.tipa"
```

```bash
chown mobile:mobile "$TS_DATA/Documents/YourApp.tipa"
chmod 640 "$TS_DATA/Documents/YourApp.tipa"
```

### 2.5 触发安装

```bash
uiopen --url "apple-magnifier://install?url=file://$TS_DATA/Documents/YourApp.tipa"
```

说明：

- TrollStore 会用 URLSession 下载 `url` 指向的文件，实测 `file://` 可用；它会先复制到 `$TS_DATA/tmp/tmp.ipa`。
- 如果弹出安装确认，点 **Install** 即可。
- 想免确认，可临时设置 TrollStore 偏好（**安装完请恢复/删除**）：
  ```bash
  # 文件：$TS_DATA/Library/Preferences/com.opa334.TrollStore.plist
  installAlertConfiguration = 2
  # 0 = 总是确认；1 = 仅远程/URL 安装确认；2 = 不确认
  ```
  修改后 `killall TrollStore` 再触发。

### 2.6 验证

```bash
find /var/containers/Bundle/Application -maxdepth 2 -name 'YourApp.app'
uiopen --bundleid <YourAppBundleID>
```

### 2.7 还原（强烈建议）

```bash
cp /var/mobile/Media/Downloads/TrollStore-Info.plist.bak "$TS/Info.plist"
chown _installd:_installd "$TS/Info.plist"
chmod 644 "$TS/Info.plist"
"$TS/trollstorehelper" refresh-all
```

再删除临时 tipa、TrollStore 偏好文件与备份。URL Scheme 开启期间，任何 App/网页都可以触发安装，存在安全风险。

## 3. 方案 B：TrollStore UI 手动安装（无需改 Scheme）

- 把 tipa 放到手机 `/var/mobile/Media/Downloads/`（Files 可见）或通过 AirDrop/分享发送；
- 打开 TrollStore → 右上角 **+** → 选择 tipa → Install；
- 或在“文件”App 中点击 tipa → 用 TrollStore 打开。
- 需要手机解锁并手动点一次，但不需要修改 TrollStore 的 Info.plist。

## 4. 常见问题

| 现象 | 原因与处理 |
|---|---|
| `trollstorehelper returning 166` | IPA 对 helper 不可见。不要从 SSH 直接跑 helper；改用本手册的 URL Scheme / App 内安装，或把文件放进 TrollStore 自身 Documents。 |
| `uiopen` 返回 0 但无反应 | 手机锁屏或 TrollStore 未在前台；先解锁。文件必须对 TrollStore 可读（自身 Documents 最稳）。 |
| Scheme 不生效 | Info.plist 改的不是真实 app bundle（RootHide 命名空间差异），或未执行 `refresh-all`；确认 `CFBundleURLTypes` 后 respring。 |
| 安装确认不出现/一直不装 | 偏好未被读取或被缓存；重启 TrollStore 或改用手动 +。 |
| 修改 Info.plist 后 TrollStore 启动异常 | 用备份恢复并 `refresh-all`。 |
| 安装后 helper 变化 | TrollStore 会在安装时重新签名嵌套二进制；如自定义 helper 需保持特定签名，安装后检查/替换。 |

## 5. 本机示例路径（仅作参考，UUID 因设备而异）

- TrollStore：`/var/containers/Bundle/Application/9FFB4D8B-8299-451B-BDC6-A84C522CBFE5/TrollStore.app`
- TrollStore 数据容器：`/var/mobile/Containers/Data/Application/75F2B742-0D6F-4840-8499-6516FC8B5F85`
- App Group：`/var/mobile/Containers/Shared/AppGroup/43E8CF90-9D2A-48DD-9866-A9A8452A1D3C`

请始终用第 1 节的命令重新发现，不要直接照抄 UUID。
