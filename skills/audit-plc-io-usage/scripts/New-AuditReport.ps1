param(
    [Parameter(Mandatory)][string]$ResultPath,
    [Parameter(Mandatory)][string]$ConfigPath,
    [string]$ExpectedConfigSha256,
    [string]$BlockInventoryPath
)

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
$config = & (Join-Path $PSScriptRoot 'Read-AuditConfig.ps1') -Path $ConfigPath | ConvertFrom-Json
if ($ExpectedConfigSha256 -and $config.configSha256 -ne $ExpectedConfigSha256) {
    throw "审计后配置内容发生变化，请用同一份配置重新检查。$ConfigPath"
}
$result = Get-Content -Raw -LiteralPath $ResultPath | ConvertFrom-Json -AsHashtable -NoEnumerate
if ($result.meta.truncated -or $result.meta.exportId -or $result.meta.success -eq $false -or $result.ok -eq $false) {
    throw '未取得完整的 PLC 检查响应，无法输出报告。'
}
$data = if ($null -ne $result.data) { $result.data } else { $result }

$countLabels = [ordered]@{
    checkedInputCount = '检测 I/O 点总数'
    passCount = '合格'
    failCount = '不合格'
    unconfirmedCount = '无法确认'
    notEvaluatedCount = '未评价'
    excludedCount = '注释排除'
    unusedCount = 'PLC 程序未使用'
}
foreach ($key in $countLabels.Keys) {
    if ($data[$key] -isnot [long] -or $data[$key] -lt 0) { throw "PLC 检查响应缺少有效统计。$key" }
}
$countByStatus = [ordered]@{ PASS = 'passCount'; FAIL = 'failCount'; INCOMPLETE = 'unconfirmedCount'; NOT_EVALUATED = 'notEvaluatedCount' }
if ($data.checkedInputCount -ne ($data.passCount + $data.failCount + $data.unconfirmedCount + $data.notEvaluatedCount)) {
    throw '检测总数与综合结果统计不一致。'
}
if ($data.complete -isnot [bool] -or $data.addressRanges -isnot [array] -or
    $data.addressRanges.Count -eq 0 -or $data.points -isnot [array] -or
    $data.configuration.fbRuleEnabled -isnot [bool] -or
    $data.configuration.callPinRuleEnabled -isnot [bool] -or
    $data.configuration.graphTransitionRuleEnabled -isnot [bool]) {
    throw 'PLC 检查响应缺少完整结果。'
}

function Html([string]$Value) {
    [Net.WebUtility]::HtmlEncode($Value)
}

$statusLabels = @{
    PASS = @('合格', 'green')
    FAIL = @('不合格', 'red')
    INCOMPLETE = @('无法确认', 'yellow')
    NOT_EVALUATED = @('未评价', 'gray')
    DISABLED = @('未启用', 'gray')
    UNUSED = @('PLC 程序未使用', 'gray')
}
function StatusBadge([string]$Status, [bool]$Enabled = $true) {
    if (-not $Enabled) { $Status = 'DISABLED' }
    $label, $color = $statusLabels[$Status]
    if (-not $label) { throw 'PLC 检查响应含无法识别的结果。' }
    '<span class="{0}">{1}</span>' -f $color, (Html $label)
}

$summary = switch -CaseSensitive ($data.overallStatus) {
    'PASS'          { '已检查的 I/O 点均合格。' }
    'FAIL'          { '发现不合格的 I/O 点。' }
    'INCOMPLETE'    { '本次覆盖不完整，无法确认整体结果。' }
    'UNUSED'        { '检查范围内没有确认的普通 PLC 程序用法。' }
    'NOT_EVALUATED' { '程序检查规则均未启用。' }
    default         { throw 'PLC 检查响应的总体结果无法识别。' }
}
if (-not $data.complete -and $data.overallStatus -cne 'INCOMPLETE') {
    $summary += ' 本次覆盖不完整，部分用法无法确认。'
}

function Format-CoverageBlock($Block) {
    $identity = if ($Block.blockType -cin 'FB', 'FC', 'OB' -and $Block.blockNumber -is [long]) {
        '{0}{1}' -f $Block.blockType, $Block.blockNumber
    } else { '程序块' }
    if ($Block.blockName) { return "$identity $($Block.blockName)" }
    $identity
}

$coverageHtml = if (($data.plcProgramComplete ?? $data.complete) -eq $false) {
    $details = [ordered]@{
        '程序块导出失败' = [Collections.Generic.List[string]]::new()
        '程序块读取或解析失败' = [Collections.Generic.List[string]]::new()
        '程序块读取状态无法确认' = [Collections.Generic.List[string]]::new()
    }
    foreach ($block in $data.coverage.unreadableBlocks) {
        $identity = Format-CoverageBlock $block
        $exportFailed = $block.failureStage -ceq 'export' -or (
            -not $block.failureStage -and ($block.reasonCode -ceq 'inconsistent' -or
                $block.reason -match '\bmethod\s+[''"]Export[''"]|调用.*?方法\s*[''"]?Export')
        )
        if ($exportFailed) {
            $reason = if ($block.reasonCode -ceq 'inconsistent') {
                '因工程一致性问题被 TIA 拒绝导出。'
            } else { '无法导出。' }
            $location = if ($block.blockPath) { "程序文件夹路径 $($block.blockPath)。" } else { '程序文件夹路径未返回。' }
            $details['程序块导出失败'].Add(('{0} {1}{2}该块的库关联可能存在问题，请先修复库关联。' -f $identity, $reason, $location))
        } elseif ($block.failureStage -ceq 'scan') {
            $details['程序块读取或解析失败'].Add("$identity 的导出文件无法读取或处理。")
        } else {
            $details['程序块读取状态无法确认'].Add("$identity 无法导出或读取。")
        }
    }
    foreach ($block in $data.coverage.incompleteBlocks) {
        $reason = if ($block.language -ceq 'GRAPH') { '的 GRAPH 程序解析不完整。' } else { '的程序解析不完整。' }
        $details['程序块读取或解析失败'].Add(('{0} {1}' -f (Format-CoverageBlock $block), $reason))
    }
    $sections = foreach ($entry in $details.GetEnumerator()) {
        if ($entry.Value.Count -eq 0) { continue }
        $items = ($entry.Value | Select-Object -Unique | ForEach-Object { '<li>{0}</li>' -f (Html $_) }) -join ''
        '<h3>{0}</h3><ul>{1}</ul>' -f (Html $entry.Key), $items
    }
    if ($sections) { '<h2>覆盖缺口</h2>' + ($sections -join [Environment]::NewLine) }
}

$hmiLabels = @{
    FOUND = '已发现绑定'
    NOT_FOUND = '未发现绑定'
    INCOMPLETE = '扫描不完整，无法确认'
    NO_SUPPORTED_HMI = '没有受支持的 HMI 软件对象'
}
$hmiHtml = if ($data.hmiScan) {
    $scan = $data.hmiScan
    $hmiStats = '软件 {0}，成功 {1}，失败 {2}，读取变量 {3}，已解析 I/O 绑定 {4}，无法解析 {5}，范围内匹配 {6}。' -f
        $scan.softwareCount, $scan.successfulSoftwareCount, $scan.failedSoftwareCount, $scan.variableCount,
        $scan.resolvedBindingCount, $scan.unresolvedBindingCount, $scan.matchedBindingCount
    if ($null -ne $scan.tagTableCount) {
        $hmiStats += ' 变量表 {0}，SimaticML 回退 {1} 张。' -f $scan.tagTableCount, $scan.xmlFallbackTableCount
    }
    $issues = foreach ($issue in $scan.issues) {
        '<li>{0} · {1} · {2}</li>' -f (Html $issue.source), (Html $issue.code), (Html $issue.reason)
    }
    '<h2>HMI 绑定扫描</h2><p>{0}。{1}</p><p>显示工程配置中的 HMI 变量绑定。画面和运行时用法未检查。GRAPH 按 PLC 程序证据独立判断。</p>' -f
        (Html $hmiLabels[$scan.status]), (Html $hmiStats)
    if ($issues) { '<ul>' + ($issues -join '') + '</ul>' }
}
$hmiHeader = if ($data.hmiScan) { '<th scope="col">HMI 变量绑定</th>' } else { '' }

# 仅展示已确认属于普通程序的调用目标。清单用于显示过滤，审计结论始终来自 MCP。
$displayableCallees = @{}
function Read-CalleeInventory($Group) {
    foreach ($block in $Group.blocks) {
        if ($block.typeName -cnotin 'FB', 'FC') { continue }
        $number = ($block.attributes | Where-Object name -CEQ 'Number' | Select-Object -First 1).value
        $key = '{0}|{1}|{2}' -f $block.typeName, $number, $block.name
        $allowed = $block.isKnowHowProtected -is [bool] -and -not $block.isKnowHowProtected -and
            $block.programmingLanguage -cnotmatch '^(ProDiag(?:_OB)?$|F_)'
        if ($displayableCallees.ContainsKey($key)) { $allowed = $allowed -and $displayableCallees[$key] }
        $displayableCallees[$key] = $allowed
    }
    foreach ($child in $Group.groups) { Read-CalleeInventory $child }
}
if ($BlockInventoryPath) {
    $inventory = Get-Content -Raw -LiteralPath $BlockInventoryPath | ConvertFrom-Json -AsHashtable -NoEnumerate
    if ($inventory.meta.truncated -or $inventory.meta.exportId -or -not $inventory.root) {
        throw 'PLC 程序块清单响应不完整。'
    }
    Read-CalleeInventory $inventory.root
}

$graphLabels = @{
    Transition = '转换条件'
    PermanentPreInstructions = '前固定指令'
    PermanentPostInstructions = '后固定指令'
}
$pinLabels = @{ Input = '输入'; InOut = '输入输出'; Output = '输出'; Return = '返回值' }

function Get-LegacySymbolSite($Reference, [string]$PointName) {
    if ($Reference.Contains('callerOrigin') -or $Reference.absolute -ne $false -or
        -not $Reference.confirmedUsage -or -not $Reference.accessComplete -or
        -not $Reference.blockPath -or $Reference.network -isnot [long] -or $Reference.language -ceq 'GRAPH' -or
        -not $PointName -or $PointName -match '[."\[\]]') { return }
    if ($Reference.origin -ceq 'simaticML') {
        if ($Reference.symbol -ine $PointName) { return }
    } elseif ($Reference.origin -ceq 'crossReference') {
        if ($Reference.symbol -and $Reference.symbol -ine $PointName -and $Reference.symbol -ine ('"{0}"' -f $PointName)) { return }
    } else { return }
    $access = switch -CaseSensitive ($Reference.access) {
        { $_ -cin 'Read', 'ReadAndSymbol' } { 'Read' }
        { $_ -cin 'Write', 'WriteAndSymbol' } { 'Write' }
        { $_ -cin 'RW', 'ReadWriteAndSymbol' } { 'RW' }
    }
    if ($access) { '{0}|{1}|{2}|{3}' -f $Reference.blockPath, $Reference.network, $Reference.language, $access }
}

$violationLabels = @{
    WRONG_CALLER = '调用者块类型、编号或语言与要求不符。'
    NOT_READ_ONLY = '发现写入用法。'
    OUTPUT_OR_RETURN = '连接到了输出或返回值引脚。'
    INPUT_OR_RETURN = '连接到了输入或返回值引脚。'
    WRONG_CALLED_BLOCK = '连接到了非指定 FB/FC。'
    WRONG_CALL_PAIR = '调用者 A 和被调用块 B 未命中同一组允许组合。'
    MISSING_PAIRED_CALL_PIN = '该用法未连接允许组合的 FB/FC 引脚。'
    MISSING_TARGET_INPUT = '未连接指定 FB/FC 的输入或输入输出引脚。'
    MISSING_TARGET_OUTPUT = '未连接指定 FB/FC 的输出或输入输出引脚。'
    MISSING_INPUT_COMMENT = 'I/O 点缺少注释。'
    DIRECT_GRAPH_INPUT = '在 GRAPH 转换条件或固定指令中直接使用了 I/O 点。'
}
$callerFieldLabels = @{ blockType = '块类型'; blockNumber = '块编号'; language = '编程语言' }
function Get-ViolationReasons($Violations) {
    foreach ($violation in $Violations) {
        $code = [string]$violation.code
        $field = $callerFieldLabels[[string]$violation.field]
        $region = $graphLabels[[string]$violation.graphRegion]
        if ($code -ceq 'WRONG_CALLER' -and $field) {
            "调用者${field}不符（要求 $($violation.expected)，实际 $($violation.actual)）。"
        } elseif ($code -ceq 'DIRECT_GRAPH_INPUT' -and $region) {
            "在 GRAPH ${region}中直接使用了 I/O 点。"
        } elseif ($data.configuration.allowedUsages -and $code -cin 'MISSING_TARGET_INPUT', 'MISSING_TARGET_OUTPUT') {
            '此 I/O 点未连接允许组合的 FB/FC 引脚。'
        } elseif ($violationLabels.ContainsKey($code)) {
            $violationLabels[$code]
        }
    }
}

function Get-AssessmentCells($Assessment, $Reference, $ShownReasons, [bool]$IsOutput) {
    $reasons = @(Get-ViolationReasons $Assessment.violations)
    $ShownReasons.UnionWith([string[]]$reasons)
    $detail = @(
        $reasons
        if ($Assessment.complete -eq $false) { '此行部分用法无法确认。' }
        if ($Reference -and $Reference.network -isnot [long]) {
            if ($Reference.language -ceq 'GRAPH' -and $Reference.origin -ceq 'crossReference') {
                'TIA 交叉引用未提供程序段号，且无法与已解析的 GRAPH 位置对应。'
            } else { '未取得该用法的程序段号。' }
        }
    ) | Select-Object -Unique
    $callerBadge = if ($IsOutput) { '<span class="gray">不适用</span>' } else {
        StatusBadge ($Assessment.callerRuleStatus ?? 'NOT_EVALUATED') $data.configuration.fbRuleEnabled
    }
    $pinBadge = if ($IsOutput) { '<span class="gray">不适用</span>' } else {
        StatusBadge ($Assessment.callPinRuleStatus ?? 'NOT_EVALUATED') $data.configuration.callPinRuleEnabled
    }
    '<td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td>' -f
        $callerBadge, $pinBadge,
        (StatusBadge ($Assessment.graphDirectUseStatus ?? 'NOT_EVALUATED') $data.configuration.graphTransitionRuleEnabled),
        (StatusBadge ($Assessment.status ?? 'NOT_EVALUATED')), (Html ($detail -join [Environment]::NewLine))
}

$stats = foreach ($key in $countLabels.Keys) {
    '<div class="stat"><dt>{0}</dt><dd>{1}</dd></div>' -f (Html $countLabels[$key]), (Html $data[$key])
}

# 行结果和 I/O 点综合结果均取自 MCP。报告只渲染已知原因字段。
$rows = [Text.StringBuilder]::new()
$seen = @{}
foreach ($point in $data.points) {
    if ($point.status -cin 'EXCLUDED', 'UNUSED') {
        if ($point.hmiBindings.Count -eq 0) { continue }
    } else {
        if ($point.status -cnotin $countByStatus.Keys) { throw 'PLC 检查响应含无法识别的单点结果。' }
        $seen[$point.status]++
    }
    $isOutput = $point.address -match '^\s*%?Q'
    $comment = if ($point.commentStatus -ceq 'INCOMPLETE' -or
        ($point.comment -is [Collections.IDictionary] -and $point.comment.Contains('_error'))) {
        '无法确认'
    } elseif ($point.violations.code -ccontains 'MISSING_INPUT_COMMENT') {
        '无注释'
    } elseif ($point.comment -is [Collections.IDictionary]) {
        $texts = @(
            foreach ($entry in $point.comment.GetEnumerator()) {
                if ($entry.Value -is [string] -and $entry.Value.Trim()) { $entry.Value }
            }
        ) | Select-Object -Unique
        $texts -join [Environment]::NewLine
    }
    $table = '—'
    if (($point.status -ceq 'FAIL' -or $point.hmiBindings.Count -gt 0) -and $point.Contains('table')) {
        if ($null -eq $point.table) { $table = '无变量表归属' }
        elseif ($point.table) { $table = $point.table }
    }
    $shownReasons = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $legacySites = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($ref in $point.references) {
        if ($ref.origin -cne 'simaticML') { continue }
        $site = Get-LegacySymbolSite $ref $point.name
        if ($site) { [void]$legacySites.Add($site) }
    }
    $uses = @(
        foreach ($ref in $point.references) {
            if ($ref.origin -cnotin 'crossReference', 'simaticML' -or
                $ref.blockType -cnotin 'FB', 'FC', 'OB' -or $ref.blockNumber -isnot [long] -or -not $ref.blockName) { continue }
            if ($ref.origin -ceq 'crossReference' -and $legacySites.Count -gt 0 -and
                $legacySites.Contains((Get-LegacySymbolSite $ref $point.name))) { continue }
            $caller = '{0}{1} {2}' -f $ref.blockType, $ref.blockNumber, $ref.blockName
            $location = if ($ref.network -is [long]) { "程序段 $($ref.network)" } else { '程序段位置未读取' }
            if ([string]$ref.location -cmatch '^NW[0-9]+/STL([0-9]+)(?:/|$)') {
                $location += " · 语句表第 $($Matches[1]) 条"
            }
            $region = $graphLabels[[string]$ref.graphRegion]
            if ($region) { $location += " · $region" }
            if ($ref.graphRegion -ceq 'Transition') {
                if ($ref.transitionNumber -is [long]) { $location += " $($ref.transitionNumber)" }
                if ($ref.transitionName) { $location += " $($ref.transitionName)" }
            } elseif ($region -and $ref.graphOperationNumber -is [long]) {
                $location += " $($ref.graphOperationNumber)"
            }
            $baseCells = '<td>{0}</td><td>{1}</td>' -f (Html $caller), (Html $location)
            if ($ref.origin -ceq 'simaticML' -and $ref.callPins.Count -gt 0) {
                foreach ($pin in $ref.callPins) {
                    $key = '{0}|{1}|{2}' -f $pin.blockType, $pin.blockNumber, $pin.blockName
                    $pinCells = if ($displayableCallees[$key]) {
                        $callee = '{0}{1} {2}' -f $pin.blockType, $pin.blockNumber, $pin.blockName
                        $direction = $pinLabels[[string]$pin.direction] ?? '方向无法确认'
                        $pinText = if ($pin.pin) { "$($pin.pin)（$direction）" } else { '无法确认' }
                        '<td>{0}</td><td>{1}</td>' -f (Html $callee), (Html $pinText)
                    } else { '<td>—</td><td>—</td>' }
                    $baseCells + $pinCells + (Get-AssessmentCells $pin.assessment $ref $shownReasons $isOutput)
                }
            } else {
                $baseCells + '<td>—</td><td>—</td>' + (Get-AssessmentCells $ref.assessment $ref $shownReasons $isOutput)
            }
        }
    )
    if ($uses.Count -eq 0) {
        $assessment = if ($point.hmiBindings.Count -gt 0) { $point }
        $uses = @('<td>—</td><td>—</td><td>—</td><td>—</td>' + (Get-AssessmentCells $assessment $null $shownReasons $isOutput))
    }
    $pointDetail = @(
        if ($point.references.Count -gt 0 -and $null -eq $point.references[0].assessment) {
            '此响应仅提供 I/O 点级判定。'
            '位置：{0}，引脚：{1}，GRAPH：{2}。' -f (@(
                $point.callerRuleStatus, $point.callPinRuleStatus, $point.graphDirectUseStatus
            ) | ForEach-Object { $statusLabels[$_][0] })
        }
        foreach ($reason in (Get-ViolationReasons $point.violations)) {
            if (-not $shownReasons.Contains($reason)) { $reason }
        }
        if ($point.status -ceq 'INCOMPLETE' -or $point.complete -eq $false) { '部分用法无法确认。' }
    ) | Select-Object -Unique
    $span = 'rowspan="{0}"' -f $uses.Count
    $name = if ($point.name) { $point.name } else { '未命名' }
    $identity = '<th scope="rowgroup" {0}>{1}</th><td {0}>{2}</td><td {0}>{3}</td><td class="tag-table" {0}>{4}</td>' -f
        $span, (Html $name), (Html $point.address), (Html $comment), (Html $table)
    $hmiCell = if ($data.hmiScan) {
        $bindingDetails = foreach ($binding in $point.hmiBindings) {
            $kind = if ($binding.bindingKind -ceq 'plcSymbol') { 'PLC 符号' } else { '绝对地址' }
            $text = '{0} / {1} / {2} · {3} · {4} · {5}' -f
                $binding.hmiSoftware, $binding.tagTablePath, $binding.tagName, $binding.connection, $kind, $binding.resolvedAddress
            if ($binding.plcTag) { $text += " · $($binding.plcTag)" }
            '<li>{0}</li>' -f (Html $text)
        }
        $label = $hmiLabels[$point.hmiBindingStatus]
        if ($point.hmiBindings.Count -gt 0 -and -not $data.hmiScan.complete) { $label += '，扫描仍有缺口' }
        '<td {0}>{1}{2}</td>' -f $span, (Html $label), $(if ($bindingDetails) { '<ul>' + ($bindingDetails -join '') + '</ul>' })
    }
    $pointOutcome = '<td {0}>{1}<div>{2}</div></td>' -f
        $span, (StatusBadge $point.status), (Html ($pointDetail -join [Environment]::NewLine))
    [void]$rows.AppendLine("<tbody><tr>$identity$($uses[0])$pointOutcome$hmiCell</tr>")
    for ($i = 1; $i -lt $uses.Count; $i++) { [void]$rows.AppendLine("<tr>$($uses[$i])</tr>") }
    [void]$rows.AppendLine('</tbody>')
}
foreach ($status in $countByStatus.Keys) {
    if ([int]$seen[$status] -ne $data[$countByStatus[$status]]) { throw '检测明细与 MCP 统计不一致。' }
}
if ($rows.Length -eq 0) {
    $columns = if ($data.hmiScan) { 15 } else { 14 }
    [void]$rows.AppendLine(('<tbody><tr><td colspan="{0}">没有参与检测的 I/O 点。</td></tr></tbody>' -f $columns))
}

$checkedAt = if ($result.meta.timestamp) { [DateTimeOffset]$result.meta.timestamp } else { [DateTimeOffset]::Now }
$html = @"
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PLC I/O 点使用情况检查</title>
<style>
body{margin:0;color:#172333;background:#fff;font:14px/1.45 "Microsoft YaHei",system-ui,sans-serif}
main{width:96%;margin:1.2rem auto}h1{font-size:1.45rem;margin:0 0 .55rem}
p{margin:.35rem 0;overflow-wrap:anywhere}dl{display:flex;flex-wrap:wrap;gap:.5rem;margin:.7rem 0}
.stat{min-width:6rem;padding:.3rem .55rem;background:#f0f3f6;border-radius:.25rem}
dd{margin:0;font-weight:700;font-size:1.15rem}.table{overflow:auto;max-height:72vh}
table{width:100%;min-width:76rem;border-spacing:0}
th,td{text-align:left;vertical-align:top;border-bottom:1px solid #d9e0e7;padding:.35rem .45rem;overflow-wrap:anywhere}
thead th{position:sticky;top:0;background:#e8eef4;white-space:nowrap}
tbody:nth-of-type(even){background:#f6f8fa}td{white-space:pre-wrap}
tbody th+td{white-space:nowrap}
.tag-table{max-width:18rem}
span{display:inline-block;padding:.04rem .32rem;border-radius:.2rem;white-space:nowrap}
.green{color:#126238;background:#def4e6}.red{color:#931f22;background:#fde7e7}
.yellow{color:#704b02;background:#fff0bd}.gray{color:#475461;background:#edf0f2}
</style>
</head>
<body><main>
<h1>PLC I/O 点使用情况检查</h1>
<p><strong>工程名称</strong> $(Html ($data.projectName ?? '未读取到'))　<strong>PLC 名称</strong> $(Html ($data.plcName ?? '未读取到'))</p>
<p><strong>CPU 型号</strong> $(Html ($data.plcModel ?? '未读取到'))　<strong>CPU 订货号</strong> $(Html ($data.plcOrderNumber ?? '未读取到'))</p>
<p><strong>检查范围</strong> $(Html ($data.addressRanges -join '、'))　<strong>检查时间</strong> $(Html $checkedAt.ToString('yyyy-MM-dd HH:mm:ss zzz'))</p>
<p><strong>结果</strong> $(Html $summary)</p>
$coverageHtml
$hmiHtml
<dl>$($stats -join [Environment]::NewLine)</dl>
<p><strong>颜色说明</strong> $(StatusBadge 'PASS') $(StatusBadge 'FAIL') $(StatusBadge 'INCOMPLETE') $(StatusBadge 'DISABLED') $(StatusBadge 'NOT_EVALUATED')</p>
<div class="table"><table aria-label="I/O 点检查明细">
<thead><tr><th scope="col">名称</th><th scope="col">地址</th><th scope="col">注释</th><th scope="col">变量表路径</th><th scope="col">调用者 A</th><th scope="col">程序位置</th><th scope="col">被调用 FB/FC B</th><th scope="col">实际引脚</th><th scope="col">位置检查</th><th scope="col">引脚检查</th><th scope="col">GRAPH 检查</th><th scope="col">行结果</th><th scope="col">行原因</th><th scope="col">PLC 程序结果</th>$hmiHeader</tr></thead>
$rows</table></div>
</main></body></html>
"@

$directory = $config.report.outputDirectory
if (-not $directory) { $directory = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'TIA-PLC-IO-Audit-Reports' }
[void][IO.Directory]::CreateDirectory($directory)
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss_fffffff'
$path = Join-Path $directory ('{0}_{1}.html' -f $config.report.fileNamePrefix, $stamp)
$file = [IO.File]::Open($path, 'CreateNew', 'Write')
$writer = [IO.StreamWriter]::new($file)
try { $writer.WriteLine($html) }
finally { $writer.Dispose() }

$summaryData = [ordered]@{ path = $path; summary = $summary; complete = $data.complete }
foreach ($key in $countLabels.Keys) { $summaryData[$key] = $data[$key] }
$summaryData | ConvertTo-Json
