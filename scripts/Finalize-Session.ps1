[CmdletBinding()]
param(
    [switch]$Manual,
    [string]$RepoRoot,
    [string]$CommitMessage
)

$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Write-HookResult([string]$Message) {
    $payload = @{ systemMessage = $Message }
    [Console]::Out.WriteLine(($payload | ConvertTo-Json -Compress))
}

function Get-RepositoryRoot([string]$StartPath) {
    if ([string]::IsNullOrWhiteSpace($StartPath)) { $StartPath = (Get-Location).Path }
    $value = & git -C $StartPath rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($value)) { throw "Not inside a Git repository: $StartPath" }
    return (Resolve-Path -LiteralPath $value.Trim()).Path
}

function Get-StatusPaths([string]$Root) {
    $lines = @(& git -C $Root -c core.quotepath=false status --porcelain=v1 --untracked-files=all 2>$null)
    if ($LASTEXITCODE -ne 0) { throw 'git status failed' }
    $paths = [System.Collections.Generic.List[string]]::new()
    $unsupported = $false
    foreach ($line in $lines) {
        if ($line.Length -lt 4) { continue }
        $code = $line.Substring(0,2)
        $itemPath = $line.Substring(3)
        if ($code -match '[RC]' -or $itemPath.StartsWith('"') -or $itemPath.Contains(' -> ')) {
            $unsupported = $true
            continue
        }
        if (-not $paths.Contains($itemPath)) { $paths.Add($itemPath) }
    }
    return [pscustomobject]@{ Paths = @($paths); Unsupported = $unsupported }
}

function Test-EligiblePath([string]$Path) {
    $p = $Path.Replace('\','/')
    $deny = @(
        '(?i)^\.codex/environments/',
        '(?i)^InputCheck/',
        '(?i)^outputs/',
        '(?i)^runtime/',
        '(?i)^TiaMcp_Output/',
        '(?i)(^|/)(bin|obj|bin-v20|obj-v20|TestResults|node_modules|\.vs)(/|$)',
        '(?i)(^|/)\.env($|\.)',
        '(?i)(^|/)(secrets?|credentials?|private)(/|$)',
        '(?i)(password|credential|secret|token)[-_.].*\.(json|ya?ml|toml|txt|xml|config)$',
        '(?i)\.(ap20|zap20|exe|dll|pdb|log|user|suo|cache|tmp|zip|7z|rar|dmp|pfx|p12|pem|key)$'
    )
    foreach ($pattern in $deny) { if ($p -match $pattern) { return $false } }
    if ($p -eq '.codex/hooks.json') { return $true }
    if ($p -match '^(?i)(\.github|\.claude-plugin|\.codex/hooks|docs|manifest|scripts|templates|tools|workbuddy|skills|tests)/') { return $true }
    if ($p -notmatch '/') { return $true }
    return $false
}

function Invoke-Commit([string]$Root, [string[]]$Paths, [string]$Message) {
    if ($Paths.Count -eq 0) { return $false }
    & git -C $Root add -- $Paths
    if ($LASTEXITCODE -ne 0) { throw 'git add failed' }
    & git -C $Root diff --cached --check
    if ($LASTEXITCODE -ne 0) {
        & git -C $Root reset -- $Paths | Out-Null
        throw 'git diff --cached --check failed; newly selected paths were unstaged, working files were preserved'
    }
    & git -C $Root diff --cached --quiet
    if ($LASTEXITCODE -eq 0) { return $false }
    & git -C $Root commit -m $Message
    if ($LASTEXITCODE -ne 0) { throw 'git commit failed; staged changes and working files were preserved' }
    return $true
}

function Push-Checkpoint([string]$Root) {
    $url = (& git -C $Root remote get-url origin 2>$null)
    if ($LASTEXITCODE -eq 0) { $url = $url.Trim() }
    if ($LASTEXITCODE -ne 0 -or $url -notmatch '(?i)github\.com[:/]Ygg-source/TIA_Portal_Openness_MCP(\.git)?$') {
        return 'Local commit saved, but Push was skipped because origin is missing or is not the approved Ygg-source repository.'
    }
    $upstream = (& git -C $Root rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null)
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'Never'
    if ($LASTEXITCODE -eq 0) {
        $remoteName = ($upstream.Trim() -split '/',2)[0]
        if ($remoteName -ne 'origin') { return "Local commit saved, but Push was skipped because the branch tracks '$remoteName', not origin." }
        & git -C $Root push origin HEAD
    }
    else {
        & git -C $Root push -u origin HEAD
    }
    if ($LASTEXITCODE -ne 0) { return 'Local commit saved. Push failed; no force-push was attempted. Retry with a normal Push after checking the remote branch.' }
    return 'Commit and Push succeeded to origin.'
}

$baselinePath = $null
try {
    if ($Manual) {
        $rootPath = Get-RepositoryRoot $RepoRoot
        $branch = (& git -C $rootPath branch --show-current).Trim()
        if ($branch -notmatch '^(feature|fix|chore)/[a-z0-9][a-z0-9-]*$') { throw "Refusing to commit on protected or unsupported branch: '$branch'" }
        $status = Get-StatusPaths $rootPath
        if ($status.Unsupported) { throw 'Rename/copy or unusual path detected; manual finalization paused for safe review' }
        $eligible = @($status.Paths | Where-Object { Test-EligiblePath $_ })
        $ignored = @($status.Paths | Where-Object { -not (Test-EligiblePath $_) })
        if ($eligible.Count -eq 0) {
            Write-Output "No eligible project changes to commit on $branch."
            if ($ignored.Count -gt 0) { Write-Output ("Left local-only paths untouched: " + ($ignored -join '; ')) }
            exit 0
        }
        $message = if ([string]::IsNullOrWhiteSpace($CommitMessage)) { "chore: prepare $branch for PR" } else { $CommitMessage }
        $committed = Invoke-Commit $rootPath $eligible $message
        if ($committed) { Write-Output "Committed $($eligible.Count) eligible path(s) on $branch." }
        if ($ignored.Count -gt 0) { Write-Output ("Left local-only paths untouched: " + ($ignored -join '; ')) }
        exit 0
    }

    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Write-HookResult 'No hook input was received; no automatic Git action was taken.'; exit 0 }
    $hook = $raw | ConvertFrom-Json
    if ($hook.stop_hook_active -eq $true) { Write-HookResult 'Stop hook continuation detected; automatic checkpoint skipped.'; exit 0 }

    $cwd = [string]$hook.cwd
    $sessionId = [string]$hook.session_id
    $turnId = [string]$hook.turn_id
    if ([string]::IsNullOrWhiteSpace($cwd) -or [string]::IsNullOrWhiteSpace($sessionId) -or [string]::IsNullOrWhiteSpace($turnId)) {
        Write-HookResult 'Hook context is incomplete; no automatic Git action was taken.'
        exit 0
    }
    $rootPath = Get-RepositoryRoot $cwd
    $safeSession = $sessionId -replace '[^A-Za-z0-9_-]', '_'
    $safeTurn = $turnId -replace '[^A-Za-z0-9_-]', '_'
    $baselinePath = Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'TiaMCP\CodexHooks\baselines') $safeSession) ($safeTurn + '.json')
    if (-not (Test-Path -LiteralPath $baselinePath)) { Write-HookResult 'No per-turn Git baseline exists; automatic checkpoint skipped.'; exit 0 }

    $baseline = Get-Content -LiteralPath $baselinePath -Raw | ConvertFrom-Json
    if ([System.IO.Path]::GetFullPath([string]$baseline.repoRoot).TrimEnd('\') -ne [System.IO.Path]::GetFullPath($rootPath).TrimEnd('\')) {
        Write-HookResult 'Git baseline belongs to a different Worktree; automatic checkpoint skipped.'
        exit 0
    }
    $branch = (& git -C $rootPath branch --show-current).Trim()
    $head = (& git -C $rootPath rev-parse HEAD).Trim()
    if ($branch -ne [string]$baseline.branch -or $head -ne [string]$baseline.head) {
        Write-HookResult 'Branch or HEAD changed during this turn; automatic checkpoint skipped to protect existing commits.'
        exit 0
    }
    if ($branch -notmatch '^(feature|fix|chore)/[a-z0-9][a-z0-9-]*$') {
        Write-HookResult "Protected or unsupported branch '$branch'; no automatic commit or Push."
        exit 0
    }

    $current = Get-StatusPaths $rootPath
    if ($current.Unsupported -or @($baseline.statusPaths) -contains '[unsupported-path-format]') {
        Write-HookResult 'Rename/copy or unusual path detected; automatic checkpoint skipped for safe review.'
        exit 0
    }
    $baselineSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($baseline.statusPaths)) { [void]$baselineSet.Add([string]$item) }
    $overlap = @($current.Paths | Where-Object { $baselineSet.Contains($_) })
    if ($overlap.Count -gt 0) {
        Write-HookResult ("Changes overlap files already modified before this turn; nothing was staged. Review: " + ($overlap -join '; '))
        exit 0
    }
    $newPaths = @($current.Paths | Where-Object { -not $baselineSet.Contains($_) })
    $eligible = @($newPaths | Where-Object { Test-EligiblePath $_ })
    $ignored = @($newPaths | Where-Object { -not (Test-EligiblePath $_) })
    if ($eligible.Count -eq 0) {
        Write-HookResult 'No new eligible project changes; no automatic commit or Push.'
        exit 0
    }

    $message = "chore: checkpoint $branch $($safeTurn.Substring(0,[Math]::Min(8,$safeTurn.Length)))"
    $committed = Invoke-Commit $rootPath $eligible $message
    if (-not $committed) { Write-HookResult 'No staged changes remained; no empty commit was created.'; exit 0 }
    $pushResult = Push-Checkpoint $rootPath
    if ($ignored.Count -gt 0) { $pushResult += " Local-only paths left untouched: " + ($ignored -join '; ') }
    Write-HookResult $pushResult
}
catch {
    if ($Manual) { Write-Error $_; exit 1 }
    Write-HookResult ("Automatic checkpoint did not complete: " + $_.Exception.Message)
    exit 0
}
finally {
    if (-not $Manual -and $baselinePath -and (Test-Path -LiteralPath $baselinePath)) {
        Remove-Item -LiteralPath $baselinePath -Force -ErrorAction SilentlyContinue
    }
}
