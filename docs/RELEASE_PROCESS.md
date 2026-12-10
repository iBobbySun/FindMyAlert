# 代码变更与发版管理流程

> 适用：FindMyAlert 仓库（iBobbySun/FindMyAlert）。目标是把「改代码 → 提交 → PR → 合并 → 发版 → GitHub Release → 真机安装」拆成明确的门禁，每一步都由用户确认后再执行。

## 0. 原则

- **一步一确认**：提交、推送、开 PR、合并、打 tag、创建 Release、删除分支，未经用户明确同意都不执行。
- **不在 `main` 直接提交**：先建 `fix/…`、`feat/…`、`docs/…` 或 `release/vX.Y.Z` 分支。
- **不改写已推送历史**：不 force-push；已发布的 tag 不移动、不覆盖。
- **工作区干净再进入下一步**：每步开始前先 `git status`，确认没有遗漏或不该提交的文件。
- `build/`、`*.tipa` 已在 `.gitignore` 中，构建产物只作为 Release 资产，不提交。

## 1. 日常代码变更

1. 完成改动，按 README 跑单测：

   ```bash
   clang -fobjc-arc -Wall -Werror -framework Foundation Daemon/DetectionEngine.m Tests/DetectionEngineTests.m -o /tmp/DetectionEngineTests && /tmp/DetectionEngineTests
   clang -fobjc-arc -Wall -Werror -framework Foundation Daemon/LiveLogStream.m Tests/LiveLogStreamFilterTests.m -o /tmp/LiveLogStreamFilterTests && /tmp/LiveLogStreamFilterTests
   ```

2. 检查 `git status` / `git diff`，确认没有密钥、构建产物或无关文件。
3. **提示用户**：是否提交。确认后：

   ```bash
   git switch -c fix/<short-description>     # 已在分支上则跳过
   git add <files>
   git commit -m "<type>: <summary>" \
     -m "<what changed and why>" \
     -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
   ```

4. **提示用户**：是否推送并创建 PR。确认后：

   ```bash
   git push -u origin <branch>
   gh pr create --repo iBobbySun/FindMyAlert --base main --head <branch> \
     --title "<title>" --body "<what / why / verification>"
   ```

5. **提示用户**：是否合并。确认后：

   ```bash
   gh pr merge <number> --repo iBobbySun/FindMyAlert --merge
   git switch main && git pull --ff-only origin main
   ```

6. 合并后如需删除特性分支，单独询问用户，不默认删除。

## 2. 发版（vX.Y.Z）

触发条件：用户明确说「发版 / release / 发布」；或合并了面向用户的修复后，在收尾时询问是否发版。**不要自动发版。**

### 2.1 准备

```bash
git switch main && git pull --ff-only origin main
git switch -c release/vX.Y.Z
```

### 2.2 升版本号

版本号在 `FindMyAlert.xcodeproj/project.pbxproj` 的 **Debug 和 Release 两套配置**里，两处都要改：

- `MARKETING_VERSION`：`X.Y.Z`
- `CURRENT_PROJECT_VERSION`：上一个 build 号 + 1

同时更新：

- `README.md` 中的 `build/FindMyAlert_vX.Y.Z.tipa`
- `docs/FINDMYALERT_DEPLOY_GUIDE.md` 中的版本与 tipa 文件名
- `实机验证报告_2026-12-10.md` 追加本次版本的验证章节（若本次有真机验证）

### 2.3 测试与构建

```bash
# 两条单测（见 §1.1）
./Scripts/build_tipa.sh
```

校验产物：

```bash
rm -rf /tmp/fma-release && unzip -q build/FindMyAlert_vX.Y.Z.tipa -d /tmp/fma-release
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /tmp/fma-release/Payload/FindMyAlert.app/Info.plist
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /tmp/fma-release/Payload/FindMyAlert.app/Info.plist
ldid -e /tmp/fma-release/Payload/FindMyAlert.app/FindMyAlertRootHelper | grep -E "storage.AppBundles|no-sandbox"
shasum -a 256 build/FindMyAlert_vX.Y.Z.tipa
```

### 2.4 提交 release 分支

```bash
git add FindMyAlert.xcodeproj/project.pbxproj README.md docs/FINDMYALERT_DEPLOY_GUIDE.md "实机验证报告_2026-12-10.md"
git commit -m "Release vX.Y.Z: <summary>" -m "<changelog>" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
git push -u origin release/vX.Y.Z
```

### 2.5 PR 与合并

```bash
gh pr create --repo iBobbySun/FindMyAlert --base main --head release/vX.Y.Z \
  --title "Release vX.Y.Z: <summary>" --body "<changelog + verification + artifact SHA>"
# 用户确认后
gh pr merge <number> --repo iBobbySun/FindMyAlert --merge
git switch main && git pull --ff-only origin main
```

### 2.6 tag 与 GitHub Release

tag 打在 **合并提交** 上（与历史 `v1.0.17` / `v1.0.18` 一致），不要打在 release 分支提交上：

```bash
MERGE=$(git rev-parse HEAD)   # 确认 HEAD 是 Merge pull request #N
git tag vX.Y.Z "$MERGE"
git push origin vX.Y.Z
```

Release 命名与正文沿用现有风格：

```bash
gh release create vX.Y.Z build/FindMyAlert_vX.Y.Z.tipa \
  --repo iBobbySun/FindMyAlert \
  --title "find my (FindMyAlert) vX.Y.Z" \
  --notes-file /tmp/fma-release-notes-vX.Y.Z.md \
  --latest
```

正文用中文，包含：

- `## 修复` / `## 优化` / `## 文档`
- `## 实机验证（iPhone14,6 / iOS 15.4）`
- `## 安装`（TrollStore 覆盖安装；如 daemon 路径有变更，提醒重新「安装自启」迁移）
- `SHA256: <hash>`（与 Release 资产 digest 一致）

### 2.7 发布后

- 提示用户真机覆盖安装，并按需重新「安装 LaunchDaemon 自启」。
- 询问是否删除 `release/vX.Y.Z` 分支；不默认删除。
- 已发布的 tag / Release 不修改；发现问题发新的 patch 版本。

## 3. 发版检查清单

- [ ] 单测通过（检测引擎 + 日志流过滤）
- [ ] `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` 两套配置均已更新
- [ ] tipa 内版本号与 build 号正确
- [ ] README / 部署手册中的 tipa 文件名已更新
- [ ] 实机验证报告已追加（如有验证）
- [ ] helper entitlements 含 `storage.AppBundles`
- [ ] PR 已合并，tag 指向合并提交
- [ ] Release 资产已上传，SHA256 与本地一致
- [ ] 用户已收到真机安装与迁移提示

## 4. 回滚

- Release 发错或需要撤回：先询问用户，再 `gh release delete vX.Y.Z`（不自动删 tag）。
- 代码问题：从 `main` 拉新分支修复，发新的 patch 版本；不要移动已发布的 tag。
