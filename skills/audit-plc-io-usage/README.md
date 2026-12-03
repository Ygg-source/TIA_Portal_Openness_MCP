# PLC I/O 点使用审计

在 Windows 上通过 TIA Portal V20 MCP 只读审计单个工程。需要 PowerShell 7、可用的 Siemens Openness 和包含 AuditPlcIoUsage 的 V20 MCP。

## 安装和使用

仓库维护技能源码，Codex 从 %USERPROFILE%\.agents\skills\audit-plc-io-usage 加载。将 SKILL.md、README.md、scripts 和 config 中的公开示例复制到同名用户级目录后，可在 Codex 新会话选择 $audit-plc-io-usage。仅首次缺少本机用户配置时运行：

~~~powershell
pwsh.exe -NoProfile -File "<技能目录>\scripts\Read-AuditConfig.ps1" -Initialize
~~~

默认用户配置为 <技能目录>\config\audit-config.json。初始化从 audit-config.example.json 原样创建该文件，已有配置保持原样。迁移旧文件前先备份，保留用户设置的地址范围、关键词、跳过块、调用者、B 目标及输出目录。无法确认是旧初始化默认值时保留原文件。较早的版本 1 配置若省略新增字段，运行时默认跳过列表为空、B 规则关闭、GRAPH 规则启用。

可以对 Codex 说“使用 PLC I/O 点审计 Skill 检查当前 TIA 工程”。若有唯一已打开工程，Skill 自动使用正确的绑定或附着。存在多个工程时，提供工程文件完整路径或唯一工程名称。没有打开工程时，可以在同一句话中提供 .ap20 或 .als20 的完整路径。Skill 确认无其他已打开工程后，优先用 ConnectIsolated 启动本次专用的无界面实例，再打开目标。只有一个 PLC Software 且配置的软件路径为空时自动选择，遇到多个 PLC 会询问。

报告生成后或检查提前结束时，Skill 关闭本次打开的目标工程，断开本次启动的隔离实例并核对它已退出。原先已打开的工程和原有 TIA 实例保持运行。流程由 [SKILL.md](SKILL.md) 调用现有 MCP 工具。

## 默认 JSON 和字段

默认检查 %I4000.0 至 %I5000.0，两端均计入。按“气缸、备用、预留、安全、急停”排除命中注释的输入。FB81（LAD）和 GRAPH 规则启用，B 规则停用，跳过的 FB 列表为空。报告默认写到 D:\Users\Administrator\Desktop\YGG\TEMP。

| JSON 字段 | 用法 |
| --- | --- |
| schemaVersion | 整数 1。 |
| plc.softwarePath | GetProjectTree 中的准确 PLC Software 对象路径。可留空以自动选择唯一 PLC，或在有多套时由 Codex 询问。 |
| scope.inputRanges | 保留原字段名。至少填写一段地址范围，可以同时包含 I 和 Q 范围，每段起止地址须同区。范围可以交叠，MCP 按点去重。 |
| scope.inputRanges[n].start | 起始地址，例如 %I4000.0。支持位、字节、字和双字地址，例如 %I4000.0、%IB4000、%IW4000、%ID4000。O 点使用 %Q4000.0、%QB4000、%QW4000、%QD4000。 |
| scope.inputRanges[n].end | 结束地址，例如 %I5000.0。只查单个地址时与 start 相同。 |
| scope.skipFbBlocks | FB 正整数编号与完整名称的混合数组，例如 [120, "Feedback_Check"]。名称精确匹配，忽略大小写。 |
| checks.commentExclusion.enabled | true 时按注释关键词排除。已使用变量缺少注释的检查始终启用。 |
| checks.commentExclusion.keywords | 字符串数组。任一语言的注释包含任一关键词即排除，忽略大小写。 |
| checks.fbReadOnly.enabled | true 时检查 I 点是否在指定调用者中只读使用。经 MCP 核实的 InOut 直连允许读写。 |
| checks.fbReadOnly.targetBlockType | 启用时填 FB、FC 或 OB。默认 FB。 |
| checks.fbReadOnly.targetBlockNumber | 启用时填正整数块编号。默认 81。 |
| checks.fbReadOnly.targetLanguage | 启用时填编程语言。默认 LAD。 |
| checks.callPinTarget.enabled | true 时检查 I 点到目标 B 的引脚连接。每个 I 点至少要有一处 Input 或 InOut 合格连接。接到其他 FB/FC 或 Output、Return 引脚判为不合格。 |
| checks.callPinTarget.targetBlockType | 启用时填 FB 或 FC。停用时可留空。 |
| checks.callPinTarget.targetBlockNumber | 启用时填 B 的正整数块编号。停用时可填 null。 |
| checks.callPinTarget.targetBlockName | 启用时填 B 在 TIA 工程中的实际完整名称。停用时可留空。 |
| checks.allowedUsages | 可选非空数组。每项包含一组 `fbReadOnly` 和 `callPinTarget`。出现时使用数组内的组合规则。 |
| checks.hmiConnectionMappings | 可选对象。按 HMI 软件路径和连接名提供工程已核实的 Classic HMI 伙伴，例如 `{"HMI站点/HMI_RT_1":{"PLC_1":"PLC站点/CPU"}}`。 |
| checks.graphDirectUse.enabled | true 时检查 GRAPH 转换条件、前固定指令、后固定指令是否直接使用 I/O 点。 |
| report.outputDirectory | 填本机完整目录路径。留空时使用 Windows 文档目录下的 TIA-PLC-IO-Audit-Reports。JSON 中可写 D:/Reports/TIA 或 D:\\Reports\\TIA。 |
| report.fileNamePrefix | HTML 文件名前缀。脚本自动加时间戳和扩展名。 |

启用 B 规则时，将 callPinTarget.enabled 改为 true，并在同一个对象中填写目标的实际类型、编号和名称。三个字段都须匹配同一块。调用者 A 仍由 fbReadOnly 控制。I 点允许 Input、InOut。O 点只检查 GRAPH 直接使用和变量注释。I 点经 MCP 确认的常开或常闭触点连到目标 Input、InOut 时同样合格。报告沿用 MCP 的最终结论和实际引脚。GRAPH 的三个区域及 STL 的读取、写入、SET、SAVE 和调用引脚均由 MCP 检查。

## 配置多组 A/B 规则

已有单组配置且 A 和 B 均已启用时，可迁移到按行匹配。先备份用户 JSON，再把 `checks.fbReadOnly` 和 `checks.callPinTarget` 原样移入 `checks.allowedUsages[0]`。迁移后的 `schemaVersion` 填 `1`。

在 `checks` 中加入 `allowedUsages`，每项沿用现有的两段配置。以下是 `checks.allowedUsages` 的示例值。

```json
[
  {
    "fbReadOnly": { "enabled": true, "targetBlockType": "FB", "targetBlockNumber": 2001, "targetLanguage": "LAD" },
    "callPinTarget": { "enabled": true, "targetBlockType": "FB", "targetBlockNumber": 81, "targetBlockName": "LPartPresent2SPD" }
  },
  {
    "fbReadOnly": { "enabled": true, "targetBlockType": "FC", "targetBlockNumber": 2000, "targetLanguage": "LAD" },
    "callPinTarget": { "enabled": true, "targetBlockType": "FB", "targetBlockNumber": 2020 }
  }
]
```

I 点的单行命中任意一整组即通过组合检查。A 匹配类型、编号和语言。B 匹配类型，再按编号或不区分大小写的完整名称匹配，同时提供两者时都须匹配。每组的 `fbReadOnly.enabled` 控制是否检查访问方式，已核实的 InOut 直连允许读写。每组的 `callPinTarget.enabled` 控制是否限制引脚为 Input 或 InOut。A/B 身份和 MCP 确认的引脚连接均须匹配同一组。已确认没有符合要求连接的行不合格，无法核实的行保留无法确认。GRAPH 规则继续独立配置。省略 `allowedUsages` 时继续读取旧的单组字段。

## 使用外部 JSON

在请求中说明“检查当前 TIA 工程，使用 D:\PLC_Config\PA40080_Audit.json”。这次检查只读取所指定的文件。缺失或格式错误会停止并指出路径及问题。

~~~powershell
pwsh.exe -NoProfile -File "<技能目录>\scripts\Read-AuditConfig.ps1" -Path "D:\PLC_Config\PA40080_Audit.json"
~~~

报告脚本的 -ConfigPath 传同一文件，并用配置读取脚本返回的 configSha256 校验文件内容。-BlockInventoryPath 使用同一个 PLC 的 GetBlocksWithHierarchy 完整响应，供 B 目标和引脚显示使用，与规则判定无关。命令与取回完整响应的方式见 [SKILL.md](SKILL.md)。

## HTML 报告

HMI 列显示绑定软件、变量表路径、变量名、连接和绑定方式。HMI 扫描汇总显示软件、变量表、SimaticML 回退表、变量、匹配数量及失败原因。绑定表示工程中配置了变量关联。画面使用及运行时访问超出检查范围。GRAPH、调用者和引脚仍按 PLC 程序证据判断。

报告首页显示工程、PLC、CPU 型号、订货号、范围和检查时间。CPU 型号和订货号仅供核对。检测总数使用 MCP 的 checkedInputCount，等于合格、不合格、无法确认、未评价之和。同一审计点即使有多处违规，也只计一次。注释排除和未使用单独计数。只有 HMI 绑定的点也保留明细，并沿用 MCP 的程序状态。无法确认使用情况的 I/O 点仍留在明细与检测统计中。

每个程序位置和实际引脚单独一行，编号显示为“程序段 XX”。位置、引脚、GRAPH、行结果和行原因使用 MCP 的对应判定。O 点的位置检查和引脚检查显示“不适用”，GRAPH 违规位置仍可查看。一个位置同时有多种违规时，每种原因单独列出。调用者的块类型、编号、编程语言各自显示要求和实际值。GRAPH 原因区分转换条件、前固定指令和后固定指令。I/O 点综合结果每点只显示一次，并补充尚未在行内展示的原因。旧版 MCP 只有点级判定时，I/O 点综合结果列保留该判定。绿色为合格，红色为不合格，黄色为无法确认，灰色为未启用或未评价。

MCP 确认已使用的变量缺少注释时，注释列显示“无注释”，综合结果为“不合格”，原因列显示“I/O 点缺少注释。”。同一点的其他问题也会展示。注释读取失败时，注释列显示“无法确认”。

定位不合格 I/O 点时，查看注释旁的“变量表路径”。报告直接展示 MCP 提供的软件单元、分组及变量表完整路径。部分用法无法确认且已判不合格的点同样显示路径。MCP 明确该不合格点为无表的绝对地址时显示“无变量表归属”。其他结果显示“—”。地址保持单行，长注释和路径自动换行。

MCP 固定排除 Know-how protected、ProDiag OB、ProDiag FB、系统块、安全程序和工艺对象交叉引用。报告只展示允许公开的程序字段和简短中文结论。每次检查生成新 HTML，历史报告继续保留。

调用者 A 优先取 TIA 交叉引用。被调用块 B、实际引脚和方向使用 SimaticML 解析结果。能确认属于同一符号用法的交叉引用摘要和解析位置合为一行。TIA 交叉引用只给出前后永久指令序号时，MCP 核对同一块、区域、序号、符号和访问类型，用已确认的 SimaticML 网络及指令序号定位。无法对应的记录保留位置未读取提示。旧 MCP 响应中的简单符号按同一块、网络、符号和访问类型合并可确认的摘要。覆盖不完整及各规则结果沿用 MCP 判定。覆盖不完整时，报告在“覆盖缺口”列出无法导出的块的类型、编号、名称和完整程序文件夹路径，并提示“该块的库关联可能存在问题，请先修复库关联”。导出后的读取或解析失败另列为“程序块读取或解析失败”，显示块类型、编号、名称及相应原因。

## WorkBuddy 分发

在 MCP 仓库根目录执行以下命令，将分发包输出到仓库外的新目录。

~~~powershell
pwsh.exe -NoProfile -File .\workbuddy\prepare-workbuddy.ps1 -Package -OutputDirectory 'D:\SkillPackages\PLC-Input-Audit'
~~~

打包脚本从仓库的 skills/audit-plc-io-usage 读取技能，分发包携带公开示例和脚本。接收者解压外层 ZIP 后，上传其中的 audit-plc-io-usage.zip，并按包内 README 配置自己的 TIA V20 MCP EXE。只在接收机器缺少用户配置时初始化。已有配置可以直接沿用，也可以单次指定外部 JSON。客户端导入、访问本地文件及调用 stdio MCP 的能力须在接收环境验证。
