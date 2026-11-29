[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$Title,
    [string]$Body
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = (Get-Location).Path }
$root = (& git -C $RepoRoot rev-parse --show-toplevel 2>$null)
if ($LASTEXITCODE -ne 0) { throw 'Current directory is not inside a Git repository.' }
$root = (Resolve-Path -LiteralPath $root.Trim()).Path
$branch = (& git -C $root branch --show-current).Trim()
if ($branch -notmatch '^(feature|fix|chore)/[a-z0-9][a-z0-9-]*$') {
    throw "PR creation is prohibited from protected or unsupported branch '$branch'."
}
$origin = (& git -C $root remote get-url origin 2>$null)
if ($LASTEXITCODE -ne 0 -or $origin -notmatch '(?i)github\.com[:/]Ygg-source/TIA_Portal_Openness_MCP(\.git)?$') {
    throw 'origin is not the approved Ygg-source/TIA_Portal_Openness_MCP repository.'
}
$ghCommand = Get-Command gh -ErrorAction SilentlyContinue
$ghExe = if ($ghCommand) { $ghCommand.Source } else { 'C:\Program Files\GitHub CLI\gh.exe' }
if (-not (Test-Path -LiteralPath $ghExe)) { throw 'GitHub CLI (gh) is required to create or update a PR.' }
$env:PATH = (Split-Path -Parent $ghExe) + ';' + $env:PATH
& $ghExe auth status
if ($LASTEXITCODE -ne 0) { throw 'GitHub CLI is not authenticated; no remote Git action was performed. Run gh auth login --hostname github.com --web.' }

$finalizer = Join-Path $root 'scripts\Finalize-Session.ps1'
if (-not (Test-Path -LiteralPath $finalizer)) { throw "Finalizer not found: $finalizer" }
& pwsh.exe -NoProfile -File $finalizer -Manual -RepoRoot $root -CommitMessage "chore: prepare $branch for PR"
if ($LASTEXITCODE -ne 0) { throw 'Manual finalization failed; PR flow stopped.' }

$dirty = @(& git -C $root -c core.quotepath=false status --porcelain=v1 --untracked-files=all)
if ($LASTEXITCODE -ne 0) { throw 'Unable to verify working tree status.' }
if ($dirty.Count -gt 0) {
    throw ("Working tree still contains local-only or unsupported changes. Resolve or preserve them before PR creation: " + ($dirty -join '; '))
}

Write-Output 'Fetching only origin; upstream will not be accessed.'
& git -C $root fetch origin --prune
if ($LASTEXITCODE -ne 0) { throw 'git fetch origin failed.' }
& git -C $root rev-parse --verify 'origin/master^{commit}' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'origin/master is unavailable after fetch.' }

Write-Output 'Merging origin/master into the current feature branch (no rebase).'
& git -C $root merge --no-edit origin/master
if ($LASTEXITCODE -ne 0) {
    throw 'Merge failed or has conflicts. The merge state was preserved; resolve it manually. No reset or force-push was attempted.'
}

$dirtyAfterMerge = @(& git -C $root status --porcelain)
if ($LASTEXITCODE -ne 0 -or $dirtyAfterMerge.Count -gt 0) { throw 'Working tree is not clean after merging origin/master.' }
$ahead = [int](& git -C $root rev-list --count 'origin/master..HEAD')
if ($LASTEXITCODE -ne 0 -or $ahead -le 0) { throw 'There are no feature commits ahead of origin/master; refusing to create an empty PR.' }

$changed = @(& git -C $root diff --name-only 'origin/master...HEAD')
if ($LASTEXITCODE -ne 0) { throw 'Unable to enumerate PR changes.' }
$needsFullValidation = @($changed | Where-Object { $_ -match '^(tools/tiaportal-mcp/|scripts/|manifest/|templates/|workbuddy/|skills/)' }).Count -gt 0
& git -C $root diff --check 'origin/master...HEAD'
if ($LASTEXITCODE -ne 0) { throw 'PR diff whitespace check failed.' }

if ($needsFullValidation) {
    $v20Project = Join-Path $root 'tools\tiaportal-mcp\src\TiaMcpServer\TiaMcpServer.V20.csproj'
    $testsProject = Join-Path $root 'tools\tiaportal-mcp\tests\TiaMcpServer.Tests\TiaMcpServer.Tests.csproj'
    Write-Output '=== V20 Release build ==='
    dotnet build $v20Project -c Release --nologo
    if ($LASTEXITCODE -ne 0) { throw 'V20 Release build failed.' }
    Write-Output '=== Offline regression tests ==='
    dotnet run --project $testsProject -c Release --nologo
    if ($LASTEXITCODE -ne 0) { throw 'Offline regression tests failed.' }
    Write-Output '=== Dead tool reference check ==='
    py -X utf8 (Join-Path $root 'scripts\Check-DeadToolReferences.py')
    if ($LASTEXITCODE -ne 0) { throw 'Dead tool reference check failed.' }
    Write-Output '=== Strict bundle validation ==='
    & pwsh.exe -NoProfile -File (Join-Path $root 'scripts\Validate-Bundle.ps1') -Strict
    if ($LASTEXITCODE -ne 0) { throw 'Strict bundle validation failed.' }
}
else {
    Write-Output 'No MCP runtime or tool registry files changed; V20 build/test suite skipped as unrelated.'
}

Write-Output 'Pushing the verified feature branch to origin.'
& git -C $root push -u origin HEAD
if ($LASTEXITCODE -ne 0) { throw 'Push failed; local commits remain. No force-push was attempted.' }

$headSha = (& git -C $root rev-parse HEAD).Trim()
$validationDescription = if ($needsFullValidation) {
    'TIA V20 build, offline tests, dead-tool-reference and strict bundle validation passed.'
} else {
    'Applicable validation passed; V20 build/test suite was skipped for documentation-only changes.'
}
Write-Output "Publishing project-validation success for $headSha"
& $ghExe api --method POST "repos/Ygg-source/TIA_Portal_Openness_MCP/statuses/$headSha" -f state=success -f context=project-validation -f description=$validationDescription
if ($LASTEXITCODE -ne 0) { throw 'Unable to publish project-validation status; branch is pushed but PR creation was stopped.' }

$existingJson = & $ghExe pr list --head $branch --state open --json number,url,baseRefName,headRefName
if ($LASTEXITCODE -ne 0) { throw 'Unable to query existing open PRs.' }
$existing = @($existingJson | ConvertFrom-Json)
$prUrl = $null
if ($existing.Count -gt 0) {
    $matching = @($existing | Where-Object { $_.baseRefName -eq 'master' -and $_.headRefName -eq $branch })
    if ($matching.Count -ne 1) { throw 'An open PR exists for this branch but its base/head identity is unexpected.' }
    $prUrl = $matching[0].url
    Write-Output "Existing PR updated by Push: $prUrl"
}
else {
    if ([string]::IsNullOrWhiteSpace($Title)) { $Title = "TiaMCP: $branch" }
    if ([string]::IsNullOrWhiteSpace($Body)) {
        $nl = [Environment]::NewLine
        $Body = '## Summary' + $nl + '- Describe the change and its operational impact.' + $nl + $nl + '## Validation' + $nl + '- V20 / offline checks are recorded in this branch validation output.' + $nl + $nl + '## Safety' + $nl + '- No PLC download or automatic PR merge is performed.'
    }
    $createOutput = & $ghExe pr create --base master --head $branch --title $Title --body $Body
    if ($LASTEXITCODE -ne 0) { throw 'PR creation failed after the branch was pushed.' }
    $prUrl = ($createOutput | Select-Object -Last 1).Trim()
    Write-Output "Created PR: $prUrl"
}
Write-Output '=== PR READY FOR MANUAL REVIEW AND MERGE ==='
Write-Output "Branch=$branch"
Write-Output "PR=$prUrl"
Write-Output 'Codex will not request a local review, enable auto-merge, or merge this PR.'
