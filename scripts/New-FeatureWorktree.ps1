[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Name,
    [ValidateSet('feature','fix','chore')][string]$Kind = 'feature',
    [string]$BaseRef = 'origin/master'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$currentRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$top = (& git -C $currentRoot rev-parse --show-toplevel 2>$null)
if ($LASTEXITCODE -ne 0 -or [System.IO.Path]::GetFullPath($top.Trim()).TrimEnd('\') -ne [System.IO.Path]::GetFullPath($currentRoot).TrimEnd('\')) {
    throw 'Script is not running inside a TiaMCP Git Worktree.'
}
$commonDir = (& git -C $currentRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($commonDir)) { throw 'Unable to resolve the common Git directory.' }
$repoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $commonDir.Trim())).Path
$branch = "$Kind/$Name"
$parent = Split-Path -Parent $repoRoot
$worktreesRoot = Join-Path $parent 'TiaMCP-Worktrees'
$target = Join-Path $worktreesRoot $Name
$base = (& git -C $repoRoot rev-parse --verify "$BaseRef^{commit}" 2>$null)
if ($LASTEXITCODE -ne 0) { throw "Base ref '$BaseRef' is unavailable locally. No automatic fetch was performed." }

& git -C $repoRoot show-ref --verify --quiet "refs/heads/$branch"
if ($LASTEXITCODE -eq 0) { throw "Local branch already exists: $branch" }
& git -C $repoRoot show-ref --verify --quiet "refs/remotes/origin/$branch"
if ($LASTEXITCODE -eq 0) { throw "Remote branch already exists: origin/$branch" }
if (Test-Path -LiteralPath $target) { throw "Worktree destination already exists: $target" }

New-Item -ItemType Directory -Path $worktreesRoot -Force | Out-Null
Write-Output "Creating $branch from $BaseRef ($($base.Trim()))"
Write-Output "Worktree path: $target"
& git -C $repoRoot worktree add -b $branch $target $BaseRef
if ($LASTEXITCODE -ne 0) { throw 'git worktree add failed' }

$actualBranch = (& git -C $target branch --show-current).Trim()
$actualHead = (& git -C $target rev-parse HEAD).Trim()
$status = @(& git -C $target status --porcelain)
if ($LASTEXITCODE -ne 0 -or $actualBranch -ne $branch -or $status.Count -ne 0) {
    throw 'New Worktree verification failed; the created directory and branch were left intact for inspection.'
}
Write-Output '=== FEATURE WORKTREE CREATED ==='
Write-Output "Branch=$actualBranch"
Write-Output "HEAD=$actualHead"
Write-Output "Path=$target"
Write-Output 'No fetch, push, PR, merge or branch switch was performed in the main Worktree.'
