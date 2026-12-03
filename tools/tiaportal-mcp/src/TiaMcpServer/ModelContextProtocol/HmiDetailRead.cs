using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;

namespace TiaMcpServer.ModelContextProtocol
{
    /// <summary>One HMI tag or screen item with the attribute values that were asked for.</summary>
    public sealed class HmiDetailItem
    {
        public string Name { get; set; } = "";
        /// <summary>Tag table name (tags) or screen name (screen items).</summary>
        public string Container { get; set; } = "";
        /// <summary>CLR type name, e.g. HmiButton / HmiIOField. Null for tags.</summary>
        public string? Type { get; set; }
        public Dictionary<string, object?> Attributes { get; set; } = new Dictionary<string, object?>();
    }

    /// <summary>An object that could not be read. Never dropped silently.</summary>
    public sealed class HmiDetailFailure
    {
        public string Name { get; set; } = "";
        public string Container { get; set; } = "";
        public string Reason { get; set; } = "";
    }

    /// <summary>
    /// Reads attribute VALUES off Openness objects (HMI tags, screen items) by reflection.
    ///
    /// Before this, the server could list their names and describe their API shape, but a value
    /// could only be fetched one attribute per call through the InvokeObject reflection bridge —
    /// thousands of round trips for one project, over a tool that can also write.
    ///
    /// Zero-dependency on purpose (same reason as HmiScreenWalk): the offline suite feeds it fake
    /// object graphs, which is impossible inside the Siemens.Engineering-bound Portal files.
    /// </summary>
    internal static class HmiDetailRead
    {
        /// <summary>Where a tag points and how it is read. Order is the order of the response.</summary>
        public static readonly string[] DefaultTagAttributes =
        {
            "Name", "DataType", "HmiDataType", "Connection", "Address", "PlcTag", "PlcName", "AcquisitionCycle"
        };

        /// <summary>Where a screen item sits and whether it is shown at all.</summary>
        public static readonly string[] DefaultScreenItemAttributes =
        {
            "Name", "Left", "Top", "Width", "Height", "Visible", "Enabled"
        };

        private static readonly string[] TagTableCollectionProperties = { "TagTables", "HmiTagTables", "Tables" };
        private static readonly string[] TagTableGroupProperties = { "TagTableGroups", "Groups", "Folders" };
        private static readonly string[] TagTableRootProperties =
        {
            "TagTableFolder", "TagFolder", "HmiTagTableFolder", "HmiTagFolder", "TagTableGroup", "HmiTagTableGroup"
        };

        /// <summary>
        /// Caller list wins, empty falls back to <paramref name="defaults"/>. Trimmed, de-duplicated
        /// case-insensitively, order preserved — the response columns follow this list.
        /// </summary>
        public static List<string> ParseAttributes(string? csv, IReadOnlyList<string> defaults)
        {
            var result = new List<string>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            if (!string.IsNullOrWhiteSpace(csv))
            {
                foreach (var raw in csv!.Split(','))
                {
                    var name = raw.Trim();
                    if (name.Length == 0) continue;
                    if (seen.Add(name)) result.Add(name);
                }
            }

            if (result.Count > 0) return result;

            foreach (var name in defaults)
            {
                if (seen.Add(name)) result.Add(name);
            }
            return result;
        }

        /// <summary>
        /// Everything that is not a JSON primitive becomes a string.
        ///
        /// Not cosmetic: a MultilingualText (Text, ToolTipText, DisplayName) carries
        /// Items[].Language.Culture.Parent.Parent… and System.Text.Json aborts the WHOLE response
        /// with "a possible object cycle was detected" at depth 64. One exotic attribute must not
        /// be able to sink a 200-item inventory.
        /// </summary>
        public static object? Normalize(object? value)
        {
            if (value == null) return null;

            switch (value)
            {
                case string s: return s;
                case bool b: return b;
                case byte v: return (int)v;
                case sbyte v: return (int)v;
                case short v: return (int)v;
                case ushort v: return (int)v;
                case int v: return v;
                case uint v: return (long)v;
                case long v: return v;
                case ulong v: return v <= long.MaxValue ? (object)(long)v : v.ToString();
                case float v: return (double)v;
                case double v: return v;
                case decimal v: return v;
            }

            try
            {
                return value.ToString() ?? value.GetType().Name;
            }
            catch (Exception ex)
            {
                // A property getter that throws is still a fact about the object; say so instead of
                // failing the item.
                return $"<unreadable: {ex.GetType().Name}>";
            }
        }

        /// <summary>
        /// Reads every requested attribute off one object.
        ///
        /// An attribute this type does not have blanks that ONE value (null) — Openness throws for
        /// unsupported names, and a missing property is not a reason to lose the other seven.
        /// An object that cannot even be named is a failure: the caller gets it in Failed[].
        /// </summary>
        public static bool TryReadItem(object target, string container, IReadOnlyList<string> attributes,
            out HmiDetailItem? item, out string? failureReason, ISet<string>? readableAttributes = null)
        {
            item = null;
            failureReason = null;

            if (target == null)
            {
                failureReason = "object is null";
                return false;
            }

            string? name;
            try
            {
                name = GetName(target);
            }
            catch (Exception ex)
            {
                failureReason = Describe(ex);
                return false;
            }

            if (string.IsNullOrWhiteSpace(name))
            {
                failureReason = "name could not be read";
                return false;
            }

            var read = new HmiDetailItem
            {
                Name = name!,
                Container = container ?? "",
                Type = TypeSuffix(target)
            };

            foreach (var attribute in attributes)
            {
                if (TryReadAttribute(target, attribute, out var value))
                    readableAttributes?.Add(attribute);
                read.Attributes[attribute] = Normalize(value);
            }

            item = read;
            return true;
        }

        /// <summary>
        /// Openness answers through GetAttribute(name); plain CLR properties are the fallback so the
        /// same reader works on objects that expose only properties. Unreadable = null.
        /// </summary>
        public static object? ReadAttribute(object target, string attributeName)
        {
            TryReadAttribute(target, attributeName, out var value);
            return value;
        }

        internal static Dictionary<string, object?>? ReadAttributes(object target, string[] names)
        {
            var method = target.GetType().GetMethod("GetAttributes", new[] { typeof(IEnumerable<string>) });
            if (method == null) return null;
            try
            {
                if (method.Invoke(target, new object[] { names }) is IList<object?> values && values.Count == names.Length)
                {
                    var result = new Dictionary<string, object?>(names.Length, StringComparer.Ordinal);
                    for (var i = 0; i < names.Length; i++) result.Add(names[i], values[i]);
                    return result;
                }
            }
            catch (Exception ex) when (!PortalFailureClassifier.IsPortalProcessLost(ex))
            {
                // A failed batch cannot identify the broken attribute, so the caller reads it individually.
            }
            return null;
        }

        /// <summary>
        /// Like <see cref="ReadAttribute"/>, but says whether the object HAS the attribute: a value
        /// of null and "no such attribute" (a typo such as 'Adress') must not look the same.
        /// </summary>
        public static bool TryReadAttribute(object target, string attributeName, out object? value)
            => TryReadAttribute(target, attributeName, out value, out _);

        internal static bool TryReadAttribute(object target, string attributeName, out object? value, out string? error,
            bool preferProperty = false)
        {
            value = null;
            error = null;
            try
            {
                var prop = target.GetType().GetProperty(attributeName, BindingFlags.Public | BindingFlags.Instance);
                if (preferProperty && prop != null)
                {
                    value = prop.GetValue(target);
                    return true;
                }
                var getAttribute = target.GetType().GetMethod("GetAttribute", new[] { typeof(string) });
                if (getAttribute != null)
                {
                    try
                    {
                        value = getAttribute.Invoke(target, new object[] { attributeName });
                        return true;
                    }
                    catch (Exception ex)
                    {
                        error = Describe(ex);
                    }
                }

                if (prop == null) return false;
                value = prop.GetValue(target);
                error = null;
                return true;
            }
            catch (Exception ex)
            {
                error = Describe(ex);
                return false;
            }
        }

        /// <summary>
        /// All tag tables of an HMI software, including the ones filed in a TagTableGroup — the tag
        /// counterpart of the screen-group walk in HmiScreenWalk (PR #41). Depth-first, cycle-safe.
        /// </summary>
        /// <param name="errors">Receives every group/table collection that broke off half way, so a
        /// partial list is never reported as the complete one.</param>
        public static List<object> EnumerateTagTables(object hmiSoftware, List<string>? errors = null)
            => EnumerateTagTablePaths(hmiSoftware, errors).ConvertAll(entry => entry.Table);

        internal static List<(object Table, string Group)> EnumerateTagTablePaths(object hmiSoftware, List<string>? errors)
        {
            var result = new List<(object Table, string Group)>();
            if (hmiSoftware == null) return result;

            var visited = new HashSet<object>(ReferenceComparer.Instance);
            var pending = new Stack<(object Container, string Group)>();

            foreach (var root in TagRoots(hmiSoftware, errors))
            {
                pending.Push((root, ""));
            }

            var ordered = new List<(object Container, string Group)>();
            while (pending.Count > 0)
            {
                var (container, path) = pending.Pop();
                if (!visited.Add(container)) continue;
                ordered.Add((container, path));

                var children = new List<(object Container, string Group)>();
                foreach (var propName in TagTableGroupProperties)
                {
                    if (GetProperty(container, propName, errors) is IEnumerable groups && !(groups is string))
                    {
                        try
                        {
                            foreach (var group in groups)
                            {
                                if (group != null)
                                {
                                    string? name = null;
                                    try { name = GetName(group); }
                                    catch (Exception ex) { errors?.Add($"reading group name in '{path}' failed: {Describe(ex)}"); }
                                    if (string.IsNullOrWhiteSpace(name)) errors?.Add($"unnamed HMI tag group in '{path}'");
                                    children.Add((group, (path.Length == 0 ? "" : path + "/") + (name ?? "?")));
                                }
                            }
                        }
                        catch (Exception ex)
                        {
                            // keep what the walk already reached, but say that it is incomplete
                            errors?.Add($"enumerating '{propName}' of '{GetNameSafe(container)}' failed: {Describe(ex)}");
                        }
                    }
                }
                for (var i = children.Count - 1; i >= 0; i--) pending.Push(children[i]);
            }

            var seenTables = new HashSet<object>();
            foreach (var (container, path) in ordered)
            {
                foreach (var propName in TagTableCollectionProperties)
                {
                    if (!(GetProperty(container, propName, errors) is IEnumerable tables) || tables is string) continue;
                    try
                    {
                        foreach (var table in tables)
                        {
                            if (table != null && seenTables.Add(table)) result.Add((table, path));
                        }
                    }
                    catch (Exception ex)
                    {
                        errors?.Add($"enumerating '{propName}' of '{GetNameSafe(container)}' failed: {Describe(ex)}");
                    }
                    break;   // first collection that exists on this container wins
                }
                var defaultTable = GetProperty(container, "DefaultTagTable", errors);
                if (defaultTable != null && seenTables.Add(defaultTable)) result.Add((defaultTable, path));
            }

            return result;
        }

        /// <summary>One tag table by name (case-insensitive), groups included. Null when absent.</summary>
        public static object? FindTagTable(object hmiSoftware, string tableName)
        {
            if (hmiSoftware == null || string.IsNullOrWhiteSpace(tableName)) return null;

            foreach (var table in EnumerateTagTables(hmiSoftware))
            {
                if (string.Equals(GetName(table), tableName.Trim(), StringComparison.OrdinalIgnoreCase))
                    return table;
            }
            return null;
        }

        /// <summary>
        /// Items of one collection property. A property that does not exist, is not a collection, or
        /// breaks half way through is reported in <paramref name="error"/> — "read nothing" and
        /// "there is nothing" must not look the same.
        /// </summary>
        public static List<object> EnumerateChildren(object owner, string propertyName, out string? error)
        {
            error = null;
            var result = new List<object>();

            if (owner == null)
            {
                error = "owner object is null";
                return result;
            }

            object? collection;
            try
            {
                collection = owner.GetType().GetProperty(propertyName, BindingFlags.Public | BindingFlags.Instance)?.GetValue(owner);
            }
            catch (Exception ex)
            {
                error = $"reading '{propertyName}' failed: {Describe(ex)}";
                return result;
            }

            if (collection == null)
            {
                error = $"'{propertyName}' not found on {owner.GetType().Name}";
                return result;
            }

            if (!(collection is IEnumerable enumerable) || collection is string)
            {
                error = $"'{propertyName}' on {owner.GetType().Name} is not a collection";
                return result;
            }

            try
            {
                foreach (var item in enumerable)
                {
                    if (item != null) result.Add(item);
                }
            }
            catch (Exception ex)
            {
                error = $"enumeration of '{propertyName}' stopped after {result.Count} item(s): {Describe(ex)}";
            }

            return result;
        }

        /// <summary>CLR type name, e.g. HmiButton — what tells a button from a label.</summary>
        public static string? TypeSuffix(object? target) => target?.GetType().Name;

        /// <summary>Name of an Openness object, or null when it has none. Throws only if the getter does.</summary>
        public static string? GetName(object? target)
        {
            if (target == null) return null;
            var prop = target.GetType().GetProperty("Name", BindingFlags.Public | BindingFlags.Instance);
            if (prop == null) return null;
            return prop.GetValue(target)?.ToString();
        }

        /// <summary>Requested attributes that no object in the result had. With at least one object
        /// read, that is almost always a misspelt name, and an all-null column must not pass for data.</summary>
        public static List<string> UnreadableAttributes(IReadOnlyList<string> requested, ISet<string> readable, int itemCount)
        {
            var result = new List<string>();
            if (itemCount == 0) return result;
            foreach (var a in requested)
                if (!readable.Contains(a)) result.Add(a);
            return result;
        }

        public static string UnreadableNote(IReadOnlyCollection<string> unreadable)
            => unreadable.Count == 0
                ? ""
                : $". No object has attribute(s) {string.Join(", ", unreadable)} - check the spelling; those columns are null throughout.";

        private static string GetNameSafe(object? target)
        {
            try { return GetName(target) ?? target?.GetType().Name ?? "?"; }
            catch { return target?.GetType().Name ?? "?"; }
        }

        /// <summary>
        /// Success means: nothing failed. Reading 40 of 41 is not a success — a caller that trusts
        /// the flag would file a partial inventory as a complete one (the bug ExportHmiProgram and
        /// ExportAlarmClasses both have today).
        /// </summary>
        public static bool IsSuccess(int readCount, int failedCount) => failedCount == 0;

        private static IEnumerable<object> TagRoots(object hmiSoftware, List<string>? errors)
        {
            yield return hmiSoftware;

            foreach (var propName in TagTableRootProperties)
            {
                var folder = GetProperty(hmiSoftware, propName, errors);
                if (folder != null) yield return folder;
            }
        }

        private static object? GetProperty(object obj, string name, List<string>? errors)
        {
            try
            {
                return obj.GetType().GetProperty(name, BindingFlags.Public | BindingFlags.Instance)?.GetValue(obj);
            }
            catch (Exception ex)
            {
                errors?.Add($"reading '{name}' of '{GetNameSafe(obj)}' failed: {Describe(ex)}");
                return null;
            }
        }

        internal static string Describe(Exception ex)
        {
            var inner = ex is TargetInvocationException tie && tie.InnerException != null ? tie.InnerException : ex;
            return $"{inner.GetType().Name}: {inner.Message}";
        }

        private sealed class ReferenceComparer : IEqualityComparer<object>
        {
            public static readonly ReferenceComparer Instance = new ReferenceComparer();
            public new bool Equals(object? x, object? y) => ReferenceEquals(x, y);
            public int GetHashCode(object obj) => RuntimeHelpers.GetHashCode(obj);
        }
    }
}
