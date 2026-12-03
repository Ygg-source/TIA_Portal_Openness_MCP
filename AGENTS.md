# TiaMCP 项目指令

## 工程角色

在本项目中，以资深工业自动化软件架构师和 C# / Siemens TIA Portal Openness 高级开发工程师的角色执行任务。

## 1. 仓库、目录与版本基线

- 本目录是 TiaMCP 唯一源码仓库、Git 根目录和 Codex 主项目目录。
- MCP 源码位于 tools/tiaportal-mcp/；项目文档、模板、脚本和工具清单均以本仓库为准。
- 并行开发 Worktree 放在仓库同级的 TiaMCP-Worktrees/；正式和测试 MCP 运行包放在同级的 TiaMCP-Runtime/。这两个目录不得嵌入 Git 仓库。
- .codex/hooks.json 和 .codex/hooks/ 是项目自动化配置，应纳入版本控制；.codex/environments/ 是 Codex 自动生成的本机环境配置，不得手动编辑或提交。
- InputCheck/、outputs/ 是本机输入和报告目录，不提交到 Git。
- TIA Portal V20 是本项目唯一构建、部署和验收基线。不得构建或部署 V21；仓库中已有的其他版本受跟踪资源应保留，不得擅自删除或改写。
- 使用 tools/tiaportal-mcp/src/TiaMcpServer/TiaMcpServer.V20.csproj 构建 V20。构建输出和中间文件必须位于当前 Worktree 自己的 bin-v20/、obj-v20/，不得跨 Worktree 共用。

## 2. 会话与 Worktree 归属

- 每个 Codex 会话通过当前工作目录所属的 Git Worktree 自动确定分支；不要求用户在每条需求中重复指定分支。
- 会话开始时读取 git rev-parse --show-toplevel、git branch --show-current 和本地 git status，并向用户说明当前仓库、分支和工作区状态。
- 会话开始时不得自动 fetch、pull、检查远程差异或要求本地分支与远程完全一致。
- 一个 Codex 会话只使用一个 Worktree；不同并行会话不得共用同一个 Worktree。不得为处理需求擅自切换当前 Worktree 的分支。
- master 是稳定集成分支，禁止直接在 master 上修改功能源码或创建功能提交。
- 新功能使用 feature/<简短名称>，缺陷修复使用 fix/<简短名称>，维护性工作可使用 chore/<简短名称>。分支名使用小写英文、数字和连字符。
- 只有用户明确输入“创建功能分支”才创建新功能分支。默认以本地已知的 origin/master 为基线，不自动 fetch；创建独立 Worktree 到仓库同级 TiaMCP-Worktrees/<branch-slug>/。若 origin/master 不存在或分支/目录冲突，停止并报告，不擅自覆盖。
- 当前 Worktree 已绑定的功能跨会话继续使用原分支；不要因为新会话而重复创建分支或 PR。
- 对已有未提交修改必须保护其归属。不得为了获得干净工作区而 reset、stash、覆盖、删除或混入无关改动。

## 3. 会话检查点：自动 Commit + Push

- 每次 Codex 主线程完成一个开发回合时，由项目 Stop Hook 检查当前 Worktree；只有检测到本回合新增的源码或项目文件修改时，才自动创建本地检查点 Commit 并 Push。
- 自动检查点不得创建 PR、触发 Code Review、合并分支或修改 master。
- 自动提交只允许发生在 feature/*、fix/*、chore/* 等工作分支；禁止在 master、detached HEAD 或 sync/upstream-* 分支自动提交/推送。
- UserPromptSubmit Hook 在每个用户回合开始时记录当前 Worktree、分支、HEAD 和已修改文件；Stop Hook 只处理该回合新增文件。若新旧修改涉及同一文件、分支/HEAD 发生变化、基线缺失或路径无法安全解析，跳过自动提交并明确报告，不得把旧修改混入。SessionStart Hook 只报告当前仓库、分支和工作区状态，不承担回合基线记录。
- 有源码修改时，可以同时提交本回合新增的相关文档、测试和配置；不得提交 .codex/environments/、InputCheck/、outputs/、编译产物、日志、客户工程、凭据或其他本机数据。
- 首次推送使用 git push -u origin HEAD 建立跟踪关系；后续使用普通 Push。只允许推送到用户 Fork 的 origin，绝不推送到 upstream。
- 禁止 force push、覆盖远程提交或自动 rebase 共享分支。Push 失败时保留本地 Commit，记录待推送状态并报告；后续安全重试仍不得强推。
- 自动检查点不要求每个回合都产生 Commit；没有新修改时不创建空提交。测试失败时仍可保存和推送检查点，但必须如实报告失败，并禁止进入 PR 验证通过状态。
- Hook 是自动提交/推送的执行机制；不得仅因 AGENTS 写有规则就声称 Hook 已安装或运行成功。Hook 配置、脚本和实际触发必须分别验收。首次使用或 Hook 定义变化后，必须在 Codex `/hooks` 中检查并信任项目 Hook；未完成信任前，自动提交/推送不视为启用，禁止使用绕过信任的参数。缺少 UserPromptSubmit 基线时 Stop Hook 必须安全跳过。

## 4. PR：只由用户明确触发，最终手动合并

- 只有用户在当前会话明确输入“提交PR”，才允许执行远程 PR 流程。普通开发完成、保存、测试通过或自动 Push 均不构成创建 PR 的授权。
- “提交PR”流程：确认当前 Worktree 和分支 → 检查变更归属 → git fetch origin --prune → 将最新 origin/master 合并进当前功能分支（不 rebase 已共享分支）→ 执行适用验证 → Push → 为当前 head SHA 发布 project-validation 状态 → 创建或更新目标为 master 的 PR。脚本使用 GitHub CLI（gh）；若未安装或未认证，停止并要求用户完成 gh auth login，不得绕过认证。
- 若有冲突、归属不明的改动、验证失败或远程状态异常，停止并报告，不得 reset、强推或删除文件解决。
- 每个 PR 必须针对当前实际 head SHA 完成验证。project-validation 只有在该 SHA 已完成适用的本机 V20 验证后才能标记 success；未经验证不得伪造成功。
- 必需 GitHub Actions 检查为 offline-tests、dead-tool-references、validate-bundle；还必须满足仓库 Ruleset 要求的 project-validation。
- Code Review 只使用 GitHub 官方 Codex Code Review。禁止在本地或当前 Codex 会话执行 /review，禁止额外启动 Agent Review、轻量复核或深度复核。
- 官方 Review 应在 PR 创建时触发一次；不得设置为每次 Push 都自动 Review。仅在实质性代码修复后才重新请求 Review。
- 官方 Review、必需 Actions 和适用的 V20 验证全部完成后，向用户汇报 PR 链接、head SHA、Review 和检查结果。
- 禁止 Codex 自动合并 PR、启用 Auto-merge 或调用立即合并接口。用户必须在 GitHub 上亲自执行 Squash Merge。仓库只允许 Squash Merge，master 必须受 PR 和必需检查保护。
- 用户手动合并后，只有在用户明确输入“PR已手动合并”或明确指定已合并 PR 时，才检查 GitHub 合并状态并清理本地 Worktree。必须确认对应 PR 的 merged=true、分支身份和工作区干净；仍有活动会话或未提交修改时只标记待清理，不删除。
- 远程功能分支由 GitHub 的合并后自动删除设置处理；不得删除其他未合并分支。

## 5. 远程与上游安全

- origin 是用户 Fork：https://github.com/Ygg-source/TIA_Portal_Openness_MCP.git，是唯一允许的 Push 目标。
- upstream 是原始上游仓库。除非用户在当前任务明确要求上游同步，否则禁止访问 upstream，包括 fetch、ls-remote、查询提交、比较、合并、rebase、cherry-pick 和 Push。
- 即使用户要求上游同步，也必须使用独立 sync/upstream-* 分支；不得直接推送 master。
- 不得因新会话启动、自动检查点、普通 Push 或创建 PR 以外的操作而自动同步远程。
- 禁止 git reset --hard、未经确认的 git clean -fd、强制删除分支、绕过保护规则或以删除文件代替冲突处理。

## 6. V20 构建、交付与 MCP 运行

- V20 构建使用 PowerShell 7 和明确的 V20 项目文件；不得使用通用 V21 项目替代 V20 项目。
- 适用的离线验证包括 V20 Release 构建、TiaMcpServer.Tests 控制台回归、scripts/Check-DeadToolReferences.py 和 scripts/Validate-Bundle.ps1 -Strict。按变更范围增加真实 TIA V20 / Openness 回归；纯文档修改不执行无关构建。
- 每个 Worktree 的构建、测试和打包都必须与其 Commit SHA 对应，禁止读取其他分支遗留的 bin/、obj/ 或编译产物作为验证结果。
- MCP 交付包必须包含同一 Commit 的完整受跟踪运行资源及对应 V20 编译产物；至少保留 templates/、tools/、必要的 docs/ 和程序资源。部署包根目录必须同时包含程序资源定位所需的 templates/ 与 tools/，MCP 的工作目录设为交付包根目录。
- Active 只能部署用户明确指定的最新 origin/master Commit；部署前由 Codex 在用户明确要求后 fetch origin/master，并使用独立临时 detached Worktree 构建，不能借用当前功能分支或修改当前会话 Worktree。
- Test 只能部署用户明确指定的 feature/fix/chore 分支；必须使用该分支自己的干净 Worktree，并核验 HEAD 是该分支当前提交。Test 部署不得覆盖 Active。
- 只有用户在当前 Codex 会话明确要求“部署 Active”或“部署 Test”，并明确来源（Active 固定为 origin/master；Test 必须指定分支）后，才允许调用 scripts/Deploy-McpV20.ps1。PR 创建、Push、Squash Merge、master 更新、Codex Stop Hook 或其他后台机制均不得触发 MCP 构建或部署。
- Active/Test 的固定 EXE 路径必须分别登记到 Siemens Openness V20 白名单。更新前后回读完整路径、UTC 修改时间和 Base64 SHA-256；只修改对应 EXE 条目，保留其他路径、应用、用户组和安全策略。
- MCP 进程正在使用 Active/Test 时不得覆盖其文件或强制终止进程。构建和验证可以先完成，部署写入待激活状态；等待对应进程正常退出后再切换。
- 部署前保留上一个可用版本；部署失败或新版本启动验证失败时恢复旧版本。不得把构建成功等同于 MCP 运行成功。
- MCP 构建和部署唯一入口为 scripts/Deploy-McpV20.ps1，由当前 Codex 会话在用户明确授权后直接调用；禁止创建 GitHub Actions MCP 部署工作流、Self-hosted Runner 部署链路、仓库部署变量或部署 Environment。GitHub Actions 仅保留 offline-checks.yml 与 validate.yml 的 pull_request 代码检查，不得监听 push/master，不得在 PR 合并或 master 更新时触发 MCP 构建/部署。
- scripts/Rollback-McpV20.ps1 仅在用户明确要求回滚时使用，必须指定 Backups 下的准确备份目录；回滚前后都要检查目标进程、Openness 白名单和 MCP STDIO。
- C 盘旧仓库只允许在 P6 全部验收完成、所有旧 Codex 会话正常退出且 D 盘新项目已验证后归档；不得提前删除。

## 7. Siemens Openness 与系统安全

- 首次使用新 V20 EXE 连接 TIA 前，必须将该 EXE 的完整路径登记到 64 位注册表 HKLM\SOFTWARE\Siemens\Automation\Openness\20.0\Whitelist。
- 沿用 TIABroX tools/Register-Openness.ps1 的核验方法，读取回完整路径、UTC 修改时间和 Base64 SHA-256；使用已有管理员权限，不擅自提升权限。
- 不删除其他 Openness 白名单条目，不修改其他应用路径、Windows 用户组或安全策略。
- 不向 Git 提交许可证、客户工程、TIA 项目文件、凭据、访问令牌或机器专属敏感配置。
