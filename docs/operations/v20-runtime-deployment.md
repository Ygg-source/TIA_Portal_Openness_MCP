# TiaMCP V20 Runtime Deployment

## Runtime layout

The Git repository and runtime packages are deliberately separate.

- Repository: D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP
- Worktrees: D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP-Worktrees
- Runtime root: D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP-Runtime\V20
- Active: ...\Active — Codex production MCP; master-only after the transition PR is merged.
- Test: ...\Test — explicitly selected feature/fix/chore branch only.
- Releases: ...\Releases\<full-commit-sha> — immutable source snapshot plus V20 build.
- Backups: ...\Backups\<Active|Test>\... — previous runtime packages.

Do not place Worktrees or runtime packages inside the Git repository.

## Deployment rules

- A push to master runs deploy-mcp-v20.yml and deploys only to Active.
- Test deployment is manual: dispatch the workflow from master, select Test, and provide one explicit feature/fix/chore branch as target_ref.
- Active manual deployment is permitted only when target_ref=master.
- Active deployment is additionally gated by the repository Actions variable TIA_MCP_ACTIVE_MASTER_DEPLOYMENT_ENABLED. Leave it unset or false until fix/audit-caller-pin-sources is merged into master. After that merge, set it to true and manually dispatch Active from master once to deploy the latest master commit; subsequent master pushes deploy automatically.
- Pull requests never deploy.
- Deployment requires a clean Worktree, TIA Portal V20 build, offline regression suite, dead-tool-reference check, strict bundle validation, Openness whitelist registration, and an MCP STDIO smoke test.
- A running MCP process at the target EXE path blocks deployment. Close the matching Codex/WorkBuddy session normally and retry. Deployment scripts never terminate an existing MCP process.
- Deployment smoke tests only call MCP initialize and tools/list; they do not open a TIA project or perform PLC operations.
- Failed deployment restores the previous package and re-registers its Openness hash. Previous packages remain in Backups.
- Transition order matters: the migration PR may merge to master before fix/audit-caller-pin-sources. Keep TIA_MCP_ACTIVE_MASTER_DEPLOYMENT_ENABLED unset/false during this period; the Active job will be skipped, preserving the current transition Active package. After the fix/audit-caller-pin-sources PR is merged, set the variable to true and manually dispatch Active from master. This is the point at which Active becomes strictly master-only.

## GitHub self-hosted runner setup

The deployment workflow requires a Windows self-hosted runner with the custom label tia-v20. No runner is installed on the current workstation yet.

1. Open repository Settings → Actions → Runners → New self-hosted runner.
2. Select Windows x64 and follow GitHub's generated download/configuration commands. The one-time registration token is short-lived; do not store it in this repository.
3. Extract the runner outside the repository, for example D:\GitHubActionsRunner\TiaMCP-V20.
4. Configure the runner with the additional label tia-v20.
5. Run the runner service under the Windows account that has TIA Portal V20 installed and permission to update the 64-bit Openness whitelist. The deployment script requires an elevated Administrator token.
6. Install and start the runner service. Confirm GitHub shows it as Online with labels self-hosted, Windows, X64, and tia-v20.

Do not register a runner on a shared or untrusted workstation. The runner has access to the fixed runtime directories and the machine's Openness whitelist.

## GitHub environments

Create these repository environments:

- tia-mcp-test
- tia-mcp-production

Configure required reviewers for both environments. The workflow pauses for approval before accessing the self-hosted runner and changing a runtime channel. Also create the repository Actions variable TIA_MCP_ACTIVE_MASTER_DEPLOYMENT_ENABLED with value false initially; change it to true only after the transition fix PR has merged.

## Manual rollback

Select an exact backup directory; do not rely on an implicit "latest" selection.

~~~powershell
pwsh.exe -NoProfile -File .\scripts\Rollback-McpV20.ps1 -Channel Test -BackupPath 'D:\...\TiaMcp-Runtime\V20\Backups\Test\<backup-folder>'
~~~

Use -Channel Active only when intentionally restoring the production MCP. The script snapshots the current runtime first, refuses to proceed while the target EXE is running, restores the selected package, updates and verifies the exact Openness whitelist entry, and performs an MCP STDIO smoke test.

## Current migration state

- Active is the approved transition build fix/audit-caller-pin-sources@396a1fe.
- Test has been independently deployed from the same transition commit.
- Both fixed EXE paths are registered in the Siemens Openness V20 whitelist and their hashes match their deployment manifests.
- The GitHub CLI is installed, but gh auth login has not yet been completed.
- The project Codex hooks are implemented and locally tested; they must be reviewed and trusted in Codex /hooks before automatic Commit/Push is considered active.
- The self-hosted runner and GitHub environments still require repository-owner setup.
- Do not archive or remove the original C: repository until the new Codex session, hook, parallel Worktree, PR, Active deployment, and rollback checks have all passed.
