using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using TiaMcpServer.ModelContextProtocol;

namespace TiaMcpServer.Siemens
{
    internal sealed class PlcIoHmiAudit
    {
        // Connection endpoints identify a PLC before any symbol lookup.
        internal sealed class PlcEndpoint
        {
            internal string Software = "";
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

        private readonly Dictionary<PlcInputSpan, List<JsonObject>> _matches = new Dictionary<PlcInputSpan, List<JsonObject>>();
        private readonly JsonArray _issues = new JsonArray();
        private int _softwareCount, _successfulSoftwareCount, _variableCount, _resolvedCount, _unresolvedCount, _matchCount;

        internal bool Complete => _issues.Count == 0;
        internal string Status => !Complete ? "INCOMPLETE" : _softwareCount == 0 ? "NO_SUPPORTED_HMI"
            : _matchCount != 0 ? "FOUND" : "NOT_FOUND";

        internal void Issue(string code, string source, string reason)
            => _issues.Add(new JsonObject { ["code"] = code, ["source"] = source, ["reason"] = reason });

        internal void ScanSoftware(object software, string path, bool classic, IReadOnlyList<PlcEndpoint> plcs,
            PlcEndpoint? selected, bool plcInventoryComplete, ILookup<string, string?> symbols, bool symbolsComplete,
            PlcIoUsageAudit audit)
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
                foreach (var tag in tags)
                {
                    var source = path + "/" + tablePath;
                    try
                    {
                        var tagName = HmiDetailRead.GetName(tag);
                        if (string.IsNullOrWhiteSpace(tagName)) throw new InvalidOperationException("HMI tag name is unavailable.");
                        _variableCount++;
                        source += "/" + tagName;
                        var attributes = classic ? tag : (object?)HmiDetailRead.ReadAttributes(tag, UnifiedBindingAttributes) ?? tag;
                        var connection = ReadText(attributes, out var readError, "Connection");
                        if (readError != null)
                        {
                            Unresolved("TAG_ATTRIBUTE_READ_FAILED", source, readError);
                            continue;
                        }
                        if (Names.Equals(connection, "Internal") || Names.Equals(connection, "<Internal>")
                            || connection is "内部" or "<内部>") continue;

                        var address = classic
                            ? ReadText(attributes, out var addressError, "LogicalAddress", "Address")
                            : ReadText(attributes, out addressError, "Address");
                        var symbol = classic
                            ? ReadText(attributes, out var symbolError, "ControllerTag", "PlcTag")
                            : ReadText(attributes, out symbolError, "PlcTag");
                        var plcName = ReadText(attributes, out var plcNameError, "PlcName");
                        string? accessError = null;
                        var accessMode = classic ? null : ReadText(attributes, out accessError, "AccessMode");
                        if ((!classic && (addressError != null || symbolError != null || plcNameError != null || accessError != null))
                            || (classic && (addressError != null && symbol == null || symbolError != null && address == null)))
                        {
                            Unresolved("TAG_ATTRIBUTE_READ_FAILED", source, string.Join("; ",
                                new[] { addressError, symbolError, classic ? null : plcNameError, accessError }.Where(e => e != null)));
                            continue;
                        }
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
                                    : connections.TryGetValue(connection, out var entries) && entries.Count == 1
                                        ? ResolveConnection(entries[0], plcs, classic)
                                        : (null, $"Connection '{connection}' is missing or ambiguous.");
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
                        if (Names.Equals(accessMode, "SymbolicAccess") && symbol == null)
                        {
                            Unresolved("PLC_SYMBOL_UNRESOLVED", source, "Symbolic access has no PLC symbol.");
                            continue;
                        }
                        if (symbol != null && !Names.Equals(accessMode, "AbsoluteAccess"))
                        {
                            mode = "plcSymbol";
                            // Siemens quotes a whole tag name when it contains special characters.
                            var lookup = symbol.Length >= 2 && symbol[0] == '"' && symbol[symbol.Length - 1] == '"'
                                ? symbol.Substring(1, symbol.Length - 2).Replace("\"\"", "\"") : symbol;
                            var candidates = symbols[lookup].ToArray();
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
            }

            if (_issues.Count == startIssues) _successfulSoftwareCount++;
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

        private static (PlcEndpoint?, string?) ResolveConnection(object connection, IReadOnlyList<PlcEndpoint> plcs, bool classic)
        {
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
                    return (null, initialError ?? partnerError ?? "Connection exposes no identifiable PLC partner or IPv4 endpoint.");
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
            ["failedSoftwareCount"] = _softwareCount - _successfulSoftwareCount, ["variableCount"] = _variableCount,
            ["resolvedBindingCount"] = _resolvedCount, ["unresolvedBindingCount"] = _unresolvedCount,
            ["matchedBindingCount"] = _matchCount, ["issues"] = _issues.DeepClone(),
        };
    }
}
