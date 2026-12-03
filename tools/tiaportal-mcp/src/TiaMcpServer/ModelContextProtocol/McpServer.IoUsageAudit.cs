using ModelContextProtocol;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using System;
using System.Collections.Generic;
using System.ComponentModel;
using TiaMcpServer.Siemens;

namespace TiaMcpServer.ModelContextProtocol
{
    public partial class McpServer
    {
        [McpServerTool(Name = "AuditPlcIoUsage"), Description("[L1][PLC-Software][READ-ONLY] PLC I/O Usage Audit for I and Q addresses. Reports standard PLC program references, comment and GRAPH checks, and independent HMI tag bindings. Caller and FB/FC pin rules apply to I addresses only. Retains points with HMI bindings even when PLC program usage is absent. Excludes safety, know-how protected, ProDiag and system blocks and technology object references. Requires a PLC software path and inclusive I/O ranges.")]
        public static ResponseJsonReport AuditPlcIoUsage(
            [Description("PLC Software object path from GetProjectTree")] string softwarePath,
            [Description("Inclusive ranges, e.g. [\"%I0.0..%I1.7\", \"%QB8..%QW12\"]; each range stays within I or Q, and a single address is allowed")] string[] addressRanges,
            [Description("Exclude variables with a matching comment in any project language. Missing comments on used tags are always checked.")] bool commentFilterEnabled = true,
            [Description("Case-insensitive comment substrings; default: [\"气缸\"]")] string[]? commentKeywords = null,
            [Description("For I addresses, require the configured caller and read-only access, allowing verified direct InOut writes")] bool fbRuleEnabled = true,
            [Description("Required block type (FB, FC or OB)")] string requiredBlockType = "FB",
            [Description("Required block number")] int requiredBlockNumber = 81,
            [Description("Required caller block programming language")] string requiredLanguage = "LAD",
            [Description("For I addresses, require an Input or InOut connection to the configured FB/FC and disallow other FB/FC pin connections")] bool callPinRuleEnabled = false,
            [Description("Required called block type (FB or FC)")] string? requiredCallBlockType = null,
            [Description("Required called block number (positive integer)")] int? requiredCallBlockNumber = null,
            [Description("Required called block name")] string? requiredCallBlockName = null,
            [Description("Disallow direct I/O use in GRAPH transitions and permanent pre/post instructions")] bool graphTransitionRuleEnabled = false,
            [Description("Exclude standard caller FBs with any of these positive block numbers")] int[]? skipFbNumbers = null,
            [Description("Exclude standard caller FBs with any of these exact names, ignoring case")] string[]? skipFbNames = null,
            [Description("Allowed caller/callee pairs replacing the single caller and call-pin settings. Each entry contains fbReadOnly and callPinTarget objects. The latter requires a targetBlockNumber and/or targetBlockName. Each I-address row must match one complete pair.")] PlcInputAllowedUsage[]? allowedUsages = null,
            [Description("Optional verified Classic HMI connections: { HMI software path: { connection name: PLC software path } }. Used when Openness cannot identify the partner. Must agree with available project evidence.")] Dictionary<string, Dictionary<string, string>>? hmiConnectionMappings = null)
        {
            try
            {
                var audit = new PlcIoUsageAudit(addressRanges, commentFilterEnabled, commentKeywords,
                    fbRuleEnabled, requiredBlockType, requiredBlockNumber, requiredLanguage,
                    callPinRuleEnabled, requiredCallBlockType, requiredCallBlockNumber, requiredCallBlockName, graphTransitionRuleEnabled,
                    skipFbNumbers, skipFbNames, allowedUsages);
                var data = Portal.AuditPlcIoUsage(softwarePath, audit, new PlcIoHmiAudit(hmiConnectionMappings));
                return new ResponseJsonReport
                {
                    Ok = true,
                    Data = data,
                    Message = $"PLC I/O audit: {data["overallStatus"]}.",
                    Meta = new System.Text.Json.Nodes.JsonObject
                    {
                        ["timestamp"] = DateTime.Now, ["success"] = true,
                        ["complete"] = data["complete"]!.GetValue<bool>(),
                    },
                };
            }
            catch (ArgumentException ex) { throw new McpException(ex.Message, McpErrorCode.InvalidParams); }
            catch (Exception ex) when (ex is not McpException) { throw EditError("AuditPlcIoUsage", softwarePath, ex); }
        }
    }
}
