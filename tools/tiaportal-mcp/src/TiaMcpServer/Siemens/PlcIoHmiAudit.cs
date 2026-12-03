using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using TiaMcpServer.ModelContextProtocol;

namespace TiaMcpServer.Siemens
{
    internal sealed class PlcIoHmiAudit
    {
        // Connection endpoints identify a PLC before any symbol lookup.
        internal sealed class PlcEndpoint
        {
            internal string Software = "";
            internal string Path = "";
            internal string Station = "";
            internal string Cpu = "";
            internal Func<IReadOnlyCollection<string>> ReadAddresses = () => Array.Empty<string>();
            internal IReadOnlyCollection<string>? Addresses;
        }

        private static readonly StringComparer Names = StringComparer.OrdinalIgnoreCase;
        private static readonly string[] UnifiedBindingAttributes = { "Connection", "Address", "PlcTag", "PlcName", "AccessMode" };
        private static readonly Regex NonIo = new Regex(
            @"^%?(?:M(?:(?:X)?[0-9]+\s*\.\s*[0-7]|[BWD]\s*[0-9]+)|DB[0-9]+\.DB(?:X[0-9]+\.[0-7]|[BWD][0-9]+))$",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        private static readonly Regex DbMemberRoot = new Regex(
            @"\A(?:""(?<name>(?:[^""]|"""")+?)""|(?<name>[^.""\[\]]+))\.",
            RegexOptions.CultureInvariant);

        private readonly Dictionary<string, Dictionary<string, string>> _connectionMappings =
            new Dictionary<string, Dictionary<string, string>>(Names);
        private readonly Dictionary<PlcInputSpan, List<JsonObject>> _matches = new Dictionary<PlcInputSpan, List<JsonObject>>();
        private readonly JsonArray _issues = new JsonArray();
        private int _tableCount, _xmlTableCount;
        private int _softwareCount, _successfulSoftwareCount, _variableCount, _resolvedCount, _unresolvedCount, _matchCount;

        internal PlcIoHmiAudit(Dictionary<string, Dictionary<string, string>>? connectionMappings = null)
        {
            if (connectionMappings == null) return;
            foreach (var mapping in connectionMappings)
            {
                var hmi = NormalizePath(mapping.Key);
                if (hmi.Length == 0 || mapping.Value == null || mapping.Value.Count == 0)
                    throw new ArgumentException("Each HMI connection mapping needs a software path and at least one connection.");
                var connections = new Dictionary<string, string>(Names);
                foreach (var connection in mapping.Value)
                {
                    var target = NormalizePath(connection.Value);
                    if (string.IsNullOrWhiteSpace(connection.Key) || target.Length == 0)
                        throw new ArgumentException("Each HMI connection mapping needs a connection name and a PLC software path.");
                    connections.Add(connection.Key.Trim(), target);
                }
                _connectionMappings.Add(hmi, connections);
            }
        }

        private static string NormalizePath(string? path) => (path ?? "").Trim().Replace('\\', '/').Trim('/');

        internal bool Complete => _issues.Count == 0;
        internal string Status => !Complete ? "INCOMPLETE" : _softwareCount == 0 ? "NO_SUPPORTED_HMI"
            : _matchCount != 0 ? "FOUND" : "NOT_FOUND";

        internal void Issue(string code, string source, string reason)
            => _issues.Add(new JsonObject { ["code"] = code, ["source"] = source, ["reason"] = reason });

        internal void ScanSoftware(object software, string path, bool classic, IReadOnlyList<PlcEndpoint> plcs,
            PlcEndpoint? selected, bool plcInventoryComplete, ILookup<string, string?> symbols, bool symbolsComplete,
            PlcIoUsageAudit audit, Func<object, XDocument>? exportClassicTable = null, ISet<string>? plcDataBlocks = null)
        {
            _softwareCount++;
            var startIssues = _issues.Count;
            string? name;
            try
            {
                name = HmiDetailRead.GetName(software);
                if (string.IsNullOrWhiteSpace(name)) throw new InvalidOperationException("HMI software name is unavailable.");
            }
            catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
            {
                Issue("HMI_SOFTWARE_READ_FAILED", path, HmiDetailRead.Describe(ex));
                return;
            }

            var walkErrors = new List<string>();
            var tables = HmiDetailRead.EnumerateTagTablePaths(software, walkErrors);
            _tableCount += tables.Count;
            foreach (var error in walkErrors) Issue("TAG_TABLE_READ_FAILED", path, error);
            if (tables.Count == 0) Issue("TAG_TABLE_READ_FAILED", path, "No HMI tag table was accessible.");

            var connections = new Dictionary<string, List<object>>(Names);
            var connectionResults = new Dictionary<string, (PlcEndpoint? Plc, string? Error)>(Names);
            var connectionObjects = HmiDetailRead.EnumerateChildren(software, "Connections", out var connectionError);
            foreach (var connection in connectionObjects)
            {
                try
                {
                    var connectionName = HmiDetailRead.GetName(connection);
                    if (string.IsNullOrWhiteSpace(connectionName)) throw new InvalidOperationException("Connection name is unavailable.");
                    if (!connections.TryGetValue(connectionName!, out var entries))
                        connections.Add(connectionName!, entries = new List<object>());
                    entries.Add(connection);
                }
                catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
                {
                    Issue("CONNECTION_READ_FAILED", path, HmiDetailRead.Describe(ex));
                    connections.Clear();
                    connectionError ??= "Connection inventory contains an unreadable connection.";
                    break;
                }
            }
            if (connectionError != null) Issue("CONNECTION_READ_FAILED", path, connectionError);
            _connectionMappings.TryGetValue(NormalizePath(path), out var configuredConnections);

            foreach (var (table, group) in tables)
            {
                string tablePath;
                try
                {
                    var tableName = HmiDetailRead.GetName(table);
                    if (string.IsNullOrWhiteSpace(tableName)) throw new InvalidOperationException("Tag table name is unavailable.");
                    tablePath = group.Length == 0 ? tableName! : group + "/" + tableName;
                }
                catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
                {
                    Issue("TAG_TABLE_READ_FAILED", path + "/" + group, HmiDetailRead.Describe(ex));
                    continue;
                }

                var tags = HmiDetailRead.EnumerateChildren(table, "Tags", out var tagError);
                if (tagError != null) Issue("TAG_TABLE_READ_FAILED", path + "/" + tablePath, tagError);
                var seenTags = new HashSet<string>(Names);
                Dictionary<string, Dictionary<string, object?>>? exported = null;
                var attemptedExport = false;
                foreach (var tag in tags)
                {
                    var source = path + "/" + tablePath;
                    try
                    {
                        var tagName = HmiDetailRead.GetName(tag);
                        if (string.IsNullOrWhiteSpace(tagName)) throw new InvalidOperationException("HMI tag name is unavailable.");
                        _variableCount++;
                        source += "/" + tagName;
                        seenTags.Add(tagName!);
                        var hasExportedTag = exported != null && exported.ContainsKey(tagName!);
                        var binding = ReadBinding(hasExportedTag ? exported![tagName!] : tag, classic);
                        if (binding.Error != null && classic && !attemptedExport && exportClassicTable != null)
                        {
                            attemptedExport = true;
                            try
                            {
                                exported = ReadClassicTagTable(exportClassicTable(table));
                                _xmlTableCount++;
                                if (exported.TryGetValue(tagName!, out var attributes))
                                    binding = ReadBinding(attributes, classic);
                            }
                            catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
                            {
                                Issue("TAG_TABLE_EXPORT_FAILED", path + "/" + tablePath, HmiDetailRead.Describe(ex));
                            }
                        }
                        var (connection, address, symbol, plcName, accessMode, readError) = binding;
                        if (readError != null)
                        {
                            Unresolved("TAG_ATTRIBUTE_READ_FAILED", source, readError);
                            continue;
                        }
                        if (IsInternal(connection)) continue;
                        if (connection == null && address == null && symbol == null) continue;
                        if (connection == null)
                        {
                            Unresolved("CONNECTION_UNRESOLVED", source, "External tag has no configured connection.");
                            continue;
                        }
                        if (!connectionResults.TryGetValue(connection, out var endpoint))
                        {
                            try
                            {
                                endpoint = connectionError != null || !plcInventoryComplete || selected == null
                                    ? (null, "The HMI connection or PLC inventory is incomplete.")
                                    : ReadEndpoint(connection, connections, classic ? configuredConnections : null, plcs, classic);
                            }
                            catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
                            {
                                endpoint = (null, HmiDetailRead.Describe(ex));
                            }
                            connectionResults.Add(connection, endpoint);
                        }
                        if (endpoint.Plc == null || plcName != null && !MatchesName(endpoint.Plc, plcName))
                        {
                            Unresolved("CONNECTION_UNRESOLVED", source,
                                endpoint.Error ?? $"Tag PLC '{plcName}' disagrees with connection '{connection}'.");
                            continue;
                        }
                        if (endpoint.Plc != selected) continue;

                        var absolute = PlcInputSpan.TryParse(address, out var span);
                        var mode = "absoluteAddress";
                        if ((Names.Equals(accessMode, "SymbolicAccess") || Names.Equals(accessMode, "Symbolic")) && symbol == null)
                        {
                            Unresolved("PLC_SYMBOL_UNRESOLVED", source, "Symbolic access has no PLC symbol.");
                            continue;
                        }
                        if (symbol != null && !Names.Equals(accessMode, "AbsoluteAccess") && !Names.Equals(accessMode, "Absolute"))
                        {
                            mode = "plcSymbol";
                            // Siemens quotes a whole tag name when it contains special characters.
                            var lookup = symbol.Length >= 2 && symbol[0] == '"' && symbol[symbol.Length - 1] == '"'
                                ? symbol.Substring(1, symbol.Length - 2).Replace("\"\"", "\"") : symbol;
                            var candidates = symbols[lookup].ToArray();
                            if (classic && symbolsComplete && candidates.Length == 0 && !absolute
                                && IsKnownDbMember(symbol, address, symbols, plcDataBlocks)) continue;
                            if (!symbolsComplete || candidates.Length != 1 || candidates[0] == null
                                || !PlcIoUsageAudit.NativeSymbolMatches(symbol, new[] { lookup }))
                            {
                                Unresolved("PLC_SYMBOL_UNRESOLVED", source, $"PLC symbol '{symbol}' has no unique readable logical address.");
                                continue;
                            }
                            var logical = candidates[0]!;
                            var symbolicIo = PlcInputSpan.TryParse(logical, out var symbolic);
                            if ((absolute && (!symbolicIo || !span.Equals(symbolic)))
                                || (symbolicIo && address != null && NonIo.IsMatch(address)))
                            {
                                Unresolved("ADDRESS_AMBIGUOUS", source, $"Address '{address}' disagrees with '{symbol}' at '{logical}'.");
                                continue;
                            }
                            if (!absolute && PlcInputSpan.LooksLikeIoAddress(address))
                            {
                                Unresolved("ADDRESS_UNRESOLVED", source, $"HMI address '{address}' could not be parsed.");
                                continue;
                            }
                            absolute = symbolicIo;
                            span = symbolic;
                            if (!absolute && NonIo.IsMatch(logical)) continue;
                        }
                        else if (!absolute && address != null && NonIo.IsMatch(address)) continue;

                        if (!absolute)
                        {
                            Unresolved("ADDRESS_UNRESOLVED", source, $"No supported PLC address could be read for '{symbol ?? address ?? connection}'.");
                            continue;
                        }
                        _resolvedCount++;
                        if (!audit.InRange(span)) continue;

                        if (!_matches.TryGetValue(span, out var matches))
                            _matches.Add(span, matches = new List<JsonObject>());
                        matches.Add(new JsonObject
                        {
                            ["hmiSoftware"] = name, ["hmiSoftwarePath"] = path, ["tagTablePath"] = tablePath,
                            ["tagName"] = tagName, ["connection"] = connection, ["plcName"] = plcName,
                            ["plcTag"] = symbol, ["address"] = address, ["resolvedAddress"] = span.Canonical,
                            ["bindingKind"] = mode,
                        });
                        _matchCount++;
                    }
                    catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
                    {
                        Unresolved("TAG_ATTRIBUTE_READ_FAILED", source, HmiDetailRead.Describe(ex));
                    }
                }
                if (exported != null && !seenTags.SetEquals(exported.Keys))
                    Issue("TAG_TABLE_XML_MISMATCH", path + "/" + tablePath, "The exported tag names differ from the enumerated tag names.");
            }

            if (_issues.Count == startIssues) _successfulSoftwareCount++;
        }

        private static bool IsInternal(string? connection) => Names.Equals(connection, "Internal") || Names.Equals(connection, "<Internal>")
            || connection is "内部" or "<内部>";

        private static (string? Connection, string? Address, string? Symbol, string? PlcName, string? AccessMode, string? Error)
            ReadBinding(object tag, bool classic)
        {
            var attributes = classic ? tag : (object?)HmiDetailRead.ReadAttributes(tag, UnifiedBindingAttributes) ?? tag;
            var connection = ReadText(attributes, out var connectionError, "Connection");
            if (connectionError != null || IsInternal(connection)) return (connection, null, null, null, null, connectionError);
            var address = classic ? ReadText(attributes, out var addressError, "LogicalAddress", "Address")
                : ReadText(attributes, out addressError, "Address");
            var symbol = classic ? ReadText(attributes, out var symbolError, "ControllerTag", "PlcTag")
                : ReadText(attributes, out symbolError, "PlcTag");
            var plcName = ReadText(attributes, out var plcNameError, "PlcName");
            var accessMode = classic ? ReadText(attributes, out var accessError, "AddressAccessMode", "AccessMode")
                : ReadText(attributes, out accessError, "AccessMode");
            var failed = classic ? addressError != null && symbol == null || symbolError != null && address == null
                : addressError != null || symbolError != null || plcNameError != null || accessError != null;
            return (connection, address, symbol, plcName, accessMode, failed ? string.Join("; ",
                new[] { addressError, symbolError, classic ? null : plcNameError, classic ? null : accessError }.Where(e => e != null)) : null);
        }

        private static Dictionary<string, Dictionary<string, object?>> ReadClassicTagTable(XDocument document)
        {
            var objects = document.Root?.Element("Hmi.Tag.TagTable")?.Element("ObjectList")
                ?? throw new InvalidOperationException("SimaticML tag table or object list is missing.");
            var tags = new Dictionary<string, Dictionary<string, object?>>(Names);
            foreach (var tag in objects.Elements("Hmi.Tag.Tag"))
            {
                var attributes = tag.Element("AttributeList");
                var name = attributes?.Element("Name")?.Value;
                if (string.IsNullOrWhiteSpace(name)) throw new InvalidOperationException("An exported HMI tag has no name.");
                var links = tag.Element("LinkList");
                var binding = new Dictionary<string, object?>
                {
                    ["LogicalAddress"] = attributes?.Element("LogicalAddress")?.Value,
                    ["AddressAccessMode"] = attributes?.Element("AddressAccessMode")?.Value
                        ?? (links?.Element("ControllerTag") == null ? null : "Symbolic"),
                };
                foreach (var key in new[] { "Connection", "ControllerTag" })
                {
                    var link = links?.Element(key);
                    var value = link?.Element("Name")?.Value;
                    if (link == null || !string.IsNullOrWhiteSpace(value)) binding.Add(key, value);
                }
                tags.Add(name!, binding);
            }
            return tags;
        }

        private static bool IsKnownDbMember(string symbol, string? address, ILookup<string, string?> symbols, ISet<string>? dataBlocks)
        {
            var root = DbMemberRoot.Match(symbol).Groups["name"].Value.Replace("\"\"", "\"");
            return dataBlocks?.Contains(root) == true && !symbols.Contains(root)
                && (address == null || NonIo.IsMatch(address)
                    || Names.Equals(root, DbMemberRoot.Match(address).Groups["name"].Value.Replace("\"\"", "\"")));
        }

        private void Unresolved(string code, string source, string reason)
        {
            _unresolvedCount++;
            Issue(code, source, reason);
        }

        private static string? ReadText(object target, out string? error, params string[] names)
        {
            error = null;
            var read = false;
            foreach (var name in names)
            {
                string? reason = null;
                var available = target is Dictionary<string, object?> attributes
                    ? attributes.TryGetValue(name, out var value)
                    : HmiDetailRead.TryReadAttribute(target, name, out value, out reason, preferProperty: true);
                if (!available)
                {
                    error ??= $"{name}: {reason ?? "attribute is unavailable"}";
                    continue;
                }
                read = true;
                if (value == null) continue;
                var text = value switch { string str => str, Enum mode => mode.ToString(), _ => HmiDetailRead.GetName(value) };
                if (text == null) { read = false; error = $"{name}: unsupported value type '{value.GetType().Name}'"; }
                else if (!string.IsNullOrWhiteSpace(text)) { error = null; return text!.Trim(); }
            }
            if (read) error = null;
            return null;
        }

        private static bool MatchesName(PlcEndpoint plc, string name)
            => Names.Equals(plc.Software, name) || Names.Equals(plc.Cpu, name) || Names.Equals(plc.Station, name);

        private static (PlcEndpoint? Plc, string? Error) ReadEndpoint(string name, Dictionary<string, List<object>> connections,
            Dictionary<string, string>? mappings, IReadOnlyList<PlcEndpoint> plcs, bool classic)
        {
            (PlcEndpoint? Plc, string? Error) native = (null, $"Connection '{name}' is missing.");
            var canUseMapping = true;
            if (connections.TryGetValue(name, out var entries))
            {
                if (entries.Count != 1) return (null, $"Connection '{name}' is ambiguous.");
                native = ResolveConnection(entries[0], plcs, classic, out canUseMapping);
            }
            if (mappings == null || !mappings.TryGetValue(name, out var path)) return native;
            if (native.Plc == null && !canUseMapping) return native;
            var targets = plcs.Where(plc => Names.Equals(plc.Path, path) || Names.Equals(plc.Software, path)).ToArray();
            if (targets.Length != 1) return (null, $"Mapped PLC software '{path}' matches {targets.Length} endpoints.");
            return native.Plc == null || native.Plc == targets[0] ? (targets[0], null)
                : (null, $"Mapped PLC software '{path}' disagrees with the project connection '{name}'.");
        }

        private static (PlcEndpoint? Plc, string? Error) ResolveConnection(object connection, IReadOnlyList<PlcEndpoint> plcs,
            bool classic, out bool canUseMapping)
        {
            canUseMapping = false;
            var partner = ReadText(connection, out var partnerError, "Partner");
            var station = ReadText(connection, out var stationError, "Station");
            if (!classic && (partnerError != null || stationError != null))
                return (null, partnerError ?? stationError);
            var candidates = plcs.AsEnumerable();
            if (partner != null)
                candidates = candidates.Where(plc => MatchesName(plc, partner));
            if (station != null)
                candidates = candidates.Where(plc => Names.Equals(plc.Station, station));
            if (partner == null && station == null)
            {
                var initial = ReadText(connection, out var initialError, "InitialAddress");
                var peers = HmiConnectionSpec.ParseInitialAddress(initial)
                    .Where(pair => Names.Equals(pair.Key, "PlcAddress")).ToArray();
                if (peers.Length > 1) return (null, "Connection contains multiple PlcAddress values.");
                var host = peers.Length == 1 ? peers[0].Value : null;
                if (classic && host == null)
                    host = ReadText(connection, out initialError, "PartnerAddress");
                if (!IPAddress.TryParse(host, out var ip) || ip.AddressFamily != System.Net.Sockets.AddressFamily.InterNetwork
                    || ip.Equals(IPAddress.Any) || IPAddress.IsLoopback(ip))
                {
                    canUseMapping = classic && host == null;
                    return (null, initialError ?? partnerError ?? "Connection exposes no identifiable PLC partner or IPv4 endpoint.");
                }
                candidates = candidates.Where(plc => (plc.Addresses ??= plc.ReadAddresses()).Contains(ip.ToString(), Names));
            }
            var hits = candidates.ToArray();
            return hits.Length == 1 ? (hits[0], null) : (null, $"Connection matches {hits.Length} PLC endpoints.");
        }

        internal IEnumerable<PlcInputSpan> MatchedSpans => _matches.Keys;

        internal JsonArray Bindings(PlcInputSpan span) => _matches.TryGetValue(span, out var matches)
            ? new JsonArray(matches.Select(match => match.DeepClone()).ToArray()) : new JsonArray();

        internal JsonObject ToJson() => new JsonObject
        {
            ["status"] = Status, ["complete"] = Complete,
            ["softwareCount"] = _softwareCount, ["successfulSoftwareCount"] = _successfulSoftwareCount,
            ["failedSoftwareCount"] = _softwareCount - _successfulSoftwareCount, ["tagTableCount"] = _tableCount,
            ["xmlFallbackTableCount"] = _xmlTableCount, ["variableCount"] = _variableCount,
            ["resolvedBindingCount"] = _resolvedCount, ["unresolvedBindingCount"] = _unresolvedCount,
            ["matchedBindingCount"] = _matchCount, ["issues"] = _issues.DeepClone(),
        };
    }
}
