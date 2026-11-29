# TiaMCP V20 本机手动构建与部署

## 原则

- Active 和 Test 的 MCP 构建、打包、部署全部由用户在 Codex 当前会话中明确指定；GitHub Actions 不参与 MCP 构建或部署。
- PR 创建、Push、Squash Merge、master 更新均不得触发 Active/Test 构建或部署。
- GitHub Actions 仅保留 PR 检查：offline-checks.yml（离线回归、死工具引用检查）和 validate.yml（交付包完整性检查）。两者只监听 pull_request，不监听 push/master。
- 不需要 GitHub Self-hosted Runner、部署专用 Actions Environment 或仓库部署变量。仓库中不得重新添加 MCP 自动部署工作流。

## 固定目录

- Git 仓库：D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP
- 并行 Worktree：D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP-Worktrees
- V20 运行包根目录：D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP-Runtime\V20
- Active：...\Active（Codex 正式 MCP）
- Test：...\Test（独立测试 MCP）
- 不可变构建版本：...\Releases\<full-commit-sha>
- 部署前备份：...\Backups\<Active|Test>\...

## 用户在 Codex 中指定部署

### Active

用户明确输入“部署 Active”后：

1. Codex 才允许执行 git fetch origin master，读取最新 origin/master。
2. 创建独立临时 detached Worktree，精确指向该 origin/master Commit；不得切换或修改当前 Codex 会话 Worktree。
3. 确认临时 Worktree 干净，然后执行：

~~~powershell
pwsh.exe -NoProfile -File .\scripts\Deploy-McpV20.ps1 -Channel Active -SourceRoot "<临时 master Worktree 完整路径>"
~~~

4. 脚本再次核验 HEAD 必须精确等于已 fetch 的 origin/master，随后执行 V20 Release 构建、离线回归、死工具引用检查、严格 Bundle 验证、打包、备份、部署、Openness 白名单核验及 MCP STDIO smoke test。
5. 验证完成后由 Codex 清理临时 Worktree；清理失败必须报告，不得强制清理其他 Worktree。

### Test

用户明确输入“部署 Test”并指定来源分支后：

1. Codex 使用该分支对应的独立功能 Worktree；不得猜测部署来源。
2. 确认分支为 feature/*、fix/* 或 chore/*，Worktree 干净，HEAD 与该分支当前提交一致。
3. 执行：

~~~powershell
pwsh.exe -NoProfile -File .\scripts\Deploy-McpV20.ps1 -Channel Test -SourceRoot "<指定分支 Worktree 完整路径>"
~~~

4. 脚本执行同样的 V20 构建、回归、Bundle 检查、打包、备份、部署、Openness 白名单核验及 MCP STDIO smoke test。

## 必须遵守的安全条件

- 未收到用户在当前 Codex 会话的明确部署指令，不构建、不打包、不部署 Active/Test。
- 不得因 PR 合并、Push、master 更新、Codex Hook、会话结束或后台任务自动部署。
- Active 只接受精确的最新 origin/master；Test 只接受用户明确指定的 feature/fix/chore 分支。
- MCP 进程正在使用目标 Active/Test EXE 时，部署脚本会停止；不得强制结束进程。用户正常关闭对应 Codex/WorkBuddy 会话后，再由用户明确要求重试部署。
- 部署前保留目标通道的上一版本；部署失败会尝试恢复原运行包并重新登记 Openness 白名单。
- 构建成功不代表 MCP 运行成功；只有 STDIO initialize 和 tools/list 均通过才算部署成功。
- Active 与 Test 使用不同固定 EXE 路径，分别登记 Siemens Openness V20 白名单。

## 手动回滚

只有用户明确要求回滚时才执行。必须指定准确的备份目录，不得自动猜测“最新备份”：

~~~powershell
pwsh.exe -NoProfile -File .\scripts\Rollback-McpV20.ps1 -Channel Test -BackupPath "<Test 的准确备份目录>"
~~~

生产回滚将 -Channel Test 改为 -Channel Active。回滚前会检查目标进程，先保存当前运行包快照，再恢复指定备份、核验 Openness 白名单并执行 MCP STDIO smoke test。

## GitHub 当前配置目标

- 保留 offline-checks.yml 和 validate.yml 的 pull_request 检查。
- 两个检查工作流不再监听 push/master，因此 PR 合并不会再次触发检查。
- 删除 MCP 自动部署工作流和仅为其服务的 self-hosted runner 标签配置。
- 不配置部署专用 Actions Variables、Environments 或 Self-hosted Runner。
