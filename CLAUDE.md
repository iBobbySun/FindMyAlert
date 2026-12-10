# FindMyAlert 项目工作流

## 变更管理（必须遵守）

任何代码或文档改动完成后，**不要自动提交、推送、合并或发版**。收尾时先汇报：改了什么、测试结果、`git status` 状态，然后只问用户当前这一步：

1. 提交（commit）
2. 推送并创建 PR
3. 合并 PR
4. 升版本、构建 tipa、创建 GitHub Release
5. 真机安装与验证

用户确认哪一步就只执行哪一步；未确认前保持工作区原样。桌面 App 里用 `wrap_up` 的 ask/actions 提问，终端里用一句话提问。详细命令与检查清单见 [docs/RELEASE_PROCESS.md](docs/RELEASE_PROCESS.md)。

## 基本规则

- 不直接在 `main` 上提交：先建 `fix/…`、`feat/…`、`docs/…` 或 `release/vX.Y.Z` 分支。
- 提交信息用英文；结尾加 `Co-Authored-By: Claude Code <noreply@anthropic.com>`。
- 提交前跑 README 里的两条单测；发版必须构建 tipa 并记录 SHA256。
- 不擅自 push、merge、打 tag、删分支或创建 Release；不做 force-push。
- `build/` 与 `*.tipa` 被 `.gitignore` 忽略，构建产物只作为 Release 资产。
- 发版命名、tag 位置（合并提交）、Release 正文格式以 `docs/RELEASE_PROCESS.md` 为准。
