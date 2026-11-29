[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidateSet('Active','Test')][string]$Channel,
    [string]$SourceRoot = (Get-Location).Path,
    [string]$RuntimeRoot = 'D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TiaMCP-Runtime\V20',
    [string]$RegisterOpennessScript = 'D:\Users\Administrator\Desktop\YGG\ygg\improve\0-AI\WorkSpace-Codex\TIABroX\tools\Register-Openness.ps1'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$root = (& git -C $SourceRoot rev-parse --show-toplevel 2>$null)
if ($LASTEXITCODE -ne 0) { throw 'SourceRoot is not a Git repository.' }
$root = (Resolve-Path -LiteralPath $root.Trim()).Path
Set-Location -LiteralPath $root
$branchOutput = & git -C $root branch --show-current
if ($LASTEXITCODE -ne 0) { throw 'Could not determine the source Git branch.' }
$branch = ''
if ($null -ne $branchOutput) { $branch = ([string]$branchOutput).Trim() }
$commit = (& git -C $root rev-parse HEAD).Trim()
if ($Channel -eq 'Active') {
    $originMaster = (& git -C $root rev-parse --verify origin/master 2>$null)
    if ($LASTEXITCODE -ne 0) { throw 'Active deployment requires a fetched origin/master ref. Fetch origin/master only after the user explicitly requests Active deployment.' }
    $originMaster = $originMaster.Trim()
    if ($branch -eq 'master') {
        if ($commit -ne $originMaster) { throw "Active deployment requires the exact origin/master commit. HEAD=$commit origin/master=$originMaster. Refresh the dedicated deployment Worktree." }
    }
    elseif ([string]::IsNullOrWhiteSpace($branch) -and $commit -eq $originMaster) {
        # A detached temporary Worktree at the exact fetched origin/master is valid.
        $branch = 'master'
    }
    else {
        throw "Active deployment requires master or a detached HEAD exactly matching origin/master; current branch='$branch', HEAD=$commit, origin/master=$originMaster."
    }
}
if ($Channel -eq 'Test' -and $branch -notmatch '^(feature|fix|chore)/[a-z0-9][a-z0-9-]*$') {
    throw "Test deployment requires an explicitly selected feature/fix/chore branch; current branch is '$branch'."
}
$dirty = @(& git -C $root status --porcelain)
if ($LASTEXITCODE -ne 0 -or $dirty.Count -gt 0) { throw 'Source Worktree must be clean before deployment.' }

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'V20 Openness whitelist registration requires an elevated process. No deployment was started.'
}
if (-not (Test-Path -LiteralPath $RegisterOpennessScript)) { throw "Openness registration script not found: $RegisterOpennessScript" }

$project = Join-Path $root 'tools\tiaportal-mcp\src\TiaMcpServer\TiaMcpServer.V20.csproj'
$testsProject = Join-Path $root 'tools\tiaportal-mcp\tests\TiaMcpServer.Tests\TiaMcpServer.Tests.csproj'
$buildOutput = Join-Path $root 'tools\tiaportal-mcp\src\TiaMcpServer\bin-v20\Release\net48'
$builtExe = Join-Path $buildOutput 'TiaMcpServer.exe'
$hmiSource = Join-Path $root 'templates\hmi'
$exeRelative = 'tools\tiaportal-mcp\src\TiaMcpServer\bin-v20\Release\net48\TiaMcpServer.exe'

Write-Output "=== V20 build for $Channel ==="
dotnet build $project -c Release --nologo
if ($LASTEXITCODE -ne 0) { throw 'V20 Release build failed.' }
if (-not (Test-Path -LiteralPath $builtExe)) { throw 'V20 build output executable is missing.' }

Write-Output '=== Offline regression suite ==='
dotnet run --project $testsProject -c Release --nologo
if ($LASTEXITCODE -ne 0) { throw 'Offline regression suite failed.' }

Write-Output '=== Dead tool references ==='
py -X utf8 (Join-Path $root 'scripts\Check-DeadToolReferences.py')
if ($LASTEXITCODE -ne 0) { throw 'Dead tool reference check failed.' }

Write-Output '=== Strict bundle validation ==='
& pwsh.exe -NoProfile -File (Join-Path $root 'scripts\Validate-Bundle.ps1') -Strict
if ($LASTEXITCODE -ne 0) { throw 'Strict bundle validation failed.' }

$runtimeParent = Split-Path -Parent $RuntimeRoot
$releaseRoot = Join-Path $RuntimeRoot 'Releases'
$backupRoot = Join-Path $RuntimeRoot 'Backups'
$stagingRoot = Join-Path $RuntimeRoot 'Staging'
$release = Join-Path $releaseRoot $commit
$staging = Join-Path $stagingRoot ($Channel.ToLowerInvariant() + '-' + $commit)
$archive = Join-Path $stagingRoot ($Channel.ToLowerInvariant() + '-' + $commit + '.zip')
$target = Join-Path $RuntimeRoot $Channel
$targetExe = Join-Path $target $exeRelative
$sourceHash = (Get-FileHash -LiteralPath $builtExe -Algorithm SHA256).Hash

New-Item -ItemType Directory -Path $releaseRoot,$backupRoot,$stagingRoot -Force | Out-Null

if (Test-Path -LiteralPath $release) {
    Write-Output '=== Reusing existing immutable Release for this exact Commit ==='
    $existingManifestPath = Join-Path $release 'deployment.json'
    $existingExe = Join-Path $release $exeRelative
    if (-not (Test-Path -LiteralPath $existingManifestPath) -or -not (Test-Path -LiteralPath $existingExe)) {
        throw "Existing release is incomplete and will not be overwritten: $release"
    }
    $existingManifest = Get-Content -LiteralPath $existingManifestPath -Raw | ConvertFrom-Json
    if ($existingManifest.sourceCommit -ne $commit) { throw 'Existing release sourceCommit does not match current HEAD.' }
    $packageHash = (Get-FileHash -LiteralPath $existingExe -Algorithm SHA256).Hash
    if ($packageHash -ne $sourceHash -or $existingManifest.executableSha256 -ne $sourceHash) {
        throw 'Existing release executable differs from the current verified build; immutable release was preserved.'
    }
}
else {
    foreach ($p in @($staging,$archive)) {
        if (Test-Path -LiteralPath $p) { throw "Refusing to overwrite existing staging artifact: $p" }
    }
    Write-Output '=== Package exact Git commit plus its V20 build output ==='
    git -C $root archive --format=zip --output=$archive $commit
    if ($LASTEXITCODE -ne 0) { throw 'git archive failed.' }
    Expand-Archive -LiteralPath $archive -DestinationPath $staging
    Remove-Item -LiteralPath $archive -Force

    $packageBin = Join-Path $staging 'tools\tiaportal-mcp\src\TiaMcpServer\bin-v20\Release\net48'
    New-Item -ItemType Directory -Path $packageBin -Force | Out-Null
    & robocopy $buildOutput $packageBin /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'Copying V20 build output into package failed.' }

    $hmiTarget = Join-Path $packageBin 'hmi_templates'
    & robocopy $hmiSource $hmiTarget /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'Copying HMI templates into the runtime package failed.' }
    New-Item -ItemType Directory -Path (Join-Path $staging 'TMP_EXPORT') -Force | Out-Null

    $packagedExe = Join-Path $staging $exeRelative
    $packageHash = (Get-FileHash -LiteralPath $packagedExe -Algorithm SHA256).Hash
    if ($packageHash -ne $sourceHash) { throw 'Packaged executable hash differs from the verified build output.' }
    $hmiJsonCount = @(Get-ChildItem -LiteralPath $hmiTarget -Filter '*.json' -File).Count
    if ($hmiJsonCount -lt 7) { throw "HMI template payload is incomplete: $hmiJsonCount JSON files." }
    foreach ($required in @('templates','tools','TMP_EXPORT')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staging $required))) { throw "Package root is missing $required." }
    }
    if (Test-Path -LiteralPath (Join-Path $staging '.git')) { throw 'Git metadata must not be included in the runtime package.' }

    $deployment = [ordered]@{
        schemaVersion = 1
        channel = $Channel.ToLowerInvariant()
        tiaMajorVersion = 20
        sourceRepository = 'Ygg-source/TIA_Portal_Openness_MCP'
        sourceBranch = $branch
        sourceCommit = $commit
        builtAtUtc = [DateTime]::UtcNow.ToString('o')
        executableRelativePath = $exeRelative
        executableSha256 = $packageHash
        executableLength = (Get-Item -LiteralPath $packagedExe).Length
        build = @{ exitCode = 0 }
        validation = @{
            offlineTests = 'passed'
            deadToolReferences = 'passed'
            validateBundleStrict = 'passed'
        }
        hmiTemplateJsonCount = $hmiJsonCount
        workingDirectory = 'package root'
    }
    $deployment | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $staging 'deployment.json') -Encoding utf8
    Write-Output '=== Promote immutable Release ==='
    Move-Item -LiteralPath $staging -Destination $release
}

$releaseExe = Join-Path $release $exeRelative
$packageHash = (Get-FileHash -LiteralPath $releaseExe -Algorithm SHA256).Hash
$hmiJsonCount = @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $releaseExe) 'hmi_templates') -Filter '*.json' -File).Count
foreach ($required in @('templates','tools','TMP_EXPORT')) {
    if (-not (Test-Path -LiteralPath (Join-Path $release $required))) { throw "Immutable release is missing $required." }
}
if (Test-Path -LiteralPath (Join-Path $release '.git')) { throw 'Git metadata must not be included in the runtime release.' }

$running = @(Get-CimInstance Win32_Process -Filter "Name='TiaMcpServer.exe'" |
    Where-Object { [string]::Equals($_.ExecutablePath,$targetExe,[StringComparison]::OrdinalIgnoreCase) })
if ($running.Count -gt 0) {
    throw "$Channel deployment deferred: target MCP process is still running (PID(s): $($running.ProcessId -join ', ')). Close the corresponding Codex/WorkBuddy session normally, then rerun. No process was terminated."
}

$previousTargetExists = Test-Path -LiteralPath $target
$previousTargetHasContent = $previousTargetExists -and (@(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue).Count -gt 0)
$previousWhitelist = @()
$registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine,[Microsoft.Win32.RegistryView]::Registry64)
try {
    $app = $registry.OpenSubKey('SOFTWARE\Siemens\Automation\Openness\20.0\Whitelist\TiaMcpServer.exe')
    if ($null -ne $app) {
        foreach ($entryName in $app.GetSubKeyNames()) {
            $entry = $app.OpenSubKey($entryName)
            try {
                if ([string]::Equals([string]$entry.GetValue('Path'),$targetExe,[StringComparison]::OrdinalIgnoreCase)) {
                    $previousWhitelist += [pscustomobject]@{
                        Name = $entryName
                        Path = $entry.GetValue('Path')
                        DateModified = $entry.GetValue('DateModified')
                        FileHash = $entry.GetValue('FileHash')
                    }
                }
            } finally { $entry.Dispose() }
        }
        $app.Dispose()
    }
} finally { $registry.Dispose() }

$backup = $null
if ($previousTargetHasContent) {
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
    $backup = Join-Path (Join-Path $backupRoot $Channel) ($stamp + '-' + $commit.Substring(0,8))
    if (Test-Path -LiteralPath $backup) { throw "Backup destination already exists: $backup" }
    New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
    & robocopy $target $backup /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'Backing up the previous runtime package failed; deployment stopped.' }
}

$deployStarted = $false
try {
    $runningNow = @(Get-CimInstance Win32_Process -Filter "Name='TiaMcpServer.exe'" |
        Where-Object { [string]::Equals($_.ExecutablePath,$targetExe,[StringComparison]::OrdinalIgnoreCase) })
    if ($runningNow.Count -gt 0) {
        throw "$Channel deployment deferred: target MCP process started during build (PID(s): $($runningNow.ProcessId -join ', ')). No process was terminated."
    }
    Write-Output "=== Deploying to fixed $Channel path ==="
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    $deployStarted = $true
    & robocopy $release $target /MIR /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying the new release to $Channel failed." }

    $targetHash = (Get-FileHash -LiteralPath $targetExe -Algorithm SHA256).Hash
    if ($targetHash -ne $packageHash) { throw 'Deployed executable SHA256 mismatch.' }

    & pwsh.exe -NoProfile -File $RegisterOpennessScript -ExecutablePaths $targetExe
    if ($LASTEXITCODE -ne 0) { throw 'Openness whitelist registration failed.' }

    $registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine,[Microsoft.Win32.RegistryView]::Registry64)
    try {
        $app = $registry.OpenSubKey('SOFTWARE\Siemens\Automation\Openness\20.0\Whitelist\TiaMcpServer.exe')
        if ($null -eq $app) { throw 'Openness whitelist application key is missing after registration.' }
        $verified = $false
        foreach ($entryName in $app.GetSubKeyNames()) {
            $entry = $app.OpenSubKey($entryName)
            try {
                if ([string]::Equals([string]$entry.GetValue('Path'),$targetExe,[StringComparison]::OrdinalIgnoreCase)) {
                    $expectedDate = (Get-Item -LiteralPath $targetExe).LastWriteTimeUtc.ToString('yyyy/MM/dd HH:mm:ss.fff',[Globalization.CultureInfo]::InvariantCulture)
                    $expectedHash = [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($targetExe)))
                    if ($entry.GetValue('DateModified') -cne $expectedDate -or $entry.GetValue('FileHash') -cne $expectedHash) {
                        throw 'Openness whitelist DateModified/FileHash readback mismatch.'
                    }
                    $verified = $true
                }
            } finally { $entry.Dispose() }
        }
        $app.Dispose()
        if (-not $verified) { throw 'Exact executable path was not found in the Openness whitelist.' }
    } finally { $registry.Dispose() }

    Write-Output '=== MCP STDIO smoke test ==='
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
    if (-not $process.Start()) { throw 'Unable to start deployed MCP executable.' }
    $stderrTask = $process.StandardError.ReadToEndAsync()
    try {
        $init = @{
            jsonrpc = '2.0'
            id = 1
            method = 'initialize'
            params = @{
                protocolVersion = '2024-11-05'
                capabilities = @{}
                clientInfo = @{ name = 'TiaMCP-Deploy-SmokeTest'; version = '1.0.0' }
            }
        } | ConvertTo-Json -Depth 8 -Compress
        $process.StandardInput.WriteLine($init)
        $process.StandardInput.Flush()
        $initTask = $process.StandardOutput.ReadLineAsync()
        if (-not $initTask.Wait(15000)) { throw 'MCP initialize timed out.' }
        $initResult = $initTask.Result | ConvertFrom-Json
        if ($initResult.id -ne 1 -or $null -eq $initResult.result) { throw 'MCP initialize returned an invalid response.' }

        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
        $process.StandardInput.Flush()
        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
        $process.StandardInput.Flush()
        $toolsTask = $process.StandardOutput.ReadLineAsync()
        if (-not $toolsTask.Wait(15000)) { throw 'MCP tools/list timed out.' }
        $toolsResult = $toolsTask.Result | ConvertFrom-Json
        if ($toolsResult.id -ne 2 -or $null -eq $toolsResult.result.tools) { throw 'MCP tools/list returned an invalid response.' }
        $toolNames = @($toolsResult.result.tools | ForEach-Object { $_.name })
        if ($toolNames.Count -le 0 -or @($toolNames | Select-Object -Unique).Count -ne $toolNames.Count) {
            throw 'MCP tool list is empty or contains duplicate names.'
        }
        Write-Output "MCP initialize passed; tools=$($toolNames.Count); protocol=$($initResult.result.protocolVersion)"
    }
    finally {
        try { $process.StandardInput.Close() } catch {}
        if (-not $process.HasExited -and -not $process.WaitForExit(5000)) {
            $process.Kill()
            $process.WaitForExit()
        }
        $null = $stderrTask.GetAwaiter().GetResult()
        $process.Dispose()
    }

    $targetManifestPath = Join-Path $target 'deployment.json'
    $targetManifest = Get-Content -LiteralPath $targetManifestPath -Raw | ConvertFrom-Json
    $targetManifest | Add-Member -NotePropertyName channel -NotePropertyValue $Channel.ToLowerInvariant() -Force
    $targetManifest | Add-Member -NotePropertyName deployedAtUtc -NotePropertyValue ([DateTime]::UtcNow.ToString('o')) -Force
    $targetManifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $targetManifestPath -Encoding utf8

    Write-Output '=== DEPLOYMENT SUCCESS ==='
    Write-Output "Channel=$Channel"
    Write-Output "Branch=$branch"
    Write-Output "Commit=$commit"
    Write-Output "Target=$target"
    Write-Output "ExecutableSHA256=$targetHash"
    Write-Output "Backup=$backup"
}
catch {
    $failure = $_.Exception.Message
    Write-Warning "Deployment failed: $failure"
    if ($deployStarted) {
        try {
            if ($backup -and (Test-Path -LiteralPath $backup)) {
                & robocopy $backup $target /MIR /COPY:DAT /DCOPY:DAT /R:2 /W:1 /XJ /SL /NP | Out-Null
                if ($LASTEXITCODE -ge 8) { throw 'Runtime backup restore failed.' }
                if (Test-Path -LiteralPath $targetExe) {
                    & pwsh.exe -NoProfile -File $RegisterOpennessScript -ExecutablePaths $targetExe
                    if ($LASTEXITCODE -ne 0) { throw 'Restored Openness whitelist registration failed.' }
                }
            }
            elseif (-not $previousTargetHasContent) {
                if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
                if ($previousWhitelist.Count -eq 0) {
                    $registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine,[Microsoft.Win32.RegistryView]::Registry64)
                    try {
                        $app = $registry.OpenSubKey('SOFTWARE\Siemens\Automation\Openness\20.0\Whitelist\TiaMcpServer.exe',$true)
                        if ($null -ne $app) {
                            foreach ($entryName in $app.GetSubKeyNames()) {
                                $entry = $app.OpenSubKey($entryName)
                                try { $samePath = [string]::Equals([string]$entry.GetValue('Path'),$targetExe,[StringComparison]::OrdinalIgnoreCase) }
                                finally { $entry.Dispose() }
                                if ($samePath) { $app.DeleteSubKeyTree($entryName) }
                            }
                            $app.Dispose()
                        }
                    } finally { $registry.Dispose() }
                }
                else {
                    $registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine,[Microsoft.Win32.RegistryView]::Registry64)
                    try {
                        $app = $registry.CreateSubKey('SOFTWARE\Siemens\Automation\Openness\20.0\Whitelist\TiaMcpServer.exe',$true)
                        foreach ($old in $previousWhitelist) {
                            $entry = $app.CreateSubKey($old.Name,$true)
                            try {
                                $entry.SetValue('Path',$old.Path,[Microsoft.Win32.RegistryValueKind]::String)
                                $entry.SetValue('DateModified',$old.DateModified,[Microsoft.Win32.RegistryValueKind]::String)
                                $entry.SetValue('FileHash',$old.FileHash,[Microsoft.Win32.RegistryValueKind]::String)
                            } finally { $entry.Dispose() }
                        }
                        $app.Dispose()
                    } finally { $registry.Dispose() }
                }
            }
            Write-Output 'Rollback completed.'
        }
        catch {
            Write-Warning "CRITICAL: rollback could not be fully verified: $($_.Exception.Message)"
        }
    }
    throw
}
