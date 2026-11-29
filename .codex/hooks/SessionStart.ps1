$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    $hook = $raw | ConvertFrom-Json
    $cwd = [string]$hook.cwd
    if ([string]::IsNullOrWhiteSpace($cwd) -or -not (Test-Path -LiteralPath $cwd)) { exit 0 }

    $repoRoot = (& git -C $cwd rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($repoRoot)) { exit 0 }
    $repoRoot = (Resolve-Path -LiteralPath $repoRoot.Trim()).Path
    $branch = (& git -C $repoRoot branch --show-current 2>$null).Trim()
    if ($LASTEXITCODE -ne 0) { exit 0 }

    $status = @(& git -C $repoRoot -c core.quotepath=false status --porcelain=v1 --untracked-files=all 2>$null)
    if ($LASTEXITCODE -ne 0) { $status = @('status unavailable') }
    $statusPreview = if ($status.Count -eq 0) { 'clean' } else { ($status | Select-Object -First 12) -join '; ' }
    $nl = [Environment]::NewLine
    $context = "TiaMCP workspace: $repoRoot" + $nl + "Current branch: $branch" + $nl + "Working tree: $statusPreview" + $nl + "Use this Worktree's existing branch; do not switch branches or fetch/pull automatically. Only the exact user phrase '创建功能分支' authorizes creating a separate Worktree. Only '提交PR' authorizes remote PR preparation. Never auto-merge."
    $result = @{
        hookSpecificOutput = @{
            hookEventName = 'SessionStart'
            additionalContext = $context
        }
    }
    [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 6 -Compress))
}
catch {
    [Console]::Error.WriteLine("TiaMCP SessionStart hook warning: $($_.Exception.Message)")
    exit 1
}
