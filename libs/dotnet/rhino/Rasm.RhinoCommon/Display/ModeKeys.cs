using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using Rasm.RhinoCommon.Persistence;
using IniParser.Model;
using IniParser.Model.Configuration;
using IniParser.Parser;
using Rasm.RhinoCommon.Document.Files;

namespace Rasm.RhinoCommon.Display;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class TechnicalLine {
    public static readonly TechnicalLine Hidden = new("TH", 1);
    public static readonly TechnicalLine Edges = new("TE", 2);
    public static readonly TechnicalLine Silhouettes = new("TSi", 4);
    public static readonly TechnicalLine Creases = new("TC", 8);
    public static readonly TechnicalLine Seams = new("TS", 16);
    public static readonly TechnicalLine Intersections = new("TI", 32);

    internal string Prefix { get; }

    internal int Bit { get; }
}

public sealed record TechnicalStyle(TechnicalLine Line, Option<Color> Fixed, int Thickness);

public sealed record ModeKey(Option<string> Section, string Name) {

    // --- [MODES]

    internal static readonly ModeKey s_englishName = new(None, "Name");
    internal static readonly ModeKey s_order = new(None, "Order");
    internal static readonly ModeKey s_derivedFrom = new(None, "DerivedFrom");
    internal static readonly ModeKey s_addToMenu = new(None, "AddToMenu");

    // --- [TECHNICAL]

    public static HashMap<ModeKey, ModeValue> Technical(Seq<TechnicalStyle> styles)
        => HashMap<ModeKey, ModeValue>(
                (Drawn("TechnicalMask"), new ModeValue.Whole(Mask(styles))),
                (Drawn("TechnicalUsageMask"), new ModeValue.Whole(Mask(styles.Filter(static style => style.Fixed.IsSome)))))
            .AddOrUpdateRange(styles.Bind(static style => style.Fixed.Map(color => (Drawn($"{style.Line.Prefix}Color"), (ModeValue)new ModeValue.Colour(color))).ToSeq()
                .Add((Drawn($"{style.Line.Prefix}Thickness"), new ModeValue.Whole(style.Thickness)))));

    private static ModeKey Drawn(string name) => new(@"Objects\Technical", name);

    private static int Mask(Seq<TechnicalStyle> styles) => styles.Fold(0, static (mask, style) => mask | style.Line.Bit);
}

[RegularUnion]
public abstract partial record ModeValue {

    // --- [CASES]

    public sealed record Flag(bool Value) : ModeValue;

    public sealed record Whole(int Value) : ModeValue;

    public sealed record Real(float Value) : ModeValue;

    public sealed record Colour(Color Value) : ModeValue {
        public Color Value { get; } = Value.IsEmpty ? Color.Empty : Color.FromArgb(Value.R, Value.G, Value.B);
    }

    public sealed record Id(Guid Value) : ModeValue;

    public sealed record Vector(Vector3d Value) : ModeValue;

    public sealed record Text(string Value) : ModeValue;

    public sealed record Packaged(string Path) : ModeValue;

    // --- [CODECS]

    private const string Yes = "y";
    private const string No = "n";
    private const string NoColor = "-1";

    internal Fin<string> Formatted(Option<FolderPath> package)
        => Switch(
            package,
            flag: static (_, flag) => flag.Value ? Yes : No,
            whole: static (_, whole) => whole.Value.ToString(CultureInfo.InvariantCulture),
            real: static (_, real) => real.Value.ToString(CultureInfo.InvariantCulture),
            colour: static (_, colour) => colour.Value.IsEmpty ? NoColor : $"{colour.Value.R},{colour.Value.G},{colour.Value.B}",
            id: static (_, id) => id.Value.ToString("D"),
            vector: static (_, vector) => string.Create(CultureInfo.InvariantCulture, $"{vector.Value.X},{vector.Value.Y},{vector.Value.Z}"),
            text: static (_, text) => text.Value,
            packaged: static (folder, packaged) => InputPath.Of(folder.Match(Some: held => Path.GetFullPath(packaged.Path, held), None: () => packaged.Path)).Map(static path => (string)path));

    internal bool Holds(string host, Option<FolderPath> package)
        => this is Packaged
            ? Formatted(package).Exists(path => string.Equals(host, path, StringComparison.Ordinal))
            : Parsed(host).Exists(value => value == this);

    private Option<ModeValue> Parsed(string host)
        => Switch(
            host,
            flag: static (text, _) => string.Equals(text, Yes, StringComparison.OrdinalIgnoreCase) ? new Flag(Value: true)
                : string.Equals(text, No, StringComparison.OrdinalIgnoreCase) ? new Flag(Value: false) : None,
            whole: static (text, _) => Integral(text).Map(static value => (ModeValue)new Whole(value)),
            real: static (text, _) => Number(text).Map(static value => (ModeValue)new Real((float)value)),
            colour: static (text, _) => text is NoColor
                ? new Colour(Color.Empty)
                : Triple(text).Filter(static parts =>
                    parts is { X: >= byte.MinValue and <= byte.MaxValue, Y: >= byte.MinValue and <= byte.MaxValue, Z: >= byte.MinValue and <= byte.MaxValue }
                    && double.IsInteger(parts.X) && double.IsInteger(parts.Y) && double.IsInteger(parts.Z))
                    .Map(static parts => (ModeValue)new Colour(Color.FromArgb((int)parts.X, (int)parts.Y, (int)parts.Z))),
            id: static (text, _) => parseGuid(text).Map(static id => (ModeValue)new Id(id)),
            vector: static (text, _) => Triple(text).Map(static parts => (ModeValue)new Vector(parts)),
            text: static (text, _) => new Text(text),
            packaged: static (text, _) => new Packaged(text));

    internal static Option<int> Integral(string text)
        => Number(text).Filter(static value => double.IsInteger(value) && value is >= int.MinValue and <= int.MaxValue).Map(static value => (int)value);

    private static Option<double> Number(string text)
        => double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) ? value : None;

    private static Option<Vector3d> Triple(string text)
        => text.Split(',') is [var first, var second, var third]
            ? (from x in Number(first) from y in Number(second) from z in Number(third) select new Vector3d(x, y, z))
            : None;
}

public sealed partial record ModeTable(HashMap<ModeKey, string> Rows) {

    // --- [TEXT]

    private static readonly IniParserConfiguration s_configuration = new() {
        AllowDuplicateKeys = true,
        AllowDuplicateSections = true,
        OverrideDuplicateKeys = true,
        AssigmentSpacer = "",
        NewLineStr = "\r\n",
        SectionRegex = Sections,
        CommentRegex = EmptyTextures,
    };

    [GeneratedRegex(@"^\[.*\]$", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Sections { get; }

    [GeneratedRegex("^=$", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex EmptyTextures { get; }

    internal static ModeTable Parse(string text)
        => new IniDataParser(s_configuration).Parse(text) switch {
            var data => new(HashMap<ModeKey, string>().AddOrUpdateRange(
                data.Global.Select(static row => (new ModeKey(None, row.KeyName), row.Value))
                    .Concat(from section in data.Sections
                            let relative = section.SectionName.Split('\\', 3) is [_, _, var name] ? Some(name) : Option<string>.None
                            from row in section.Keys
                            select (new ModeKey(relative, row.KeyName), row.Value)))),
        };

    internal string Rendered(Guid id) {
        IniData data = new() { Configuration = s_configuration };
        toSeq(toSeq<(ModeKey Key, string Value)>(Rows)
                .Map(row => (Section: string.Join('\\', ["DisplayMode", id.ToString("D"), .. row.Key.Section.ToSeq()]), row.Key.Name, row.Value))
                .OrderBy(static row => row.Section, StringComparer.Ordinal).ThenBy(static row => row.Name, StringComparer.Ordinal))
            .Iter(row => data[row.Section][row.Name] = row.Value);
        return data.ToString();
    }

    // --- [RECORDS]

    internal ModeRow[] Ordered => [.. toSeq<(ModeKey Key, string Value)>(Rows)
        .OrderBy(static row => row.Key.Section.ValueUnsafe(), StringComparer.Ordinal)
        .ThenBy(static row => row.Key.Name, StringComparer.Ordinal)
        .Select(static row => new ModeRow(row.Key.Section.ValueUnsafe(), row.Key.Name, row.Value))];

    internal string Serialized => JsonSerializer.Serialize(Ordered, ArchivableDictionaries.Options);

    internal static ModeTable Read(string stored) {
        ReadOnlySpan<char> content = stored.AsSpan().TrimStart();
        bool json = content.StartsWith("[{", StringComparison.Ordinal) || content.StartsWith("[]", StringComparison.Ordinal);
        return json
            ? new(toHashMap(Conversions.Rows(JsonSerializer.Deserialize<ModeRow[]>(stored, ArchivableDictionaries.Options))
                .Map(static row => (new ModeKey(Optional(row.Section), row.Name), row.Value))))
            : Parse(stored);
    }

    // --- [MERGES]

    internal static ModeTable Unconfigured { get; } = new(HashMap<ModeKey, string>());

    internal static Fin<ModeTable> Of(HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => toSeq<(ModeKey Key, ModeValue Value)>(keys).Traverse(row => row.Value.Formatted(package).Map(text => (row.Key, text))).As()
            .Map(static rows => new ModeTable(toHashMap(rows)));

    internal ModeTable With(ModeTable over) => new(Rows.AddOrUpdateRange(over.Rows.AsIterable()));

    internal ModeTable Restricted(ModeTable keys) => new(Rows.Filter((key, _) => keys.Rows.ContainsKey(key)));

    // --- [OWNERSHIP]

    internal ModeTable Owned => new(Rows.Filter(static (key, _) => key != ModeKey.s_order && key != ModeKey.s_derivedFrom));

    internal ModeTable Since(ModeTable before) => new(Owned.Rows.Filter((key, text) => key != ModeKey.s_englishName && before.Rows.Find(key) != Some(text)));

    internal bool Covers(ModeTable recorded) => !recorded.Rows.IsEmpty && recorded.Rows.ForAll((key, text) => Rows.Find(key) == Some(text));

    internal bool Holds(ModeTable owned, HashMap<ModeKey, ModeValue> declared, FolderPath package)
        => owned.Rows.ForAll((key, text) => Rows.Find(key).Exists(held => declared.Find(key).Match(
            Some: value => value.Holds(held, package),
            None: () => string.Equals(held, text, StringComparison.Ordinal))));

    internal Fin<Unit> Verify(Guid id, HashMap<ModeKey, ModeValue> requested, Option<FolderPath> package) {
        string[] rejected = [.. toSeq<(ModeKey Key, ModeValue Value)>(requested)
            .Filter(row => !Rows.Find(row.Key).Exists(held => row.Value.Holds(held, package)))
            .Map(static row => string.Join('\\', [.. row.Key.Section.ToSeq(), row.Key.Name]))];
        return rejected.Length is 0 ? unit : Fault.Of(RhinoReason.Declined, (id, string.Join(", ", rejected)));
    }
}

internal sealed record ModeRow(string? Section, string Name, string Value);
