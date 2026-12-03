using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Xml.Linq;
using TiaMcpServer.ModelContextProtocol;
using TiaMcpServer.Siemens;

namespace TiaMcpServer.Tests
{
    /// <summary>
    /// GetHmiTagDetails / GetHmiScreenItemDetails: reading the *properties* of HMI tags and screen
    /// items, not just their names. The reading itself is pure reflection over the Openness object
    /// graph, so it lives in a zero-dependency file and is fed fake graphs here — the same reason
    /// HmiScreenWalk was extracted in PR #41.
    ///
    /// What these cases watch for (each one is a failure that stays silent in production):
    ///  - an attribute that does not exist on this object type must blank that ONE value, never
    ///    fail the whole call;
    ///  - an item that cannot be read must land in Failed[] with a reason, never be dropped;
    ///  - a value that is not a primitive (MultilingualText, enums, colors) must come back as a
    ///    string: serializing the live object throws "possible object cycle" and takes the whole
    ///    response with it;
    ///  - tag tables filed in a TagTableGroup must be found, the same way screens in a ScreenGroup
    ///    had to be (PR #41).
    /// </summary>
    internal static class HmiDetailReadTests
    {
        internal static void Run(Action<bool, string> check)
        {
            RunAttributeListParsing(check);
            RunValueNormalization(check);
            RunItemReading(check);
            RunTagTableWalk(check);
            RunIoBindings(check);
            RunClassicIoExport(check);
            RunCollectionEnumeration(check);
            RunOutcome(check);
        }

        private static void RunAttributeListParsing(Action<bool, string> check)
        {
            var defaults = new[] { "Name", "DataType" };

            check(HmiDetailRead.ParseAttributes("", defaults).SequenceEqual(defaults),
                "empty attribute list falls back to the default set");
            check(HmiDetailRead.ParseAttributes("   ", defaults).SequenceEqual(defaults),
                "whitespace-only attribute list falls back to the default set");
            check(HmiDetailRead.ParseAttributes(null, defaults).SequenceEqual(defaults),
                "null attribute list falls back to the default set");

            var parsed = HmiDetailRead.ParseAttributes(" Address , PlcTag ,Address, ", defaults);
            check(parsed.SequenceEqual(new[] { "Address", "PlcTag" }),
                "caller list is trimmed, de-duplicated and kept in order (actual: " + string.Join(",", parsed) + ")");
            check(HmiDetailRead.ParseAttributes("Left,left", defaults).Count == 1,
                "de-duplication ignores case");
        }

        private static void RunValueNormalization(Action<bool, string> check)
        {
            check((HmiDetailRead.Normalize("%DB1001.DBW48") as string) == "%DB1001.DBW48",
                "strings pass through unchanged");
            check(HmiDetailRead.Normalize(15) is int i && i == 15, "ints pass through unchanged");
            check(HmiDetailRead.Normalize(true) is bool b && b, "bools pass through unchanged");
            check(HmiDetailRead.Normalize(null) == null, "null stays null");

            check((HmiDetailRead.Normalize(FakeDataType.Word) as string) == "Word",
                "enums come back as their name, not as a number or an object");

            // The live killer: MultilingualText.Items[].Language.Culture.Parent.Parent... is a cycle,
            // and System.Text.Json throws at depth 64. One such attribute must not sink the response.
            var cyclic = new FakeCyclic("Start");
            cyclic.Parent = cyclic;
            var normalized = HmiDetailRead.Normalize(cyclic);
            check(normalized is string s && s == "Start",
                "a self-referencing object is flattened to a string (actual type: "
                + (normalized?.GetType().Name ?? "null") + ")");

            check(HmiDetailRead.Normalize(new FakeThrowingToString()) is string,
                "an object whose ToString() throws still yields a string, not an exception");
        }

        private static void RunItemReading(Action<bool, string> check)
        {
            var tag = new FakeAttributeHolder("DB_Positioning_Actualstep", new Dictionary<string, object?>
            {
                ["Name"] = "DB_Positioning_Actualstep",
                ["DataType"] = FakeDataType.Word,
                ["Connection"] = "HMI_Connection_3",
                ["Address"] = "%DB1001.DBW48",
                ["PlcTag"] = "",
            });

            var ok = HmiDetailRead.TryReadItem(tag, "SP_Motors",
                new[] { "Name", "DataType", "Address", "PlcTag", "NoSuchAttribute" },
                out var item, out var reason);

            check(ok && item != null, "a readable tag is read (reason: " + (reason ?? "-") + ")");
            check(item?.Name == "DB_Positioning_Actualstep", "the item carries its name");
            check(item?.Container == "SP_Motors", "the item carries its container (tag table / screen)");
            check(item?.Attributes["Address"] as string == "%DB1001.DBW48", "Address is read through GetAttribute");
            check(item?.Attributes["DataType"] as string == "Word", "an enum attribute is read as its name");
            check(item?.Attributes.ContainsKey("NoSuchAttribute") == true && item.Attributes["NoSuchAttribute"] == null,
                "an attribute this type does not have is present as null, not omitted and not an error");
            check(item?.Attributes.Count == 5, "every requested attribute has a key, in one pass");

            // Property fallback: Unified screens expose Width/Height as properties; not every object
            // answers GetAttribute for everything.
            var propertyOnly = new FakePropertyOnlyItem { Name = "Button_1", Left = 15 };
            check(HmiDetailRead.TryReadItem(propertyOnly, "MainScreen", new[] { "Left" }, out var propItem, out _)
                  && propItem?.Attributes["Left"] is int left && left == 15,
                "an object without GetAttribute is read through its CLR property instead");

            // An item that cannot even be named is a failure with a reason — never silently dropped.
            var broken = new FakeThrowingNameItem();
            var brokenOk = HmiDetailRead.TryReadItem(broken, "MainScreen", new[] { "Left" }, out var brokenItem, out var brokenReason);
            check(!brokenOk, "an item whose name cannot be read is reported as failed");
            check(brokenItem == null, "a failed item yields no half-filled entry");
            check(!string.IsNullOrWhiteSpace(brokenReason), "a failed item carries a reason");

            // A misspelt attribute ('Adress') must be told apart from one whose value is null.
            var readable = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var withNull = new FakeAttributeHolder("T", new Dictionary<string, object?> { ["Name"] = "T", ["Comment"] = null });
            HmiDetailRead.TryReadItem(withNull, "Table", new[] { "Name", "Comment", "Adress" }, out _, out _, readable);
            check(readable.Contains("Comment"), "an attribute that exists with a null value counts as readable");
            check(!readable.Contains("Adress"), "an attribute the object does not have is not readable");
            var unreadable = HmiDetailRead.UnreadableAttributes(new[] { "Name", "Comment", "Adress" }, readable, itemCount: 1);
            check(unreadable.SequenceEqual(new[] { "Adress" }) && HmiDetailRead.UnreadableNote(unreadable).Contains("Adress"),
                "a requested attribute no object had is reported by name");
            check(HmiDetailRead.UnreadableAttributes(new[] { "Adress" }, readable, itemCount: 0).Count == 0
                  && HmiDetailRead.UnreadableNote(new List<string>()) == "",
                "nothing read means nothing to blame on the attribute names, and no note");

            check(HmiDetailRead.TypeSuffix(new FakeButton()) == "FakeButton",
                "the CLR type name is reported so a reviewer can tell a button from a label");
        }

        private static void RunTagTableWalk(Action<bool, string> check)
        {
            var nested = new FakeTagTable("SP_Motors");
            var innerGroup = new FakeTagTableGroup("Motors", new[] { nested });
            var outerGroup = new FakeTagTableGroup("Machine", Array.Empty<FakeTagTable>(), new[] { innerGroup });
            var hmi = new FakeUnifiedHmi(
                new[] { new FakeTagTable("Default tag table"), new FakeTagTable("General") },
                new[] { outerGroup });

            var tables = HmiDetailRead.EnumerateTagTables(hmi);
            var names = tables.Select(HmiDetailRead.GetName).ToList();
            check(names.SequenceEqual(new[] { "Default tag table", "General", "SP_Motors" }),
                "root tag tables and tables nested two groups deep are all listed (actual: " + string.Join(",", names) + ")");

            check(HmiDetailRead.GetName(HmiDetailRead.FindTagTable(hmi, "SP_Motors")) == "SP_Motors",
                "a tag table inside a group is found by name");
            check(HmiDetailRead.GetName(HmiDetailRead.FindTagTable(hmi, "sp_motors")) == "SP_Motors",
                "finding a tag table by name ignores case");
            check(HmiDetailRead.FindTagTable(hmi, "NoSuchTable") == null,
                "a name that does not exist returns null instead of some other table");
            check(HmiDetailRead.FindTagTable(hmi, "Machine") == null,
                "a group's own name is not mistaken for a tag table");

            // A group that contains itself must not loop forever, and must not list twice.
            var loop = new FakeTagTableGroup("Loop", new[] { new FakeTagTable("Once") });
            loop.Groups = new[] { loop };
            check(HmiDetailRead.EnumerateTagTables(new FakeUnifiedHmi(Array.Empty<FakeTagTable>(), new[] { loop })).Count == 1,
                "a self-referencing tag table group is walked once");

            // A group collection that breaks half way: the tables reached are kept, the break is reported.
            var errors = new List<string>();
            var partialWalk = HmiDetailRead.EnumerateTagTables(
                new FakeUnifiedHmiBrokenGroups(new[] { new FakeTagTable("Root") }), errors);
            check(partialWalk.Count == 1 && errors.Count == 1 && errors[0].Contains("TagTableGroups"),
                "a tag table walk that breaks half way says so instead of passing as complete (errors: " + string.Join(" | ", errors) + ")");
            var cleanErrors = new List<string>();
            HmiDetailRead.EnumerateTagTables(hmi, cleanErrors);
            check(cleanErrors.Count == 0, "a clean walk reports no errors");
        }

        private static void RunCollectionEnumeration(Action<bool, string> check)
        {
            var table = new FakeTagTable("SP_Motors");
            table.Tags = new List<object> { new FakeAttributeHolder("A", new Dictionary<string, object?>()) };
            var items = HmiDetailRead.EnumerateChildren(table, "Tags", out var error);
            check(items.Count == 1 && error == null, "a plain collection is enumerated without error");

            var missing = HmiDetailRead.EnumerateChildren(table, "NoSuchCollection", out var missingError);
            check(missing.Count == 0 && !string.IsNullOrWhiteSpace(missingError),
                "a collection this object does not have is an explicit error, not an empty success");

            // Half a collection read is not a clean read: the caller must be told.
            var partial = HmiDetailRead.EnumerateChildren(new FakeThrowingCollectionOwner(), "Items", out var partialError);
            check(partial.Count == 1, "items read before the enumeration broke are kept");
            check(!string.IsNullOrWhiteSpace(partialError),
                "an enumeration that breaks half way reports why instead of passing as complete");
        }

        private static void RunIoBindings(Action<bool, string> check)
        {
            var plc = new PlcIoHmiAudit.PlcEndpoint
            {
                Software = "PLC_A", Station = "Station_A", Cpu = "CPU",
                ReadAddresses = () => new[] { "10.0.0.1" },
            };
            var other = new PlcIoHmiAudit.PlcEndpoint
            {
                Software = "PLC_B", Station = "Station_B", Cpu = "CPU",
                ReadAddresses = () => new[] { "10.0.0.2" },
            };
            var plcs = new[] { plc, other };
            var symbols = new[]
            {
                (Name: "Light_Output", Address: (string?)"%Q2501.7"),
                (Name: "Duplicate", Address: (string?)"%Q2501.7"),
                (Name: "Duplicate", Address: (string?)"%Q2501.6"),
            }.ToLookup(t => t.Name, t => t.Address, StringComparer.OrdinalIgnoreCase);
            var audit = new PlcIoUsageAudit(new[] { "%Q2501.7" }, true, null, true, "FB", 81, "LAD",
                graphEnabled: true);
            var table = new FakeTagTable("Lights");
            var middle = new FakeTagTableGroup("Electrical", new[] { table });
            var root = new FakeTagTableGroup("Machine", Array.Empty<FakeTagTable>(), new[] { middle });
            var hmi = new FakeUnifiedHmi(Array.Empty<FakeTagTable>(), new[] { root })
            {
                Connections = new[]
                {
                    new { Name = "ByIP", Partner = "", Station = "", InitialAddress = "HostAddress=10.0.0.2;PlcAddress=10.0.0.1;" },
                    new { Name = "Mine", Partner = "CPU", Station = "Station_A", InitialAddress = "" },
                    new { Name = "Other", Partner = "CPU", Station = "Station_B", InitialAddress = "" },
                    new { Name = "Ambiguous", Partner = "CPU", Station = "", InitialAddress = "" },
                },
            };
            FakeAttributeHolder Tag(string name, string connection, string? address, string? symbol = null, string? owner = null)
                => new FakeAttributeHolder(name, new Dictionary<string, object?>
                {
                    ["Connection"] = connection, ["Address"] = address, ["PlcTag"] = symbol, ["PlcName"] = owner,
                    ["AccessMode"] = address != null && symbol == null ? "AbsoluteAccess" : "SymbolicAccess",
                });
            table.Tags.Add(Tag("Absolute", "ByIP", " qX02501 . 7 "));
            table.Tags.Add(Tag("Symbolic", "Mine", null, "\"Light_Output\"", "PLC_A"));
            table.Tags.Add(Tag("OtherPlcSameSymbol", "Other", "%Q2501.7", "Light_Output"));
            table.Tags.Add(Tag("Neighbor", "Mine", "%Q2501.6"));
            table.Tags.Add(Tag("Byte", "Mine", "%QB2501"));

            PlcIoHmiAudit Scan()
            {
                var scan = new PlcIoHmiAudit();
                scan.ScanSoftware(hmi, "Panel/Runtime", false, plcs, plc, true, symbols, true, audit);
                return scan;
            }

            var found = Scan();
            PlcInputSpan.TryParse("%Q2501.7", out var lightSpan);
            var light = new PlcInputAuditPoint { Name = "Light_Output", Table = "Outputs", Address = "%Q2501.7", Span = lightSpan };
            var report = audit.Summarize(new[] { light }, Array.Empty<string>(), true, true, hmi: found);
            var point = report["points"]!.AsArray().Single(p => p!["address"]!.ToString() == "%Q2501.7")!;
            var bindings = point["hmiBindings"]!.AsArray();
            check(found.Complete && found.Status == "FOUND" && bindings.Count == 2
                && bindings.Select(b => b!["bindingKind"]!.ToString()).SequenceEqual(new[] { "absoluteAddress", "plcSymbol" })
                && bindings.All(b => b!["tagTablePath"]!.ToString() == "Machine/Electrical/Lights"),
                "HMI audit: recursive scan resolves exact normalized addresses and symbols through the actual PLC endpoint");
            check(point["name"]!.ToString() == light.Name && point["status"]!.ToString() == "UNUSED"
                && point["references"]!.AsArray().Count == 0 && point["graphLocations"]!.AsArray().Count == 0
                && point["graphDirectUseStatus"]!.ToString() == "UNUSED" && report["unusedCount"]!.GetValue<int>() == 2
                && report["absoluteOnlyCount"]!.GetValue<int>() == 0,
                "HMI-only point remains visible without becoming a PLC or GRAPH use");

            table.Tags.Add(Tag("UnknownConnection", "Ambiguous", "%Q2501.7"));
            table.Tags.Add(Tag("UnknownSymbol", "Mine", null, "Missing"));
            table.Tags.Add(Tag("DuplicateSymbol", "Mine", null, "Duplicate"));
            table.Tags.Add(Tag("ConflictingAddress", "Mine", "%Q2501.6", "Light_Output"));
            table.Tags.Add(Tag("ConflictingOwner", "Mine", "%Q2501.7", owner: "PLC_B"));
            table.Tags.Add(new FakeAttributeHolder("UnreadableAddress", new Dictionary<string, object?>
            {
                ["Connection"] = "Mine", ["PlcTag"] = null, ["PlcName"] = null,
            }));
            var partial = Scan();
            var incomplete = audit.Summarize(Array.Empty<PlcInputAuditPoint>(), Array.Empty<string>(), true, false, hmi: partial);
            var completePlc = audit.Summarize(Array.Empty<PlcInputAuditPoint>(), Array.Empty<string>(), true, true, hmi: partial);
            var summary = partial.ToJson();
            check(!partial.Complete && summary["unresolvedBindingCount"]!.GetValue<int>() == 6
                && summary["matchedBindingCount"]!.GetValue<int>() == 3
                && summary["issues"]!.AsArray().Select(i => i!["code"]!.ToString()).ToHashSet().SetEquals(
                    new[] { "CONNECTION_UNRESOLVED", "PLC_SYMBOL_UNRESOLVED", "ADDRESS_AMBIGUOUS", "TAG_ATTRIBUTE_READ_FAILED" }),
                "HMI audit: ambiguous PLC, symbols, addresses and failed getters retain their causes and known matches");
            check(!incomplete["plcProgramComplete"]!.GetValue<bool>() && !completePlc["complete"]!.GetValue<bool>()
                && completePlc["plcProgramComplete"]!.GetValue<bool>()
                && incomplete["points"]![0]!["status"]!.ToString() == "INCOMPLETE",
                "PLC program and HMI completeness remain independent");

            table.Tags.Clear();
            check(Scan().Status == "NOT_FOUND" && new PlcIoHmiAudit().Status == "NO_SUPPORTED_HMI",
                "HMI audit distinguishes an empty supported HMI scan from an empty software inventory");
            var broken = new PlcIoHmiAudit();
            broken.ScanSoftware(new FakeThrowingNameItem(), "BrokenPanel", false, plcs, plc, true, symbols, true, audit);
            check(broken.Status == "INCOMPLETE" && broken.ToJson()["failedSoftwareCount"]!.GetValue<int>() == 1
                && broken.ToJson()["issues"]![0]!["reason"]!.ToString().Contains("underlying object is gone"),
                "HMI software identity failures appear with their original cause");

            var classicTag = new FakeAttributeHolder("ClassicLight", new Dictionary<string, object?>
            {
                ["Connection"] = new { Name = "ClassicLink" }, ["LogicalAddress"] = "%Q2501.7",
            });
            var classicTable = new FakeTagTable("Lights") { Tags = new List<object> { classicTag } };
            var classic = new
            {
                Name = "Classic",
                TagFolder = new { TagTables = new[] { classicTable }, DefaultTagTable = classicTable },
                Connections = new[] { new FakeAttributeHolder("ClassicLink",
                    new Dictionary<string, object?> { ["PartnerAddress"] = "10.0.0.1" }) },
            };
            var classicScan = new PlcIoHmiAudit();
            classicScan.ScanSoftware(classic, "Classic/Runtime", true, plcs, plc, true, symbols, true, audit);
            check(classicScan.Status == "FOUND" && classicScan.ToJson()["matchedBindingCount"]!.GetValue<int>() == 1,
                "HMI audit reads exposed Classic dynamic attributes and visits the default table once");
        }

        private static void RunClassicIoExport(Action<bool, string> check)
        {
            var plc = new PlcIoHmiAudit.PlcEndpoint { Software = "PLC_A", Path = "Station/CPU", Station = "Station" };
            var other = new PlcIoHmiAudit.PlcEndpoint { Software = "PLC_B", Path = "Remote/CPU", Station = "Remote" };
            var plcs = new[] { plc, other };
            var symbols = new[] { (Name: "Lamp:1", Address: (string?)"%Q2501.7") }
                .ToLookup(t => t.Name, t => t.Address, StringComparer.OrdinalIgnoreCase);
            var audit = new PlcIoUsageAudit(new[] { "%I4000.0", "%Q2501.7" }, true, null, false, "FB", 81, "LAD");
            var table = new FakeTagTable("Runtime tags");
            foreach (var name in new[] { "Light", "Input", "DbOnly", "Internal" })
                table.Tags.Add(new FakeAttributeHolder(name, new Dictionary<string, object?>()));
            var group = new FakeTagTableGroup("Nested", new[] { table });
            object Panel(params object[] connections) => new
            {
                Name = "Runtime",
                TagFolder = new { TagTables = Array.Empty<FakeTagTable>(), Folders = new[] { group } },
                Connections = connections,
            };
            var mappings = new Dictionary<string, Dictionary<string, string>>
            {
                ["Panel/Runtime"] = new Dictionary<string, string> { ["Link"] = "Station/CPU" },
            };
            var xml = XDocument.Parse("""
                <Document><Hmi.Tag.TagTable><ObjectList>
                  <Hmi.Tag.Tag><AttributeList><Name>Light</Name></AttributeList><LinkList>
                    <Connection TargetID="@OpenLink"><Name>Link</Name></Connection>
                    <ControllerTag TargetID="@OpenLink"><Name>"Lamp:1"</Name></ControllerTag>
                  </LinkList></Hmi.Tag.Tag>
                  <Hmi.Tag.Tag><AttributeList><Name>Input</Name><AddressAccessMode>Absolute</AddressAccessMode>
                    <LogicalAddress>%I4000.0</LogicalAddress></AttributeList><LinkList>
                    <Connection TargetID="@OpenLink"><Name>Link</Name></Connection>
                  </LinkList></Hmi.Tag.Tag>
                  <Hmi.Tag.Tag><AttributeList><Name>DbOnly</Name>
                    <LogicalAddress>"Data.Set".Slots[Selector]</LogicalAddress></AttributeList><LinkList>
                    <Connection TargetID="@OpenLink"><Name>Link</Name></Connection>
                    <ControllerTag TargetID="@OpenLink"><Name>"Data.Set".Slots[0]</Name></ControllerTag>
                  </LinkList></Hmi.Tag.Tag>
                  <Hmi.Tag.Tag><AttributeList><Name>Internal</Name></AttributeList></Hmi.Tag.Tag>
                </ObjectList></Hmi.Tag.TagTable></Document>
                """);
            var exportCalls = 0;
            XDocument Export(object candidate)
            {
                if (!ReferenceEquals(candidate, table)) throw new InvalidOperationException("Unexpected export table object.");
                exportCalls++;
                return xml;
            }

            PlcIoHmiAudit Scan(PlcIoHmiAudit scan, object panel)
            {
                scan.ScanSoftware(panel, "Panel/Runtime", true, plcs, plc, true, symbols, true, audit,
                    Export, new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "Data.Set" });
                return scan;
            }

            var found = Scan(new PlcIoHmiAudit(mappings), Panel());
            var summary = found.ToJson();
            PlcInputSpan.TryParse("%Q2501.7", out var light);
            PlcInputSpan.TryParse("%I4000.0", out var input);
            check(found.Status == "FOUND" && exportCalls == 1 && summary["tagTableCount"]!.GetValue<int>() == 1
                && summary["xmlFallbackTableCount"]!.GetValue<int>() == 1 && summary["variableCount"]!.GetValue<int>() == 4
                && found.Bindings(light).Single()!["tagTablePath"]!.ToString() == "Nested/Runtime tags"
                && found.Bindings(input).Single()!["bindingKind"]!.ToString() == "absoluteAddress",
                "HMI audit: one SimaticML export per failing Classic table, resolving Q symbols and absolute I/O through a verified partner");
            var unmapped = Scan(new PlcIoHmiAudit(), Panel());
            var conflict = Scan(new PlcIoHmiAudit(mappings), Panel(new { Name = "Link", Partner = "PLC_B", Station = "Remote" }));
            check(unmapped.Status == "INCOMPLETE" && conflict.Status == "INCOMPLETE"
                && unmapped.Bindings(light).Count == 0 && conflict.Bindings(light).Count == 0,
                "HMI audit: a missing endpoint or conflicting configured partner does not establish a binding");
            table.Tags.Add(new FakeAttributeHolder("MissingFromXml", new Dictionary<string, object?>()));
            var partial = Scan(new PlcIoHmiAudit(mappings), Panel());
            check(partial.Status == "INCOMPLETE" && partial.Bindings(light).Count == 1
                && partial.ToJson()["issues"]!.AsArray().Any(issue => issue!["code"]!.ToString() == "TAG_TABLE_XML_MISMATCH"),
                "HMI audit: a partial Classic export preserves proven bindings and reports uncovered tags");
        }

        private static void RunOutcome(Action<bool, string> check)
        {
            check(HmiDetailRead.IsSuccess(readCount: 9, failedCount: 0), "a clean read is a success");
            check(HmiDetailRead.IsSuccess(readCount: 0, failedCount: 0),
                "a genuinely empty screen is still a success (nothing failed)");
            check(!HmiDetailRead.IsSuccess(readCount: 40, failedCount: 1),
                "one failed item makes the call a failure — a caller trusting success must not file a partial inventory as complete");
            check(!HmiDetailRead.IsSuccess(readCount: 0, failedCount: 41),
                "nothing read and everything failed is never a success (ExportHmiProgram's bug)");
        }

        private enum FakeDataType { Word }

        private sealed class FakeCyclic
        {
            public FakeCyclic(string text) { Text = text; }
            public string Text { get; }
            public FakeCyclic? Parent { get; set; }
            public override string ToString() => Text;
        }

        private sealed class FakeThrowingToString
        {
            public override string ToString() => throw new InvalidOperationException("no text here");
        }

        /// <summary>Openness shape: everything is read through GetAttribute(name), unknown names throw.</summary>
        private sealed class FakeAttributeHolder
        {
            private readonly Dictionary<string, object?> _values;
            public FakeAttributeHolder(string name, Dictionary<string, object?> values)
            {
                Name = name;
                _values = values;
            }
            public string Name { get; }
            public IList<object?> GetAttributes(IEnumerable<string> names) => names.Select(GetAttribute).ToList();
            public object? GetAttribute(string name)
            {
                if (!_values.TryGetValue(name, out var v))
                    throw new InvalidOperationException($"'{name}' is not supported by type FakeAttributeHolder");
                return v;
            }
        }

        private sealed class FakePropertyOnlyItem
        {
            public string Name { get; set; } = "";
            public int Left { get; set; }
        }

        private sealed class FakeThrowingNameItem
        {
            public string Name => throw new InvalidOperationException("the underlying object is gone");
        }

        private sealed class FakeButton
        {
        }

        private sealed class FakeTagTable
        {
            public FakeTagTable(string name) { Name = name; }
            public string Name { get; }
            public List<object> Tags { get; set; } = new List<object>();
        }

        private sealed class FakeTagTableGroup
        {
            public FakeTagTableGroup(string name, IEnumerable<FakeTagTable> tables, IEnumerable<FakeTagTableGroup>? groups = null)
            {
                Name = name;
                TagTables = tables;
                Groups = groups ?? Array.Empty<FakeTagTableGroup>();
            }
            public string Name { get; }
            public IEnumerable<FakeTagTable> TagTables { get; }
            public IEnumerable<FakeTagTableGroup> Groups { get; set; }
        }

        private sealed class FakeUnifiedHmi
        {
            public FakeUnifiedHmi(IEnumerable<FakeTagTable> tables, IEnumerable<FakeTagTableGroup> groups)
            {
                TagTables = tables;
                TagTableGroups = groups;
            }
            public IEnumerable<FakeTagTable> TagTables { get; }
            public IEnumerable<FakeTagTableGroup> TagTableGroups { get; }
            public string Name => "Panel";
            public IEnumerable<object> Connections { get; set; } = Array.Empty<object>();
        }

        private sealed class FakeUnifiedHmiBrokenGroups
        {
            public FakeUnifiedHmiBrokenGroups(IEnumerable<FakeTagTable> tables) { TagTables = tables; }
            public IEnumerable<FakeTagTable> TagTables { get; }
            public IEnumerable TagTableGroups => Broken();
            private static IEnumerable Broken()
            {
                yield return new FakeTagTableGroup("Reached", Array.Empty<FakeTagTable>());
                throw new InvalidOperationException("group collection broke half way");
            }
        }

        private sealed class FakeThrowingCollectionOwner
        {
            public IEnumerable Items => Enumerate();
            private static IEnumerable Enumerate()
            {
                yield return new FakePropertyOnlyItem { Name = "First" };
                throw new InvalidOperationException("collection broke half way");
            }
        }
    }
}
