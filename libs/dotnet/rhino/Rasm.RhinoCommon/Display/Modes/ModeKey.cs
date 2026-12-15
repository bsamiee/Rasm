using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using IniParser.Model;
using IniParser.Model.Configuration;
using IniParser.Parser;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class TechnicalLine {
    public static readonly TechnicalLine Hidden = new("TH", 1, static attributes => attributes.ShowHiddenLines, static (attributes, shown) => attributes.ShowHiddenLines = shown);
    public static readonly TechnicalLine Edges = new("TE", 2, static attributes => attributes.ShowEdges, static (attributes, shown) => attributes.ShowEdges = shown);
    public static readonly TechnicalLine Silhouettes = new("TSi", 4, static attributes => attributes.ShowSilhouttes, static (attributes, shown) => attributes.ShowSilhouttes = shown);
    public static readonly TechnicalLine Creases = new("TC", 8, static attributes => attributes.ShowCreases, static (attributes, shown) => attributes.ShowCreases = shown);
    public static readonly TechnicalLine Seams = new("TS", 16, static attributes => attributes.ShowSeams, static (attributes, shown) => attributes.ShowSeams = shown);
    public static readonly TechnicalLine Intersections = new("TI", 32, static attributes => attributes.ShowIntersections, static (attributes, shown) => attributes.ShowIntersections = shown);

    internal string Prefix { get; }

    internal int Bit { get; }

    [UseDelegateFromConstructor]
    internal partial bool Shown(DisplayPipelineAttributes attributes);

    [UseDelegateFromConstructor]
    internal partial void Show(DisplayPipelineAttributes attributes, bool shown);
}

public sealed record TechnicalStyle(TechnicalLine Line, Option<Color> Fixed, int Thickness) {
    private const string Section = @"Objects\Technical";

    public static (Seq<Step<DisplayModeDescription>> Steps, HashMap<ModeKey, ModeValue> Keys) Edits(Seq<TechnicalStyle> styles)
        => (toSeq(TechnicalLine.Items).Map(line => Step.Set<DisplayModeDescription, bool>(
                mode => line.Shown(mode.DisplayAttributes), (mode, shown) => line.Show(mode.DisplayAttributes, shown), styles.Exists(style => style.Line == line))),
            HashMap<ModeKey, ModeValue>((new(Section, "TechnicalUsageMask"), new ModeValue.Whole(styles.Filter(static style => style.Fixed.IsSome).Fold(0, static (mask, style) => mask | style.Line.Bit))))
                .AddOrUpdateRange(styles.Bind(static style => style.Fixed
                    .Map(color => (new ModeKey(Section, $"{style.Line.Prefix}Color"), (ModeValue)new ModeValue.Colour(color)))
                    .ToSeq()
                    .Add((new ModeKey(Section, $"{style.Line.Prefix}Thickness"), new ModeValue.Whole(style.Thickness))))));
}

public sealed record ModeKey(Option<string> Section, string Entry) {

    // --- [MODES]

    internal static ModeKey Name { get; } = new(None, nameof(Name));
    internal static ModeKey Order { get; } = new(None, nameof(Order));
    internal static ModeKey DerivedFrom { get; } = new(None, nameof(DerivedFrom));
    internal static ModeKey AddToMenu { get; } = new(None, nameof(AddToMenu));
    internal static ModeKey PipelineId { get; } = new(None, nameof(PipelineId));
}

public closed record ModeValue {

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
        => this switch {
            Flag { Value: var value } => value ? Yes : No,
            Whole { Value: var value } => value.ToString(CultureInfo.InvariantCulture),
            Real { Value: var value } => value.ToString(CultureInfo.InvariantCulture),
            Colour { Value.IsEmpty: true } => NoColor,
            Colour { Value: var value } => string.Create(CultureInfo.InvariantCulture, $"{value.R},{value.G},{value.B}"),
            Id { Value: var value } => value.ToString("D"),
            Vector { Value: var value } => string.Create(CultureInfo.InvariantCulture, $"{value.X},{value.Y},{value.Z}"),
            Text { Value: var value } => value,
            Packaged { Path: var path } => package
                .Match(Some: folder => FilePath.From(Path.GetFullPath(path, folder.To())), None: () => FilePath.From(path))
                .Bind(file => Fault.Unless(File.Exists(file.To()), RhinoReason.Missing, file).Map(_ => file.To())),
        };

    internal bool Holds(string host, Option<FolderPath> package)
        => this switch {
            Packaged => Formatted(package).Exists(path => string.Equals(host, path, StringComparison.Ordinal)),
            Flag or Whole or Real or Colour or Id or Vector or Text => Parsed(host).Exists(value => value == this),
        };

    private Option<ModeValue> Parsed(string host)
        => this switch {
            Flag => string.Equals(host, Yes, StringComparison.OrdinalIgnoreCase) ? Some<ModeValue>(new Flag(Value: true))
                : string.Equals(host, No, StringComparison.OrdinalIgnoreCase) ? Some<ModeValue>(new Flag(Value: false)) : None,
            Whole => Integral(host).Map(static value => (ModeValue)new Whole(value)),
            Real => Number(host).Map(static value => (ModeValue)new Real((float)value)),
            Colour when host is NoColor => new Colour(Color.Empty),
            Colour => Triple(host)
                .Filter(static parts => parts is { X: >= byte.MinValue and <= byte.MaxValue, Y: >= byte.MinValue and <= byte.MaxValue, Z: >= byte.MinValue and <= byte.MaxValue }
                    && double.IsInteger(parts.X) && double.IsInteger(parts.Y) && double.IsInteger(parts.Z))
                .Map(static parts => (ModeValue)new Colour(Color.FromArgb((int)parts.X, (int)parts.Y, (int)parts.Z))),
            Id => parseGuid(host).Map(static value => (ModeValue)new Id(value)),
            Vector => Triple(host).Map(static parts => (ModeValue)new Vector(parts)),
            Text => new Text(host),
            Packaged => new Packaged(host),
        };

    internal static Option<int> Integral(string text)
        => Number(text).Filter(static value => double.IsInteger(value) && value is >= int.MinValue and <= int.MaxValue).Map(static value => (int)value);

    private static Option<double> Number(string text)
        => double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) ? value : None;

    private static Option<Vector3d> Triple(string text)
        => text.Split(',') is [var first, var second, var third]
            ? from x in Number(first) from y in Number(second) from z in Number(third) select new Vector3d(x, y, z)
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

    internal static ModeTable Parse(string text) {
        IniData data = new IniDataParser(s_configuration).Parse(text);
        return new(HashMap<ModeKey, string>().AddOrUpdateRange(
            data.Global.Select(static row => (new ModeKey(None, row.KeyName), row.Value))
                .Concat(from section in data.Sections
                        let relative = section.SectionName.Split('\\', 3) is [_, _, var name] ? Some(name) : Option<string>.None
                        from row in section.Keys
                        select (new ModeKey(relative, row.KeyName), row.Value))));
    }

    internal string Rendered(Guid id) {
        IniData data = new() { Configuration = s_configuration };
        string root = $"DisplayMode\\{id:D}";
        toSeq(toSeq<(ModeKey Key, string Value)>(Rows)
                .Map(row => (Section: row.Key.Section.Match(Some: section => $"{root}\\{section}", None: () => root), row.Key.Entry, row.Value))
                .OrderBy(static row => row.Section, StringComparer.Ordinal).ThenBy(static row => row.Entry, StringComparer.Ordinal))
            .Iter(row => data[row.Section][row.Entry] = row.Value);
        return data.ToString();
    }

    // --- [RECORDS]

    internal ModeRow[] Ordered => [.. toSeq<(ModeKey Key, string Value)>(Rows)
        .OrderBy(static row => row.Key.Section.ValueUnsafe(), StringComparer.Ordinal)
        .ThenBy(static row => row.Key.Entry, StringComparer.Ordinal)
        .Select(static row => new ModeRow(row.Key.Section.ValueUnsafe(), row.Key.Entry, row.Value))];

    internal string Serialized => JsonSerializer.Serialize(Ordered, DictionaryCodec.Options);

    internal static Fin<ModeTable> Read(string stored)
        => DictionaryCodec.Decoded(nameof(ModeTable), () => JsonSerializer.Deserialize<ModeRow[]>(stored, DictionaryCodec.Options))
            .Map(static rows => new ModeTable(toHashMap(toSeq(rows).Map(static row => (new ModeKey(Optional(row.Section), row.Name), row.Value)))));

    // --- [MERGES]

    internal static ModeTable Unconfigured { get; } = new(HashMap<ModeKey, string>());

    internal static Fin<ModeTable> Of(HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => toSeq<(ModeKey Key, ModeValue Value)>(keys).Traverse(row => row.Value.Formatted(package).Map(text => (row.Key, text))).As()
            .Map(static rows => new ModeTable(toHashMap(rows)));

    internal ModeTable With(ModeTable over) => new(Rows.AddOrUpdateRange(over.Rows.AsIterable()));

    internal ModeTable Restricted(ModeTable keys) => new(Rows.Filter((key, _) => keys.Rows.ContainsKey(key)));

    // --- [OWNERSHIP]

    internal ModeTable Owned => new(Rows.Filter(static (key, _) => key != ModeKey.Order && key != ModeKey.DerivedFrom));

    internal ModeTable Since(ModeTable before) => new(Owned.Rows.Filter((key, text) => key != ModeKey.Name && before.Rows.Find(key) != Some(text)));

    internal bool Covers(ModeTable recorded) => !recorded.Rows.IsEmpty && recorded.Rows.ForAll((key, text) => Rows.Find(key) == Some(text));

    internal bool Holds(ModeTable owned, HashMap<ModeKey, ModeValue> declared, FolderPath package)
        => owned.Rows.ForAll((key, text) => Rows.Find(key).Exists(held => declared.Find(key).Match(
            Some: value => value.Holds(held, package),
            None: () => string.Equals(held, text, StringComparison.Ordinal))));

    internal Fin<Unit> Verify(Guid id, HashMap<ModeKey, ModeValue> requested, Option<FolderPath> package)
        => toSeq<(ModeKey Key, ModeValue Value)>(requested)
                .Filter(row => !Rows.Find(row.Key).Exists(held => row.Value.Holds(held, package)))
                .Map(static row => string.Join('\\', [.. row.Key.Section.ToSeq(), row.Key.Entry]))
                .Strict() switch {
            { IsEmpty: true } => unit,
                    var rejected => Fault.Of(RhinoReason.Declined, (id, string.Join(", ", rejected))),
                };
}

internal readonly record struct ModeRow(string? Section, string Name, string Value);
