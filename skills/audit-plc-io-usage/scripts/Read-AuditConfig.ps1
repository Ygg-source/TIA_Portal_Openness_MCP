[CmdletBinding(DefaultParameterSetName = 'Read')]
param(
    [Parameter(ParameterSetName = 'Read')]
    [string]$Path = (Join-Path $env:USERPROFILE '.agents/skills/audit-plc-io-usage/config/audit-config.json'),
    [Parameter(Mandatory, ParameterSetName = 'Initialize')]
    [switch]$Initialize
)

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
$Path = [IO.Path]::GetFullPath($Path)

if ($Initialize) {
    if (-not (Test-Path -LiteralPath $Path)) {
        $example = Join-Path $PSScriptRoot '../config/audit-config.example.json'
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
        [IO.File]::Copy($example, $Path)
    } elseif (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "默认配置路径不是文件。$Path"
    }
    $Path
    return
}

function InvalidField([string]$Field, [string]$Requirement) {
    throw "请修改 $Path 中的 $Field。$Requirement"
}

if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "找不到配置文件 $Path。"
}
try {
    $json = Get-Content -Raw -LiteralPath $Path
    $config = ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate
} catch {
    InvalidField '$' "读取 JSON 失败。$($_.Exception.Message)"
}

if ($config -isnot [Collections.IDictionary]) { InvalidField '$' '填写 JSON 对象。' }
foreach ($section in 'plc', 'scope', 'checks', 'report') {
    if ($config[$section] -isnot [Collections.IDictionary]) { InvalidField ('$.' + $section) '填写 JSON 对象。' }
}

if ($config.schemaVersion -isnot [long] -or $config.schemaVersion -ne 1) {
    InvalidField '$.schemaVersion' '填写整数 1。'
}
if ($config.plc.softwarePath -isnot [string]) {
    InvalidField '$.plc.softwarePath' '填写软件路径或空字符串。'
}
if ($config.scope.inputRanges -isnot [array] -or $config.scope.inputRanges.Count -eq 0) {
    InvalidField '$.scope.inputRanges' '请至少填写一段 I/O 点地址范围。'
}
$ranges = for ($index = 0; $index -lt $config.scope.inputRanges.Count; $index++) {
    $range = $config.scope.inputRanges[$index]
    if ($range -isnot [Collections.IDictionary]) {
        InvalidField ('$.scope.inputRanges[{0}]' -f $index) '填写含 start 和 end 的对象。'
    }
    foreach ($field in 'start', 'end') {
        $byteOffset = 0
        if ($range[$field] -isnot [string] -or
            $range[$field].Trim() -notmatch '^%?(?<area>[IQ])(?:(?:X)?(?<byte>[0-9]+)\s*\.\s*(?<bit>[0-7])|(?<size>[BWD])\s*(?<byte>[0-9]+))$' -or
            -not [int]::TryParse($Matches.byte, [ref]$byteOffset)) {
            InvalidField ('$.scope.inputRanges[{0}].{1}' -f $index, $field) '填写单个 I/O 地址，例如 %I4000.0、%Q4000.0 或 %QW4000。'
        }
        $position = [long]$byteOffset * 8 + [int]$Matches.bit
        $width = switch ($Matches.size) { B { 8 } W { 16 } D { 32 } default { 1 } }
        if ($field -eq 'start') {
            $firstArea = $Matches.area
            $firstPosition = $position
            $firstEnd = $position + $width - 1
        } elseif ($Matches.area -ne $firstArea) {
            InvalidField ('$.scope.inputRanges[{0}].end' -f $index) '同一段范围的起止地址必须同属 I 区或 Q 区。'
        } elseif ($position -lt $firstPosition -or ($position + $width - 1) -lt $firstEnd) {
            InvalidField ('$.scope.inputRanges[{0}].end' -f $index) '结束地址的起止位均须大于或等于起始地址所覆盖的相应位。'
        }
    }
    '{0}..{1}' -f $range.start.Trim(), $range.end.Trim()
}
$comment = $config.checks.commentExclusion
if ($comment -isnot [Collections.IDictionary]) { InvalidField '$.checks.commentExclusion' '填写 JSON 对象。' }
$skipNumbers = @()
$skipNames = @()
if ($config.scope.Contains('skipFbBlocks')) {
    if ($config.scope.skipFbBlocks -isnot [array]) {
        InvalidField '$.scope.skipFbBlocks' '填写由正整数 FB 编号或非空 FB 名称组成的数组。'
    }
    for ($index = 0; $index -lt $config.scope.skipFbBlocks.Count; $index++) {
        $selector = $config.scope.skipFbBlocks[$index]
        if ($selector -is [long] -and $selector -gt 0 -and $selector -le [int]::MaxValue) {
            $skipNumbers += [int]$selector
        } elseif ($selector -is [string] -and -not [string]::IsNullOrWhiteSpace($selector)) {
            $skipNames += $selector.Trim()
        } else {
            InvalidField ('$.scope.skipFbBlocks[{0}]' -f $index) '填写大于零的 32 位 FB 编号或非空 FB 名称。'
        }
    }
}
if ($comment.enabled -isnot [bool]) { InvalidField '$.checks.commentExclusion.enabled' '填写 true 或 false。' }
if ($comment.keywords -isnot [array] -or @($comment.keywords.Where({ $_ -isnot [string] })).Count -ne 0) {
    InvalidField '$.checks.commentExclusion.keywords' '填写字符串数组。'
}
function Read-SingleUsageRules($Checks) {
    $block = $Checks.fbReadOnly
    if ($block -isnot [Collections.IDictionary]) { InvalidField '$.checks.fbReadOnly' '填写 JSON 对象。' }
    if ($block.enabled -isnot [bool]) { InvalidField '$.checks.fbReadOnly.enabled' '填写 true 或 false。' }
    if ($block.targetBlockType -isnot [string] -or ($block.enabled -and $block.targetBlockType.Trim() -notin 'FB', 'FC', 'OB')) {
        InvalidField '$.checks.fbReadOnly.targetBlockType' '启用时填写 FB、FC 或 OB。'
    }
    if ($block.targetBlockNumber -isnot [long] -or $block.targetBlockNumber -lt [int]::MinValue -or
        $block.targetBlockNumber -gt [int]::MaxValue -or ($block.enabled -and $block.targetBlockNumber -lt 1)) {
        InvalidField '$.checks.fbReadOnly.targetBlockNumber' '填写 32 位整数，启用时须大于零。'
    }
    if ($block.targetLanguage -isnot [string] -or ($block.enabled -and [string]::IsNullOrWhiteSpace($block.targetLanguage))) {
        InvalidField '$.checks.fbReadOnly.targetLanguage' '启用时填写语言，例如 LAD。'
    }
    $pin = @{ enabled = $false; targetBlockType = ''; targetBlockNumber = $null; targetBlockName = '' }
    if ($Checks.Contains('callPinTarget')) {
        $pin = $Checks.callPinTarget
        if ($pin -isnot [Collections.IDictionary]) { InvalidField '$.checks.callPinTarget' '填写 JSON 对象。' }
        if ($pin.enabled -isnot [bool]) { InvalidField '$.checks.callPinTarget.enabled' '填写 true 或 false。' }
        if ($pin.targetBlockType -isnot [string] -or ($pin.enabled -and $pin.targetBlockType.Trim() -notin 'FB', 'FC')) {
            InvalidField '$.checks.callPinTarget.targetBlockType' '启用时填写 FB 或 FC。'
        }
        if (-not $pin.Contains('targetBlockNumber') -or
            ($null -ne $pin.targetBlockNumber -and ($pin.targetBlockNumber -isnot [long] -or
                $pin.targetBlockNumber -lt 1 -or $pin.targetBlockNumber -gt [int]::MaxValue)) -or
            ($pin.enabled -and $null -eq $pin.targetBlockNumber)) {
            InvalidField '$.checks.callPinTarget.targetBlockNumber' '填写正整数块编号，停用时可填 null。'
        }
        if ($pin.targetBlockName -isnot [string] -or ($pin.enabled -and [string]::IsNullOrWhiteSpace($pin.targetBlockName))) {
            InvalidField '$.checks.callPinTarget.targetBlockName' '启用时填写 TIA 中实际的块名称。'
        }
    }
    @{
        fbRuleEnabled = $block.enabled
        requiredBlockType = $block.targetBlockType
        requiredBlockNumber = $block.targetBlockNumber
        requiredLanguage = $block.targetLanguage
        callPinRuleEnabled = $pin.enabled
        requiredCallBlockType = $pin.targetBlockType.Trim()
        requiredCallBlockNumber = $pin.targetBlockNumber
        requiredCallBlockName = $pin.targetBlockName.Trim()
    }
}

$usageArguments = if ($config.checks.Contains('allowedUsages')) {
    $pairs = $config.checks.allowedUsages
    if ($pairs -isnot [array] -or $pairs.Count -eq 0) {
        InvalidField '$.checks.allowedUsages' '填写至少一组调用者 A 和被调用块 B。'
    }
    $validatedPairs = for ($index = 0; $index -lt $pairs.Count; $index++) {
        $pair = $pairs[$index]
        $fieldPath = '$.checks.allowedUsages[{0}]' -f $index
        if ($pair -isnot [Collections.IDictionary]) { InvalidField $fieldPath '填写一组 A/B 对象。' }
        $caller = $pair.fbReadOnly
        $callee = $pair.callPinTarget
        if ($caller -isnot [Collections.IDictionary]) { InvalidField "$fieldPath.fbReadOnly" '填写调用者 A 对象。' }
        if ($callee -isnot [Collections.IDictionary]) { InvalidField "$fieldPath.callPinTarget" '填写被调用块 B 对象。' }
        if ($caller.enabled -isnot [bool]) { InvalidField "$fieldPath.fbReadOnly.enabled" '填写 true 或 false。' }
        if ($callee.enabled -isnot [bool]) { InvalidField "$fieldPath.callPinTarget.enabled" '填写 true 或 false。' }
        if ($caller.targetBlockType -isnot [string] -or $caller.targetBlockType.Trim() -notin 'FB', 'FC', 'OB') {
            InvalidField "$fieldPath.fbReadOnly.targetBlockType" '填写 FB、FC 或 OB。'
        }
        if ($caller.targetBlockNumber -isnot [long] -or $caller.targetBlockNumber -lt 1 -or $caller.targetBlockNumber -gt [int]::MaxValue) {
            InvalidField "$fieldPath.fbReadOnly.targetBlockNumber" '填写正整数块编号。'
        }
        if ($caller.targetLanguage -isnot [string] -or [string]::IsNullOrWhiteSpace($caller.targetLanguage)) {
            InvalidField "$fieldPath.fbReadOnly.targetLanguage" '填写编程语言，例如 LAD。'
        }
        if ($callee.targetBlockType -isnot [string] -or $callee.targetBlockType.Trim() -notin 'FB', 'FC') {
            InvalidField "$fieldPath.callPinTarget.targetBlockType" '填写 FB 或 FC。'
        }
        if ($null -ne $callee.targetBlockNumber -and ($callee.targetBlockNumber -isnot [long] -or
            $callee.targetBlockNumber -lt 1 -or $callee.targetBlockNumber -gt [int]::MaxValue)) {
            InvalidField "$fieldPath.callPinTarget.targetBlockNumber" '填写正整数块编号，按名称匹配时可留空。'
        }
        if ($null -ne $callee.targetBlockName -and $callee.targetBlockName -isnot [string]) {
            InvalidField "$fieldPath.callPinTarget.targetBlockName" '填写块名称，按编号匹配时可留空。'
        }
        if ($null -eq $callee.targetBlockNumber -and [string]::IsNullOrWhiteSpace($callee.targetBlockName)) {
            InvalidField "$fieldPath.callPinTarget" '至少填写 targetBlockNumber 或 targetBlockName。'
        }
        @{
            fbReadOnly = @{
                enabled = $caller.enabled
                targetBlockType = $caller.targetBlockType.Trim().ToUpperInvariant()
                targetBlockNumber = [int]$caller.targetBlockNumber
                targetLanguage = $caller.targetLanguage.Trim().ToUpperInvariant()
            }
            callPinTarget = @{
                enabled = $callee.enabled
                targetBlockType = $callee.targetBlockType.Trim().ToUpperInvariant()
                targetBlockNumber = $callee.targetBlockNumber
                targetBlockName = ([string]$callee.targetBlockName).Trim()
            }
        }
    }
    @{ allowedUsages = @($validatedPairs) }
} else {
    Read-SingleUsageRules $config.checks
}

if ($config.checks.Contains('hmiConnectionMappings')) {
    $mappings = $config.checks.hmiConnectionMappings
    if ($mappings -isnot [Collections.IDictionary]) {
        InvalidField '$.checks.hmiConnectionMappings' '填写以 HMI 软件路径为键的 JSON 对象。'
    }
    foreach ($entry in $mappings.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace($entry.Key) -or $entry.Value -isnot [Collections.IDictionary] -or $entry.Value.Count -eq 0) {
            InvalidField '$.checks.hmiConnectionMappings' '每个 HMI 软件路径至少填写一组连接名和目标 PLC 软件路径。'
        }
        foreach ($connection in $entry.Value.GetEnumerator()) {
            if ([string]::IsNullOrWhiteSpace($connection.Key) -or $connection.Value -isnot [string] -or
                [string]::IsNullOrWhiteSpace($connection.Value)) {
                InvalidField '$.checks.hmiConnectionMappings' '连接名和目标 PLC 软件路径均须为非空字符串。'
            }
        }
    }
    if ($mappings.Count -ne 0) { $usageArguments.hmiConnectionMappings = $mappings }
}

$graphEnabled = $true
if ($config.checks.Contains('graphDirectUse')) {
    if ($config.checks.graphDirectUse -isnot [Collections.IDictionary]) {
        InvalidField '$.checks.graphDirectUse' '填写 JSON 对象。'
    }
    if ($config.checks.graphDirectUse.enabled -isnot [bool]) {
        InvalidField '$.checks.graphDirectUse.enabled' '填写 true 或 false。'
    }
    $graphEnabled = $config.checks.graphDirectUse.enabled
}
$outputDirectory = $config.report.outputDirectory
if ($outputDirectory -isnot [string] -or
    ($outputDirectory.Trim() -ne '' -and -not [IO.Path]::IsPathFullyQualified($outputDirectory.Trim()))) {
    InvalidField '$.report.outputDirectory' '填写本机的完整目录路径或空字符串。'
}
$prefix = $config.report.fileNamePrefix
if ($prefix -isnot [string] -or [string]::IsNullOrWhiteSpace($prefix) -or
    $prefix.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
    InvalidField '$.report.fileNamePrefix' '填写有效的文件名前缀，不含路径。'
}

$hashStream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($json))
try { $configHash = (Get-FileHash -InputStream $hashStream).Hash }
finally { $hashStream.Dispose() }

@{
    configPath = $Path
    configSha256 = $configHash
    toolArguments = $usageArguments + @{
        softwarePath = $config.plc.softwarePath.Trim()
        addressRanges = @($ranges)
        commentFilterEnabled = $comment.enabled
        commentKeywords = $comment.keywords
        skipFbNumbers = $skipNumbers
        skipFbNames = $skipNames
        graphTransitionRuleEnabled = $graphEnabled
    }
    report = @{
        outputDirectory = $outputDirectory.Trim()
        fileNamePrefix = $prefix.Trim()
    }
} | ConvertTo-Json -Depth 6
