---
name: audit-plc-io-usage
description: 用 TIA Portal V20 MCP 按 JSON 配置只读审计 PLC I/Q 点的程序用法和 HMI 变量绑定。检查 GRAPH 直接使用和注释，并对 I 点检查调用者与 FB/FC 引脚，生成中文 HTML。
---

# PLC I/O 点使用审计

在 Windows 本地执行。脚本路径以本 SKILL.md 所在目录为准。配置字段与使用示例见 [README.md](README.md)。

1. 确定用户本次是否指定了外部 JSON。指定一个时只用它。指定了多个且无法确定时先询问。未指定时使用 %USERPROFILE%\.agents\skills\audit-plc-io-usage\config\audit-config.json。
2. 仅当默认配置缺失时，用 Read-AuditConfig.ps1 -Initialize 创建。已有配置保持原样。外部配置保持原路径和原内容，缺失时停止，无默认回退。
3. 使用 PowerShell 7 验证选定配置。记录输出的 configPath、configSha256 和 toolArguments。I 点使用 I 地址，O 点使用 Q 地址。同一次审计可包含两类范围，每段范围的起止地址须同区。文件不存在或 JSON 解析、字段校验失败时，返回脚本指出的路径及错误并停止。

   ~~~powershell
   pwsh.exe -NoProfile -File "<技能目录>\scripts\Read-AuditConfig.ps1" -Path "<所选 JSON>"
   ~~~

4. 调用 TIA MCP 的 Bootstrap，确认 ready、Openness 可用、tiaVersionInUse 为 20，并记录连接及工程绑定状态。核对 AuditPlcIoUsage 已注册。工具未直接列出时，使用 FindTools 发现确切签名，再用 CallTool 调用。配置含 `allowedUsages` 时须确认签名支持该参数。范围含 Q 地址时，确认工具的地址说明明确支持 Q 区，且工具描述注明调用者、引脚规则仅适用于 I 点。V20、工具或所需参数不可用时停止。
5. 调用 GetProject 获取当前 MCP 实例中打开的工程及路径。同时用 ListPortalProcessProjects 核对其他 TIA 实例中的工程。GetProject 在未连接时可能返回空列表。进程枚举失败、结果截断或存在无法检查的实例时，不能据此认定没有打开的工程。
6. 仅检查一个工程，按以下分支执行，然后用 GetState 与 GetProject 回读目标。

   - 只有一个已打开工程且与用户所选目标一致时，已有正确绑定就直接用。未绑定时，调用 AttachToOpenProject(projectName=确切名称)。V20 的该工具可直接附着已打开工程。
   - 多个工程时，使用用户指定的完整工程文件路径或名称精确匹配。路径优先对照 GetProject 的 Path。若路径在未绑定的其他实例中，可用文件名对应的全局唯一工程名称附着，再回读完整路径。只有确认唯一匹配后才审计。因重名不能安全调用仅接受名称的 AttachToOpenProject，或已有会话绑定需要关闭、切换才能附着时，说明限制并请用户指定可安全确认的目标。
   - 确认没有打开的工程时，无路径就请用户提供完整路径。有路径时确认是存在的 V20 工程或会话文件（.ap20 或 .als20）。在未连接且未绑定工程的 MCP 会话中，优先用已注册的 ConnectIsolated 启动本次专用的无界面实例，比较启动前后的 ListPortalProcessProjects 并记录可唯一确认的新 PID。已连接时，只有能确认当前绑定为空且不会影响其他工程，才使用现有连接。重新核对状态后，调用 OpenProject(path=完整路径, closeForeignProject=false)，记录是否由本次打开，并核对实际工程路径。状态有变化时按已打开工程流程重新判断。若无法启动隔离实例且没有可安全使用的现有连接，说明限制。
   - 保持用户已有的 TIA 工程和实例原状。AttachToOpenProject 仅用于绑定已打开的目标。禁止保存、切换或升级工程、编译、Download、GoOffline 或修改程序、硬件、变量。关闭仅限第 11 步的本次资源清理。永远不传 closeForeignProject=true。

7. 调用 GetProjectTree，只从目标工程树提取实际的 PlcSoftware 节点和可用软件对象路径。工程文件路径与 PLC Software 对象路径分别使用。
8. 按 JSON 的 plc.softwarePath 精确匹配 PLC 软件。配置留空且只有一个 PLC Software 时自动选择。有多套时列出可用路径并询问。无 PLC、路径不存在或不能唯一对应节点时停止并说明原因。
9. 把选定的软件对象路径填入 toolArguments.softwarePath，按其余参数调用一次 AuditPlcIoUsage。配置含 `allowedUsages` 时原样传递 `fbReadOnly` 和 `callPinTarget` 组合，由 MCP 判定单行是否命中任意一整组。旧配置沿用单组调用者和引脚规则。调用者和引脚规则仅适用于 I 点。启用引脚方向限制时，I 点允许指定 FB/FC 的 Input、InOut，也可使用 MCP 已确认的常开、常闭触点连接。O 点只检查 GRAPH 直接使用和注释。MCP 负责 GRAPH 转换条件及前后固定指令，以及 STL 的读、写、调用引脚、SET 和 SAVE。固定排除 Know-how protected、ProDiag OB、ProDiag FB、系统和安全程序以及工艺对象交叉引用。所有结果以 MCP 为准。保留 INCOMPLETE 和覆盖不完整标志，禁止自行阅读程序补判或根据 Call Wire 重算引脚判定。

   配置含 `hmiConnectionMappings` 时，先核对工具签名支持该参数，再按原值传递。映射只用于已有工程证据核实的 Classic HMI 通信伙伴。变量表属性读取及 SimaticML 回退由 MCP 执行。
10. 用完整响应生成 HTML。审计包含 I 点时，对所选 PLC 调用 GetBlocksWithHierarchy，获取调用目标的块身份与保护状态，用于确定报告可展示的 B 目标。审计响应与适用的块清单分别保存为本次临时 JSON。直接返回时原样保存。响应携带 meta.exportId 时，在同一 MCP 会话用 SaveExport(raw=true) 写入新文件。SaveExport 不可用时，从偏移 0 用 GetExport 按 nextOffset 读到 eof=true，原样拼接并核对字符总长。截断的审计响应不能出报告。需要块清单但取不到时，在答复中说明 B 目标与引脚的显示限制，报告仍保留 MCP 的引脚结论。

   调用者 A 优先取 TIA 交叉引用。I 点的被调用 FB/FC B、实参引脚和方向取 SimaticML。O 点的位置检查和引脚检查列显示“不适用”，保留供 GRAPH 定位的程序位置。报告使用 MCP 合并后的引用。对旧响应，只在同一普通程序块、网络和访问类型下可靠对应的简单符号引用中合并交叉引用摘要与解析位置。保留不同位置、各实际引脚连接及 MCP 的原判定。

   每个位置或实际引脚单独成行，分别使用 `references[].assessment` 或 `references[].callPins[].assessment`。程序位置显示“程序段 XX”。同一行的不同违规各列一条原因，调用者区分块类型、编号、语言，GRAPH 区分转换条件、前固定指令、后固定指令。前后固定指令的位置使用 MCP 核对得到的程序段及指令序号。每个 I/O 点只形成一组明细，综合结果和七项统计使用 MCP 的点级数据。只有 HMI 绑定的点也保留明细，程序状态沿用 MCP 判定。

   MCP 自动读取 HMI 变量表及分组。使用 `points[].hmiBindings`、`hmiBindingStatus` 和 `hmiScan` 显示绑定与覆盖缺口。HMI 绑定表示工程配置关联。画面和运行时用法超出本次检查范围。GRAPH、引脚和调用者按 PLC 程序证据独立判断。

   `MISSING_INPUT_COMMENT` 显示“无注释”及“I/O 点缺少注释。”，同时保留其他违规。注释读取失败显示“无法确认”。缺少注释的检查独立于注释关键词排除。仅对不合格点展示经 HTML 转义的 `point.table` 完整路径，包括同时存在部分无法确认的不合格点。MCP 返回空值明确无变量表归属时显示“无变量表归属”。其他点显示“—”。覆盖不完整且 MCP 确认可归因于程序块导出失败时，在覆盖缺口中列出块类型、编号、名称及经 HTML 转义的 `blockPath` 完整程序文件夹路径，并注明“该块的库关联可能存在问题，请先修复库关联”。导出后的读取或解析失败另列在“程序块读取或解析失败”，说明块类型、编号、名称及对应原因。程序文件夹路径仅在导出失败时显示。报告省略原始诊断与工艺对象交叉引用信息。

   ~~~powershell
   pwsh.exe -NoProfile -File "<技能目录>\scripts\New-AuditReport.ps1" -ResultPath "<完整审计响应>" -ConfigPath "<步骤 3 的 configPath>" -ExpectedConfigSha256 "<步骤 3 的 configSha256>" -BlockInventoryPath "<完整块清单响应>"
   ~~~

   仅审计 O 点或块清单不可用时省略 -BlockInventoryPath。使用步骤 3 的配置路径和摘要值。配置内容变化时停止生成，重新确认配置后再审计。保存原始响应时使用工具或文件 API，避免将结果和注释插入命令文本。
11. 报告生成后或检查提前结束时执行清理，包括打开工程、审计或生成报告失败的情况。先对本次成功打开且仍为当前目标的工程调用 CloseProject(closeForeignProject=false)，无需保存。仅对本次用 ConnectIsolated 启动的实例调用 Disconnect；即使关闭工程失败，也尝试释放本次隔离实例。原先已打开的工程和原有实例保持运行。回读 GetState，并用 ListPortalProcessProjects 核对已记录的专用实例 PID 是否退出。断开后可短暂等待该 PID 退出，再用 ListPortalProcessProjects 复查；无法确认退出时如实报告。最后清理本次创建的临时载荷，保留用户配置和历史报告。
12. 返回 HTML 路径、原有七项统计、HMI 匹配数量及扫描状态。保留程序和 HMI 的覆盖缺口说明。答复和 HTML 均不附带原始诊断、工艺对象交叉引用或调试数据。
