using System.Buffers.Binary;
using System.Collections.Generic;
using System.Globalization;
using System.IO.Compression;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using K4os.Compression.LZ4;
using Rasm.Imaging;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record UsdValue {
    internal sealed record Number(double Amount) : UsdValue;

    internal sealed record Text(string Content) : UsdValue;

    internal sealed record Asset(string Location) : UsdValue;

    internal sealed record Path(string Target) : UsdValue;

    internal sealed record Tuple(Seq<double> Lanes) : UsdValue;

    internal sealed record List(Seq<UsdValue> Items) : UsdValue;

    internal sealed record Dictionary(Seq<(string Type, string Key, UsdValue Value)> Entries) : UsdValue;

    internal sealed record Unread : UsdValue;

    internal static UsdValue Of(params ReadOnlySpan<float> amounts) => amounts is [var single] ? new Number(single) : new Tuple(toSeq(amounts.ToArray()).Map(static amount => (double)amount).Strict());

    internal Option<string> Word => this switch {
        Text text => text.Content,
        Asset asset => asset.Location,
        Path path => path.Target,
        Number or Tuple or List or Dictionary or Unread => None,
    };

    internal Seq<double> Amounts => this switch {
        Number number => [number.Amount],
        Tuple tuple => tuple.Lanes,
        Text { Content: "true" } => [1d],
        Text { Content: "false" } => [0d],
        Text or Asset or Path or List or Dictionary or Unread => [],
    };

    internal string Written => this switch {
        Number number => Plain(number.Amount),
        Text text => $"\"{text.Content.Replace("\\", "\\\\", StringComparison.Ordinal).Replace("\"", "\\\"", StringComparison.Ordinal).Replace("\n", "\\n", StringComparison.Ordinal)}\"",
        Asset asset => $"@{asset.Location}@",
        Path path => $"<{path.Target}>",
        Tuple tuple => $"({string.Join(", ", tuple.Lanes.Map(Plain))})",
        List list => $"[{string.Join(", ", list.Items.Map(static item => item.Written))}]",
        Dictionary dictionary => $"{{\n{string.Concat(dictionary.Entries.Map(static entry => $"{entry.Type} {entry.Key} = {entry.Value.Written}\n"))}}}",
        Unread => "None",
    };

    private static string Plain(double amount) => (float)amount == amount ? ((float)amount).ToString("R", CultureInfo.InvariantCulture) : amount.ToString("R", CultureInfo.InvariantCulture);
}

internal sealed record UsdAttribute(string Type, string Name) {
    internal Option<UsdValue> Value { get; init; }
    internal Seq<string> Sources { get; init; }
    internal Seq<(string Key, UsdValue Value)> Metadata { get; init; }
    internal bool Uniform { get; init; }
    internal bool Animated { get; init; }

    internal static UsdAttribute Of(string type, string name, UsdValue value) => new(type, name) { Value = value };

    internal static UsdAttribute From(string type, string name, string source) => new(type, name) { Sources = [source] };

    internal Option<UsdValue> Stated(string key) => Metadata.Find(row => string.Equals(row.Key, key, StringComparison.Ordinal)).Map(static row => row.Value);
}

internal sealed record UsdPrim(string Path, string Type) {
    internal const string SchemaKey = "apiSchemas";

    internal Seq<UsdAttribute> Attributes { get; init; }
    internal Seq<(string Key, UsdValue Value)> Metadata { get; init; }

    internal string Name => Path[(Path.LastIndexOf('/') + 1)..];
    internal string Parent => Path[..Path.LastIndexOf('/')];

    internal Option<UsdAttribute> Attribute(string name) => Attributes.Find(held => string.Equals(held.Name, name, StringComparison.Ordinal));

    internal Option<UsdValue> Stated(string key) => Metadata.Find(row => string.Equals(row.Key, key, StringComparison.Ordinal)).Map(static row => row.Value);
}

internal sealed record UsdLayer(Seq<(string Key, UsdValue Value)> Metadata, Seq<UsdPrim> Prims) {
    private static readonly FrozenSet<string> s_arcs = FrozenSet.ToFrozenSet(["references", "payload", "inherits", "inheritPaths", "specializes", "variants", "variantSets", "variantSetNames", "variantSelection", "subLayers"], StringComparer.Ordinal);

    internal Seq<(string Path, string Kind)> Arcs
        => [
            .. Metadata.Filter(static row => s_arcs.Contains(row.Key)).Map(static row => ("/", row.Key)),
            .. Prims.Bind(static prim => prim.Metadata.Filter(static row => s_arcs.Contains(row.Key)).Map(row => (prim.Path, row.Key))),
            .. Prims.Bind(static prim => prim.Attributes.Filter(static attribute => attribute.Animated).Map(attribute => (prim.Path, $"{attribute.Name}.timeSamples"))),
        ];

    internal static Fin<UsdLayer> Read(ReadOnlyMemory<byte> data)
        => (data.Span.StartsWith("PXR-USDC"u8), data.Span.StartsWith("#usda"u8)) switch {
            (true, _) => Try.lift(() => new UsdCrate(data).Layer).Run(),
            (_, true) => Try.lift(() => UsdText.Read(Encoding.UTF8.GetString(data.Span))).Run(),
            _ => Fault.Of(ImagingReason.UnknownFormat, nameof(UsdLayer)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXT]

internal static partial class UsdText {
    private readonly record struct Tokens(string Text, ImmutableArray<TokenSpan> Ranges) {
        internal ReadOnlySpan<char> this[int at] => at < Ranges.Length ? Text.AsSpan(Ranges[at].Start, Ranges[at].Length) : "";
    }

    private readonly record struct TokenSpan(int Start, int Length);

    [GeneratedRegex(""""
        """(?:[^\\]|\\.)*?"""|'''(?:[^\\]|\\.)*?'''|"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|@@@.*?@@@|@[^@\n]*@|<[^>\n]*>|\#[^\n]*|[()\[\]{}=,;]|[^\s()\[\]{}=,;"'@<>\#]+
        """", RegexOptions.Singleline | RegexOptions.ExplicitCapture | RegexOptions.CultureInvariant | RegexOptions.IgnorePatternWhitespace)]
    private static partial Regex Pattern { get; }

    // --- [WRITING]

    internal static string Write(UsdLayer layer) {
        ILookup<string, UsdPrim> children = layer.Prims.ToLookup(static prim => prim.Parent, StringComparer.Ordinal);
        return $"#usda 1.0\n(\n{Lines(layer.Metadata, 1)})\n{string.Concat(children[""].Select(prim => $"\n{Prim(prim, 0)}"))}";

        string Prim(UsdPrim prim, int depth) {
            string at = Indent(depth);
            return $"{at}def {prim.Type} \"{prim.Name}\"{Enclosed(prim.Metadata, depth)}\n{at}{{\n{string.Concat(prim.Attributes.Map(attribute => Property(attribute, depth + 1)))}"
                + $"{string.Concat(children[prim.Path].Select(child => $"\n{Prim(child, depth + 1)}"))}{at}}}\n";
        }
    }

    private static string Indent(int depth) => new(' ', 4 * depth);

    private static string Lines(Seq<(string Key, UsdValue Value)> metadata, int depth)
        => string.Concat(metadata.Map(row => $"{Indent(depth)}{(row.Key is UsdPrim.SchemaKey ? "prepend " : "")}{row.Key} = {row.Value.Written}\n"));

    private static string Enclosed(Seq<(string Key, UsdValue Value)> metadata, int depth) => metadata.IsEmpty ? "" : $" (\n{Lines(metadata, depth + 1)}{Indent(depth)})";

    private static string Property(UsdAttribute attribute, int depth) {
        string head = $"{Indent(depth)}{(attribute.Uniform ? "uniform " : "")}{attribute.Type} {attribute.Name}";
        string stated = attribute.Sources.Head.Match(
            Some: source => attribute.Type is "rel" ? $" = <{source}>" : $".connect = <{source}>",
            None: () => attribute.Value.Map(static value => $" = {value.Written}").IfNone(""));
        return $"{head}{stated}{Enclosed(attribute.Metadata, depth)}\n";
    }

    // --- [READING]

    internal static UsdLayer Read(string text) {
        ImmutableArray<TokenSpan>.Builder ranges = ImmutableArray.CreateBuilder<TokenSpan>();
        foreach (ValueMatch match in Pattern.EnumerateMatches(text)) {
            if (text[match.Index] is not '#')
                ranges.Add(new TokenSpan(match.Index, match.Length));
        }

        Tokens tokens = new(text, ranges.DrainToImmutable());
        (Seq<(string Key, UsdValue Value)> metadata, int start) = tokens[0] is "(" ? Metadata(tokens, 1) : ([], 0);
        return new UsdLayer(metadata, Body(tokens, start, "").Prims);
    }

    private static (Seq<T> Items, int Next) Many<T>(Tokens tokens, int at, char close, Func<int, (Option<T> Item, int Next)> read) {
        Seq<T> items = [];
        while (at < tokens.Ranges.Length && !(tokens[at] is [var last] && last == close)) {
            (Option<T> item, int next) = tokens[at] is "," or ";" ? (None, at + 1) : read(at);
            (items, at) = (item.Fold(items, static (held, value) => held.Add(value)), next);
        }

        return (items, at + 1);
    }

    private static (Seq<(string Key, UsdValue Value)> Rows, int Next) Metadata(Tokens tokens, int at)
        => Many<(string Key, UsdValue Value)>(tokens, at, ')', index => {
            int key = tokens[index] is "prepend" or "append" or "add" or "delete" or "reorder" ? index + 1 : index;
            if (tokens[key + 1] is not "=")
                return (None, key + 1);
            (UsdValue value, int next) = Value(tokens, key + 2);
            return (Some((tokens[key].ToString(), value)), next);
        });

    private static (Seq<UsdAttribute> Attributes, Seq<UsdPrim> Prims, int Next) Body(Tokens tokens, int at, string parent) {
        (Seq<(Option<UsdAttribute> Attribute, Seq<UsdPrim> Prims)> rows, int next) = Many<(Option<UsdAttribute> Attribute, Seq<UsdPrim> Prims)>(tokens, at, '}', index => {
            if (tokens[index] is "def" or "over" or "class") {
                (Seq<UsdPrim> prims, int after) = Prim(tokens, index + 1, parent);
                return (Some((Option<UsdAttribute>.None, prims)), after);
            }

            if (tokens[index] is "variantSet")
                return (Some((Some(new UsdAttribute("variantSet", Unquoted(tokens[index + 1])) { Animated = true }), Seq<UsdPrim>())), Skipped(tokens, index + 3));
            if (tokens[index] is "reorder")
                return (None, Skipped(tokens, index + 3));
            (UsdAttribute attribute, int end) = Property(tokens, index);
            return (Some((Some(attribute), Seq<UsdPrim>())), end);
        });
        return (Merged(rows.Choose(static row => row.Attribute)), rows.Bind(static row => row.Prims).Strict(), next);
    }

    private static Seq<UsdAttribute> Merged(Seq<UsdAttribute> attributes)
        => toSeq(attributes.GroupBy(static attribute => attribute.Name, StringComparer.Ordinal).Select(static group => group.Aggregate(static (held, next) => held with {
            Value = held.Value || next.Value,
            Sources = held.Sources + next.Sources,
            Metadata = held.Metadata + next.Metadata,
            Animated = held.Animated || next.Animated,
        }))).Strict();

    private static (Seq<UsdPrim> Prims, int Next) Prim(Tokens tokens, int at, string parent) {
        bool typed = tokens[at] is not ['"' or '\'', ..];
        int name = typed ? at + 1 : at;
        string path = $"{parent}/{Unquoted(tokens[name])}";
        (Seq<(string Key, UsdValue Value)> metadata, int open) = tokens[name + 1] is "(" ? Metadata(tokens, name + 2) : ([], name + 1);
        (Seq<UsdAttribute> attributes, Seq<UsdPrim> children, int next) = Body(tokens, open + 1, path);
        return (new UsdPrim(path, typed ? tokens[at].ToString() : "") { Attributes = attributes, Metadata = metadata }.Cons(children), next);
    }

    private static (UsdAttribute Attribute, int Next) Property(Tokens tokens, int at) {
        int kind = at;
        while (tokens[kind] is "custom" or "uniform" or "varying" or "prepend" or "append" or "add" or "delete")
            kind++;
        bool array = tokens[kind + 1] is "[";
        int name = array ? kind + 3 : kind + 1;
        string type = array ? $"{tokens[kind]}[]" : tokens[kind].ToString();
        (string property, string suffix) = tokens[name].ToString().Split('.', 2) is [var head, var tail] ? (head, tail) : (tokens[name].ToString(), "");
        bool animated = suffix is "timeSamples" or "spline";
        (UsdValue value, int after) = (tokens[name + 1] is "=", array || animated) switch {
            (true, false) => Value(tokens, name + 2),
            (true, true) => (new UsdValue.Unread(), Skipped(tokens, name + 2)),
            (false, _) => (new UsdValue.Unread(), name + 1),
        };
        (Seq<(string Key, UsdValue Value)> metadata, int end) = tokens[after] is "(" ? Metadata(tokens, after + 1) : ([], after);
        bool linked = suffix is "connect" || type is "rel";
        return (new UsdAttribute(type, property) {
            Value = Some(value).Filter(held => !linked && suffix.Length is 0 && held is not UsdValue.Unread),
            Sources = !linked ? [] : value is UsdValue.List list ? list.Items.Choose(static item => item.Word) : value.Word.ToSeq(),
            Metadata = metadata,
            Animated = animated,
        }, end);
    }

    private static (UsdValue Value, int Next) Value(Tokens tokens, int at) {
        ReadOnlySpan<char> token = tokens[at];
        return token switch {
            "(" => Grouped(tokens, at + 1),
            "[" => Listed(tokens, at + 1),
            "{" => Keyed(tokens, at + 1),
            "None" => (new UsdValue.Unread(), at + 1),
            ['@', ..] => (new UsdValue.Asset(token.Trim('@').ToString()), Shifted(tokens, tokens[at + 1] is ['<', ..] ? at + 2 : at + 1)),
            ['<', ..] => (new UsdValue.Path(token[1..^1].ToString()), Shifted(tokens, at + 1)),
            ['"' or '\'', ..] => (new UsdValue.Text(Unquoted(token)), at + 1),
            _ => (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out double amount) ? new UsdValue.Number(amount) : new UsdValue.Text(token.ToString()), at + 1),
        };
    }

    private static int Shifted(Tokens tokens, int at) => tokens[at] is "(" && tokens[at + 1] is "offset" or "scale" ? Skipped(tokens, at) : at;

    private static (UsdValue Value, int Next) Grouped(Tokens tokens, int at) {
        (Seq<UsdValue> items, int next) = Many<UsdValue>(tokens, at, ')', index => Item(tokens, index));
        return (items.ForAll(static item => item is UsdValue.Number) ? new UsdValue.Tuple(items.Bind(static item => item.Amounts).Strict()) : new UsdValue.List(items), next);
    }

    private static (UsdValue Value, int Next) Listed(Tokens tokens, int at) {
        (Seq<UsdValue> items, int next) = Many<UsdValue>(tokens, at, ']', index => Item(tokens, index));
        return (new UsdValue.List(items), next);
    }

    private static (Option<UsdValue> Item, int Next) Item(Tokens tokens, int at) {
        (UsdValue value, int next) = Value(tokens, at);
        return (value, next);
    }

    private static (UsdValue Value, int Next) Keyed(Tokens tokens, int at) {
        (Seq<(string Type, string Key, UsdValue Value)> entries, int next) = Many<(string Type, string Key, UsdValue Value)>(tokens, at, '}', index => {
            int key = tokens[index + 1] is "[" ? index + 3 : index + 1;
            if (tokens[key + 1] is not "=")
                return (None, index + 1);
            (UsdValue value, int after) = Value(tokens, key + 2);
            return (Some((tokens[index].ToString(), Unquoted(tokens[key]), value)), after);
        });
        return (new UsdValue.Dictionary(entries), next);
    }

    private static int Skipped(Tokens tokens, int at) {
        int depth = 0;
        do {
            depth += tokens[at] switch { "(" or "[" or "{" => 1, ")" or "]" or "}" => -1, _ => 0 };
            at++;
        } while (depth > 0 && at < tokens.Ranges.Length);

        return at;
    }

    private static string Unquoted(ReadOnlySpan<char> token) {
        int quotes = token.StartsWith("\"\"\"") || token.StartsWith("'''") ? 3 : token is ['"' or '\'', ..] ? 1 : 0;
        string content = token[quotes..^quotes].ToString();
        return content.Contains('\\', StringComparison.Ordinal) ? Escape.Replace(content, static match => match.ValueSpan[1] switch { 'n' => "\n", 't' => "\t", 'r' => "\r", var other => other.ToString() }) : content;
    }

    [GeneratedRegex(@"\\.", RegexOptions.Singleline | RegexOptions.CultureInvariant)]
    private static partial Regex Escape { get; }
}

// --- [BINARY]

internal sealed class UsdCrate {
    private enum SpecKind { Attribute = 1, Prim = 6, Layer = 7, Relationship = 8 }

    private const int CompressedChunk = 0x7E000000;
    private const ulong ArrayFlag = 1UL << 63;
    private const ulong InlineFlag = 1UL << 62;
    private const ulong PayloadMask = (1UL << 48) - 1UL;

    private readonly ReadOnlyMemory<byte> _data;
    private readonly string[] _tokens;
    private readonly int[] _strings;
    private readonly (string Name, ulong Value)[] _fields;
    private readonly int[] _sets;
    private readonly string[] _paths;

    internal UsdLayer Layer { get; }

    internal UsdCrate(ReadOnlyMemory<byte> data) {
        _data = data;
        int table = checked((int)Whole(16));
        FrozenDictionary<string, int> sections = Enumerable.Range(0, checked((int)Whole(table))).Select(index => table + sizeof(ulong) + (32 * index))
            .ToFrozenDictionary(at => Encoding.ASCII.GetString(data.Span.Slice(at, 16)).TrimEnd('\0'), at => checked((int)Whole(at + 16)), StringComparer.Ordinal);
        int tokens = sections["TOKENS"];
        _tokens = Encoding.UTF8.GetString(Expanded(Block(tokens + 16).Data, checked((int)Whole(tokens + 8)))).Split('\0');
        _strings = [.. Integers(sections["STRINGS"] + 8, checked((int)Whole(sections["STRINGS"])))];
        int fields = sections["FIELDS"];
        int count = checked((int)Whole(fields));
        (int[] names, int values) = Packed(fields + 8, count);
        ReadOnlySpan<ulong> held = MemoryMarshal.Cast<byte, ulong>(Expanded(Block(values).Data, sizeof(ulong) * count));
        _fields = new (string, ulong)[count];
        for (int index = 0; index < count; index++)
            _fields[index] = (_tokens[names[index]], held[index]);
        _sets = Packed(sections["FIELDSETS"] + 8, checked((int)Whole(sections["FIELDSETS"]))).Values;
        _paths = Paths(sections["PATHS"]);
        Layer = Specs(sections["SPECS"]);
    }

    // --- [TABLES]

    private ulong Whole(int at) => BinaryPrimitives.ReadUInt64LittleEndian(_data.Span[at..]);

    private int[] Integers(int at, int count) => MemoryMarshal.Cast<byte, int>(_data.Span.Slice(at, sizeof(int) * count)).ToArray();

    private (ReadOnlyMemory<byte> Data, int Next) Block(int at) {
        int length = checked((int)Whole(at));
        return (_data.Slice(at + sizeof(ulong), length), at + sizeof(ulong) + length);
    }

    private static byte[] Expanded(ReadOnlyMemory<byte> source, int size) {
        byte[] target = new byte[size];
        int read = 1;
        int written = 0;
        for (int chunk = 0; chunk < int.Max(source.Span[0], (byte)1); chunk++) {
            int length = source.Span[0] is 0 ? source.Length - 1 : BinaryPrimitives.ReadInt32LittleEndian(source.Span[read..]);
            read += source.Span[0] is 0 ? 0 : sizeof(int);
            int count = LZ4Codec.Decode(source.Span.Slice(read, length), target.AsSpan(written, int.Min(size - written, CompressedChunk)));
            ArgumentOutOfRangeException.ThrowIfNegative(count);
            (read, written) = (read + length, written + count);
        }

        return target.AsSpan(0, written).ToArray();
    }

    private (int[] Values, int Next) Packed(int at, int count) {
        (ReadOnlyMemory<byte> block, int next) = Block(at);
        int codes = ((2 * count) + 7) / 8;
        ReadOnlySpan<byte> source = count is 0 ? [] : Expanded(block, sizeof(int) + codes + (sizeof(int) * count));
        int common = count is 0 ? 0 : BinaryPrimitives.ReadInt32LittleEndian(source);
        int[] values = new int[count];
        for ((int index, int cursor, int previous) = (0, sizeof(int) + codes, 0); index < count; index++) {
            (int step, int width) = ((source[sizeof(int) + (index / 4)] >> (2 * (index % 4))) & 3) switch {
                0 => (common, 0),
                1 => (unchecked((sbyte)source[cursor]), sizeof(sbyte)),
                2 => (BinaryPrimitives.ReadInt16LittleEndian(source[cursor..]), sizeof(short)),
                _ => (BinaryPrimitives.ReadInt32LittleEndian(source[cursor..]), sizeof(int)),
            };
            previous = unchecked(previous + step);
            cursor += width;
            values[index] = previous;
        }

        return (values, next);
    }

    private string[] Paths(int at) {
        string[] paths = new string[checked((int)Whole(at))];
        int count = checked((int)Whole(at + 8));
        (int[] slots, int elementsAt) = Packed(at + 16, count);
        (int[] elements, int jumpsAt) = Packed(elementsAt, count);
        int[] jumps = Packed(jumpsAt, count).Values;
        Stack<(int Index, string? Parent)> open = new([(0, null)]);
        while (count > 0 && open.TryPop(out (int Index, string? Parent) node)) {
            string token = _tokens[int.Abs(elements[node.Index])];
            string path = node.Parent switch {
                null => "",
                var parent when elements[node.Index] < 0 => $"{parent}.{token}",
                var parent when token is ['{', ..] || parent.EndsWith('}') => $"{parent}{token}",
                var parent => $"{parent}/{token}",
            };
            paths[slots[node.Index]] = path;
            int jump = jumps[node.Index];
            if (jump >= 0)
                open.Push((node.Index + (jump is 0 ? 1 : jump), node.Parent));
            if (jump is > 0 or -1)
                open.Push((node.Index + 1, path));
        }

        return paths;
    }

    private UsdLayer Specs(int at) {
        int count = checked((int)Whole(at));
        (int[] paths, int setsAt) = Packed(at + 8, count);
        (int[] sets, int kindsAt) = Packed(setsAt, count);
        int[] kinds = Packed(kindsAt, count).Values;
        Seq<(string Path, SpecKind Kind, Seq<(string Key, UsdValue Value)> Fields)> specs = toSeq(Enumerable.Range(0, count))
            .Map(index => (_paths[paths[index]], (SpecKind)kinds[index], Fields(sets[index]))).Strict();
        ILookup<string, UsdAttribute> attributes = specs.Filter(static spec => spec.Kind is SpecKind.Attribute or SpecKind.Relationship)
            .ToLookup(static spec => spec.Path[..spec.Path.LastIndexOf('.')], static spec => Attribute(spec.Path[(spec.Path.LastIndexOf('.') + 1)..], spec.Kind, spec.Fields), StringComparer.Ordinal);
        return new UsdLayer(specs.Find(static spec => spec.Kind is SpecKind.Layer).Map(static spec => spec.Fields).IfNone([]),
            specs.Filter(static spec => spec.Kind is SpecKind.Prim).Map(spec => new UsdPrim(spec.Path, Word(spec.Fields, "typeName")) {
                Attributes = toSeq(attributes[spec.Path]).Strict(), Metadata = spec.Fields,
            }).Strict());
    }

    private static string Word(Seq<(string Key, UsdValue Value)> fields, string key) => fields.Find(row => string.Equals(row.Key, key, StringComparison.Ordinal)).Bind(static row => row.Value.Word).IfNone("");

    private static UsdAttribute Attribute(string name, SpecKind kind, Seq<(string Key, UsdValue Value)> fields)
        => new(kind is SpecKind.Relationship ? "rel" : Word(fields, "typeName"), name) {
            Value = fields.Find(static row => row.Key is "default").Map(static row => row.Value),
            Sources = fields.Find(static row => row.Key is "connectionPaths" or "targetPaths").ToSeq().Bind(static row => row.Value is UsdValue.List list ? list.Items : []).Choose(static item => item.Word),
            Metadata = fields,
            Animated = fields.Exists(static row => row.Key is "timeSamples" or "spline"),
        };

    private Seq<(string Key, UsdValue Value)> Fields(int start)
        => toSeq(_sets.Skip(start).TakeWhile(static index => index >= 0)).Map(index => (_fields[index].Name, Value(_fields[index].Value))).Strict();

    // --- [VALUES]

    private UsdValue Value(ulong held) {
        int payload = unchecked((int)held);
        int kind = (int)((held >> 48) & 0xFF);
        ReadOnlySpan<byte> at = (held & (InlineFlag | ArrayFlag)) is 0 ? _data.Span[(int)(held & PayloadMask)..] : [];
        return (kind, (held & ArrayFlag) != 0, (held & InlineFlag) != 0) switch {
            (_, true, _) => new UsdValue.Unread(),
            (1 or 3 or 4, _, true) => new UsdValue.Number(payload),
            (8 or 9, _, true) => new UsdValue.Number(BitConverter.Int32BitsToSingle(payload)),
            (9, _, false) => new UsdValue.Number(BinaryPrimitives.ReadDoubleLittleEndian(at)),
            (10, _, true) => new UsdValue.Text(_tokens[_strings[payload]]),
            (11, _, true) => new UsdValue.Text(_tokens[payload]),
            (12, _, true) => new UsdValue.Asset(_tokens[payload]),
            (20 or 24 or 28, _, true) => new UsdValue.Tuple(toSeq(Enumerable.Range(0, Lanes(kind))).Map(lane => (double)unchecked((sbyte)(payload >> (8 * lane)))).Strict()),
            (20 or 24 or 28, _, false) => new UsdValue.Tuple(toSeq(MemoryMarshal.Cast<byte, float>(at)[..Lanes(kind)].ToArray()).Map(static lane => (double)lane).Strict()),
            (19 or 23 or 27, _, false) => new UsdValue.Tuple(toSeq(MemoryMarshal.Cast<byte, double>(at)[..Lanes(kind)].ToArray()).Strict()),
            (31, _, false) => new UsdValue.Dictionary(Entries((int)(held & PayloadMask))),
            (32, _, false) => new UsdValue.List(Listed((int)(held & PayloadMask), index => new UsdValue.Text(_tokens[index]))),
            (34, _, false) => new UsdValue.List(Listed((int)(held & PayloadMask), index => new UsdValue.Path(_paths[index]))),
            _ => new UsdValue.Unread(),
        };

        static int Lanes(int kind) => 2 + ((kind - 19) / 4);
    }

    private Seq<(string Type, string Key, UsdValue Value)> Entries(int at)
        => toSeq(Enumerable.Range(0, checked((int)Whole(at)))).Map(index => at + sizeof(ulong) + (12 * index))
            .Map(entry => ("", _tokens[_strings[BinaryPrimitives.ReadInt32LittleEndian(_data.Span[entry..])]], Value(Whole(entry + 4 + checked((int)Whole(entry + 4)))))).Strict();

    private Seq<UsdValue> Listed(int at, Func<int, UsdValue> read) {
        const int Lists = 0b1111110;
        const int Deleted = 0b1000;
        byte header = _data.Span[at];
        return toSeq(new[] { 2, 4, 32, 64, 8, 16 }).Filter(flag => (header & Lists & flag) != 0).Fold((Items: Seq<UsdValue>(), At: at + 1), (held, flag) => {
            int count = checked((int)Whole(held.At));
            int next = held.At + sizeof(ulong) + (sizeof(int) * count);
            return (flag is Deleted ? held.Items : held.Items + toSeq(Integers(held.At + sizeof(ulong), count)).Map(read), next);
        }).Items.Strict();
    }
}

// --- [PACKAGE]

internal static class UsdPackage {
    private const int Alignment = 64;
    private const int LocalHeader = 30;
    private const int CentralHeader = 46;
    private const int EndHeader = 22;
    private const int PaddingHeader = 4;
    private const ushort PaddingField = 0x1986;

    // --- [WRITING]

    internal static IO<Unit> Write(Stream stream, Seq<(string Name, BlobSource Source)> files)
        => files.FoldM((At: 0L, Entries: Seq<(string Name, uint Checksum, uint Size, uint At)>()), (held, file) =>
                from data in Held(file.Source)
                from sized in IO.lift(Fault.Unless(held.At + data.Length + Alignment + LocalHeader < uint.MaxValue, ImagingReason.Oversize, file.Name))
                let entry = (file.Name, Checksum: Crc32.HashToUInt32(data.Span), Size: (uint)data.Length, At: (uint)held.At)
                let header = Local(entry)
                from written in IO.liftVAsync(async env => {
                    await stream.WriteAsync(header, env.Token).ConfigureAwait(false);
                    await stream.WriteAsync(data, env.Token).ConfigureAwait(false);
                    return unit;
                })
                select (held.At + header.Length + data.Length, held.Entries.Add(entry)))
            .Bind(held => IO.liftVAsync(async env => {
                await stream.WriteAsync(Directory(held.Entries, (uint)held.At), env.Token).ConfigureAwait(false);
                return unit;
            }));

    private static IO<ReadOnlyMemory<byte>> Held(BlobSource source) => source switch {
        BlobSource.Bytes bytes => IO.pure(bytes.Data),
        BlobSource.Writer writer => MeasuredPicture.Held(writer.Encode).Map(static data => (ReadOnlyMemory<byte>)data),
        BlobSource.File or BlobSource.Input or BlobSource.PathWriter or BlobSource.Stored => IO.fail<ReadOnlyMemory<byte>>(Fault.Of(ImagingReason.Unsupported, source)),
    };

    private static byte[] Local((string Name, uint Checksum, uint Size, uint At) entry) {
        byte[] name = Encoding.UTF8.GetBytes(entry.Name);
        int bare = checked((int)((entry.At + LocalHeader + name.Length + PaddingHeader) % Alignment));
        int padding = PaddingHeader + ((Alignment - bare) % Alignment);
        byte[] header = new byte[LocalHeader + name.Length + padding];
        BinaryPrimitives.WriteUInt32LittleEndian(header, 0x04034B50);
        Described(header.AsSpan(4), entry, name.Length, padding);
        name.CopyTo(header, LocalHeader);
        BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(LocalHeader + name.Length), PaddingField);
        BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(LocalHeader + name.Length + 2), (ushort)(padding - PaddingHeader));
        return header;
    }

    private static void Described(Span<byte> fields, (string Name, uint Checksum, uint Size, uint At) entry, int name, int extra) {
        const ushort Version = 10;
        const ushort Unicode = 1 << 11;
        const ushort FirstDay = (1 << 5) | 1;
        BinaryPrimitives.WriteUInt16LittleEndian(fields, Version);
        BinaryPrimitives.WriteUInt16LittleEndian(fields[2..], Unicode);
        BinaryPrimitives.WriteUInt16LittleEndian(fields[8..], FirstDay);
        BinaryPrimitives.WriteUInt32LittleEndian(fields[10..], entry.Checksum);
        BinaryPrimitives.WriteUInt32LittleEndian(fields[14..], entry.Size);
        BinaryPrimitives.WriteUInt32LittleEndian(fields[18..], entry.Size);
        BinaryPrimitives.WriteUInt16LittleEndian(fields[22..], (ushort)name);
        BinaryPrimitives.WriteUInt16LittleEndian(fields[24..], (ushort)extra);
    }

    private static byte[] Directory(Seq<(string Name, uint Checksum, uint Size, uint At)> entries, uint start) {
        byte[] rows = [.. entries.Bind(static entry => {
            byte[] name = Encoding.UTF8.GetBytes(entry.Name);
            byte[] row = new byte[CentralHeader + name.Length];
            BinaryPrimitives.WriteUInt32LittleEndian(row, 0x02014B50);
            Described(row.AsSpan(6), entry, name.Length, extra: 0);
            BinaryPrimitives.WriteUInt32LittleEndian(row.AsSpan(42), entry.At);
            name.CopyTo(row, CentralHeader);
            return toSeq(row);
        })];
        byte[] end = new byte[EndHeader];
        BinaryPrimitives.WriteUInt32LittleEndian(end, 0x06054B50);
        BinaryPrimitives.WriteUInt16LittleEndian(end.AsSpan(8), (ushort)entries.Count);
        BinaryPrimitives.WriteUInt16LittleEndian(end.AsSpan(10), (ushort)entries.Count);
        BinaryPrimitives.WriteUInt32LittleEndian(end.AsSpan(12), (uint)rows.Length);
        BinaryPrimitives.WriteUInt32LittleEndian(end.AsSpan(16), start);
        return [.. rows, .. end];
    }

    // --- [READING]

    internal static IO<(ReadOnlyMemory<byte> Layer, Func<string, IO<byte[]>> Asset)> Read(byte[] data)
        => IO.liftAsync(async env => {
            using ZipArchive archive = new(new MemoryStream(data, writable: false), ZipArchiveMode.Read);
            Dictionary<string, byte[]> files = new(StringComparer.Ordinal);
            foreach (ZipArchiveEntry entry in archive.Entries) {
                byte[] content = new byte[entry.Length];
                await using Stream stream = await entry.OpenAsync(env.Token).ConfigureAwait(false);
                await stream.ReadExactlyAsync(content, env.Token).ConfigureAwait(false);
                files[entry.FullName] = content;
            }

            string root = archive.Entries[0].FullName;
            Uri folder = new($"file:///{root[..(root.LastIndexOf('/') + 1)]}");
            return ((ReadOnlyMemory<byte>)files[root], (Func<string, IO<byte[]>>)(asset =>
                IO.lift(Optional(files.GetValueOrDefault(Uri.UnescapeDataString(new Uri(folder, asset).AbsolutePath)[1..])).ToFin(Fault.Of(ImagingReason.Missing, asset)))));
        });
}
