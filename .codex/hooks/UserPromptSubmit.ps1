$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    $hook = $raw | ConvertFrom-Json
    $cwd = [string]$hook.cwd
    $sessionId = [string]$hook.session_id
    $turnId = [string]$hook.turn_id
    if ([string]::IsNullOrWhiteSpace($cwd) -or [string]::IsNullOrWhiteSpace($sessionId) -or [string]::IsNullOrWhiteSpace($turnId)) { exit 0 }
    if (-not (Test-Path -LiteralPath $cwd)) { exit 0 }

    $repoRoot = (& git -C $cwd rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($repoRoot)) { exit 0 }
    $repoRoot = (Resolve-Path -LiteralPath $repoRoot.Trim()).Path
    $branch = (& git -C $repoRoot branch --show-current 2>$null).Trim()
    if ($LASTEXITCODE -ne 0) { exit 0 }
    $head = (& git -C $repoRoot rev-parse HEAD 2>$null).Trim()
    if ($LASTEXITCODE -ne 0) { exit 0 }

    $statusLines = @(& git -C $repoRoot -c core.quotepath=false status --porcelain=v1 --untracked-files=all 2>$null)
    if ($LASTEXITCODE -ne 0) { exit 0 }
    $statusPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $statusLines) {
        if ($line.Length -lt 4) { continue }
        $path = $line.Substring(3)
        if ($path.StartsWith('"') -or $path.Contains(' -> ')) { $path = '[unsupported-path-format]' }
        if (-not $statusPaths.Contains($path)) { $statusPaths.Add($path) }
    }

    $safeSession = $sessionId -replace '[^A-Za-z0-9_-]', '_'
    $safeTurn = $turnId -replace '[^A-Za-z0-9_-]', '_'
    $stateDir = Join-Path $env:LOCALAPPDATA 'TiaMCP\CodexHooks\baselines'
    $sessionDir = Join-Path $stateDir $safeSession
    New-Item -ItemType Directory -Path $sessionDir -Force | Out-Null
    $baseline = [ordered]@{
        sessionId = $sessionId
        turnId = $turnId
        repoRoot = $repoRoot
        branch = $branch
        head = $head
        statusPaths = @($statusPaths)
        createdAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $path = Join-Path $sessionDir ($safeTurn + '.json')
    $baseline | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8
}
catch {
    [Console]::Error.WriteLine("TiaMCP UserPromptSubmit hook warning: $($_.Exception.Message)")
    exit 1
}
