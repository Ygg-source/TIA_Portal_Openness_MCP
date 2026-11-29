[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidateSet('Active','Test')][string]$Channel,
    [Parameter(Mandatory=$true)][string]$BackupPath,
    [string]$RuntimeRoot = 'D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP-Runtime\V20',
    [string]$RegisterOpennessScript = 'D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TIABroX\tools\Register-Openness.ps1'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$target = Join-Path $RuntimeRoot $Channel
$targetExeRelative = 'tools\tiaportal-mcp\src\TiaMcpServer\bin-v20\Release\net48\TiaMcpServer.exe'
$targetExe = Join-Path $target $targetExeRelative
$backupBase = Join-Path $RuntimeRoot 'Backups'
$allowedBackupRoots = @(
    (Join-Path $backupBase $Channel),
    (Join-Path (Join-Path $backupBase 'RollbackSnapshots') $Channel)
) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { (Resolve-Path -LiteralPath $_).Path }
$backup = (Resolve-Path -LiteralPath $BackupPath).Path
if (-not (@($allowedBackupRoots | Where-Object { $backup.StartsWith($_ + '\',[StringComparison]::OrdinalIgnoreCase) }).Count -gt 0)) {
    throw "BackupPath must be inside the $Channel backup directory or its RollbackSnapshots folder."
}
$manifestPath = Join-Path $backup 'deployment.json'
$backupExe = Join-Path $backup $targetExeRelative
if (-not (Test-Path -LiteralPath $manifestPath) -or -not (Test-Path -LiteralPath $backupExe)) {
    throw 'Selected backup is incomplete; rollback was not started.'
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$allowedManifestChannels = if ($Channel -eq 'Active') { @('active','transition') } else { @('test') }
if ($manifest.channel -notin $allowedManifestChannels) { throw 'Selected backup manifest channel does not match the requested rollback channel.' }
$backupHash = (Get-FileHash -LiteralPath $backupExe -Algorithm SHA256).Hash
if ($backupHash -ne $manifest.executableSha256) { throw 'Selected backup executable does not match its deployment manifest.' }

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Rollback requires an elevated process for Openness whitelist registration.' }
if (-not (Test-Path -LiteralPath $RegisterOpennessScript)) { throw "Openness registration script missing: $RegisterOpennessScript" }
if (-not (Test-Path -LiteralPath $targetExe)) { throw "Current $Channel executable is missing; use deployment recovery instead of rollback." }

function Assert-TargetNotRunning {
    $running = @(Get-CimInstance Win32_Process -Filter "Name='TiaMcpServer.exe'" |
        Where-Object { [string]::Equals($_.ExecutablePath,$targetExe,[StringComparison]::OrdinalIgnoreCase) })
    if ($running.Count -gt 0) {
        throw "$Channel MCP is still running (PID(s): $($running.ProcessId -join ', ')). Close its Codex/WorkBuddy session normally. No process was terminated."
    }
}

function Register-Target {
    & pwsh.exe -NoProfile -File $RegisterOpennessScript -ExecutablePaths $targetExe
    if ($LASTEXITCODE -ne 0) { throw 'Openness whitelist registration failed.' }
    $expectedDate = (Get-Item -LiteralPath $targetExe).LastWriteTimeUtc.ToString('yyyy/MM/dd HH:mm:ss.fff',[Globalization.CultureInfo]::InvariantCulture)
    $expectedHash = [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($targetExe)))
    $rootKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine,[Microsoft.Win32.RegistryView]::Registry64)
    try {
        $app = $rootKey.OpenSubKey('SOFTWARE\Siemens\Automation\Openness\20.0\Whitelist\TiaMcpServer.exe')
        if ($null -eq $app) { throw 'Openness whitelist key missing after registration.' }
        $found = $false
        foreach ($name in $app.GetSubKeyNames()) {
            $entry = $app.OpenSubKey($name)
            try {
                if ([string]::Equals([string]$entry.GetValue('Path'),$targetExe,[StringComparison]::OrdinalIgnoreCase)) {
                    if ($entry.GetValue('DateModified') -cne $expectedDate -or $entry.GetValue('FileHash') -cne $expectedHash) {
                        throw 'Openness whitelist readback mismatch.'
                    }
                    $found = $true
                }
            } finally { $entry.Dispose() }
        }
        $app.Dispose()
        if (-not $found) { throw 'Exact executable path not found in Openness whitelist.' }
    } finally { $rootKey.Dispose() }
}

function Test-TargetMcp {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $targetExe
    $psi.Arguments = '--tia-major-version 20'
    $psi.WorkingDirectory = $target
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.Environment['TIA_MCP_PROFILE'] = 'lite'
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi
    if (-not $process.Start()) { throw 'Unable to start rollback MCP smoke test.' }
    $stderrTask = $process.StandardError.ReadToEndAsync()
    try {
        $init = @{
            jsonrpc = '2.0'
            id = 1
            method = 'initialize'
            params = @{ protocolVersion='2024-11-05'; capabilities=@{}; clientInfo=@{name='TiaMCP-Rollback-SmokeTest';version='1.0.0'} }
        } | ConvertTo-Json -Depth 8 -Compress
        $process.StandardInput.WriteLine($init)
        $process.StandardInput.Flush()
        $initTask = $process.StandardOutput.ReadLineAsync()
        if (-not $initTask.Wait(15000)) { throw 'Rollback MCP initialize timed out.' }
        $initResult = $initTask.Result | ConvertFrom-Json
        if ($initResult.id -ne 1 -or $null -eq $initResult.result) { throw 'Rollback MCP initialize response invalid.' }
        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
        $process.StandardInput.Flush()
        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
        $process.StandardInput.Flush()
        $toolsTask = $process.StandardOutput.ReadLineAsync()
        if (-not $toolsTask.Wait(15000)) { throw 'Rollback MCP tools/list timed out.' }
        $tools = $toolsTask.Result | ConvertFrom-Json
        if ($tools.id -ne 2 -or @($tools.result.tools).Count -eq 0) { throw 'Rollback MCP tools/list response invalid.' }
    }
    finally {
        try { $process.StandardInput.Close() } catch {}
        if (-not $process.HasExited -and -not $process.WaitForExit(5000)) { $process.Kill(); $process.WaitForExit() }
        $null = $stderrTask.GetAwaiter().GetResult()
        $process.Dispose()
    }
}

Assert-TargetNotRunning
$stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
$snapshotRoot = Join-Path (Join-Path (Join-Path $RuntimeRoot 'Backups') 'RollbackSnapshots') $Channel
$snapshot = Join-Path $snapshotRoot ($stamp + '-before-rollback')
New-Item -ItemType Directory -Path $snapshotRoot -Force | Out-Null
if (Test-Path -LiteralPath $snapshot) { throw "Rollback snapshot already exists: $snapshot" }
& robocopy $target $snapshot /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw 'Could not snapshot the current runtime; rollback stopped.' }

try {
    Assert-TargetNotRunning
    & robocopy $backup $target /MIR /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'Copying the selected backup failed.' }
    $restoredHash = (Get-FileHash -LiteralPath $targetExe -Algorithm SHA256).Hash
    if ($restoredHash -ne $backupHash) { throw 'Restored executable SHA256 mismatch.' }
    Register-Target
    Test-TargetMcp
    Write-Output '=== ROLLBACK SUCCESS ==='
    Write-Output "Channel=$Channel"
    Write-Output "RestoredCommit=$($manifest.sourceCommit)"
    Write-Output "RestoredBranch=$($manifest.sourceBranch)"
    Write-Output "ExecutableSHA256=$restoredHash"
    Write-Output "SnapshotOfPreviousRuntime=$snapshot"
}
catch {
    Write-Warning "Rollback failed: $($_.Exception.Message)"
    try {
        & robocopy $snapshot $target /MIR /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw 'Unable to restore the pre-rollback runtime snapshot.' }
        Register-Target
        Write-Warning 'Pre-rollback runtime snapshot restored.'
    }
    catch {
        Write-Warning "CRITICAL: pre-rollback runtime restore could not be verified: $($_.Exception.Message)"
    }
    throw
}
