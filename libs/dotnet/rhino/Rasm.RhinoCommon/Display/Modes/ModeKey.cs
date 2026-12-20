using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.Json;
using System.Text.RegularExpressions;
using IniParser.Model;
using IniParser.Model.Configuration;
using IniParser.Parser;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class TechnicalLine {
    public static readonly TechnicalLine Hidden = new(
        "TH", 1, static attributes => attributes.ShowHiddenLines, static (attributes, shown) => attributes.ShowHiddenLines = shown);
    public static readonly TechnicalLine Edges = new(
        "TE", 2, static attributes => attributes.ShowEdges, static (attributes, shown) => attributes.ShowEdges = shown);
    public static readonly TechnicalLine Silhouettes = new(
        "TSi", 4, static attributes => attributes.ShowSilhouttes, static (attributes, shown) => attributes.ShowSilhouttes = shown);
    public static readonly TechnicalLine Creases = new(
        "TC", 8, static attributes => attributes.ShowCreases, static (attributes, shown) => attributes.ShowCreases = shown);
    public static readonly TechnicalLine Seams = new(
        "TS", 16, static attributes => attributes.ShowSeams, static (attributes, shown) => attributes.ShowSeams = shown);
    public static readonly TechnicalLine Intersections = new(
        "TI", 32, static attributes => attributes.ShowIntersections, static (attributes, shown) => attributes.ShowIntersections = shown);

    internal string Prefix { get; }

    internal int Bit { get; }

    [UseDelegateFromConstructor]
    internal partial bool Shown(DisplayPipelineAttributes attributes);

    [UseDelegateFromConstructor]
    internal partial void Show(DisplayPipelineAttributes attributes, bool shown);
}

public sealed record TechnicalStyle(TechnicalLine Line, Option<Color> Fixed, int Thickness) {
    private const string Section = @"Objects\Technical";

    public static (Seq<Step<DisplayModeDescription>> Steps, HashMap<ModeKey, ModeValue> Keys) Edits(Seq<TechnicalStyle> styles) {
        HashMap<TechnicalLine, TechnicalStyle> selected = HashMap<TechnicalLine, TechnicalStyle>().AddOrUpdateRange(styles.Map(static style => (style.Line, style)));
        Seq<TechnicalStyle> lines = toSeq(selected.Values).Strict();
        int mask = lines.Filter(static style => style.Fixed.IsSome).Sum(static style => style.Line.Bit);
        Seq<(TechnicalLine Line, bool Visible)> visibility = toSeq(TechnicalLine.Items).Map(line => (line, selected.ContainsKey(line))).Strict();
        bool valid = lines.ForAll(static style => style.Thickness > 0 && style.Fixed.ForAll(static color => color is { IsEmpty: false, A: byte.MaxValue }));
        Step<DisplayModeDescription> visible = Step.Write<DisplayModeDescription>(mode =>
            IO.lift(Fault.Unless(valid, RhinoReason.OutOfRange, lines)).Bind(_ => IO.lift(() => {
                DisplayPipelineAttributes attributes = mode.DisplayAttributes;
                visibility.Iter(held => held.Line.Show(attributes, held.Visible));
            }))) with {
            Holds = Some<Func<DisplayModeDescription, bool>>(mode => {
                DisplayPipelineAttributes attributes = mode.DisplayAttributes;
                return valid && visibility.ForAll(held => held.Line.Shown(attributes) == held.Visible);
            }),
        };
        return ([visible],
            HashMap<ModeKey, ModeValue>((new(Section, "TechnicalUsageMask"), new ModeValue.Whole(mask)))
                .AddOrUpdateRange(lines.Bind(static style => style.Fixed
                    .Map(color => (new ModeKey(Section, $"{style.Line.Prefix}Color"), (ModeValue)new ModeValue.Colour(color)))
                    .ToSeq()
                    .Add((new ModeKey(Section, $"{style.Line.Prefix}Thickness"), new ModeValue.Whole(style.Thickness))))));
    }
}

public sealed record ParallelLineShading(byte WidthInPixels, byte SeparationInLines, int RotationInDegrees) {
    private const string Section = "Shading";

    public DisplayModeAppearance Appearance
        => new([], HashMap<ModeKey, ModeValue>(
            (new(Section, "ShadingEffect"), new ModeValue.Whole(1)),
            (new(Section, "ParallelLineWidth"), new ModeValue.Whole(WidthInPixels)),
            (new(Section, "ParallelLineSeparation"), new ModeValue.Whole(SeparationInLines)),
            (new(Section, "ParallelLineRotation"), new ModeValue.Whole(RotationInDegrees))));
}

public sealed record ModeKey(Option<string> Section, string Entry) {

    // --- [MODES]

    internal static ModeKey Name { get; } = new(None, nameof(Name));
    internal static ModeKey Order { get; } = new(None, nameof(Order));
    internal static ModeKey DerivedFrom { get; } = new(None, nameof(DerivedFrom));
    internal static ModeKey AddToMenu { get; } = new(None, nameof(AddToMenu));
    internal static ModeKey PipelineId { get; } = new(None, nameof(PipelineId));

    internal bool IsRegistration => this == Name || this == Order || this == DerivedFrom || this == AddToMenu;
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
            Flag flag => flag.Value ? Yes : No,
            Whole whole => whole.Value.ToString(CultureInfo.InvariantCulture),
            Real real when float.IsFinite(real.Value) => real.Value.ToString(CultureInfo.InvariantCulture),
            Colour { Value.IsEmpty: true } => NoColor,
            Colour { Value: var color } => $"{color.R},{color.G},{color.B}",
            Id id => id.Value.ToString("D"),
            Vector { Value: { IsValid: true } value } => string.Create(CultureInfo.InvariantCulture, $"{value.X},{value.Y},{value.Z}"),
            Real or Vector => Fault.Of(RhinoReason.Invalid, this),
            Text text => text.Value,
            Packaged asset => package.Match(
                Some: folder => Try.lift(() => Path.GetFullPath(asset.Path, folder.To())).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Invalid, asset.Path, inner: error))
                    .Bind(FilePath.From)
                    .Bind(file => {
                        string relative = Path.GetRelativePath(folder.To(), file.To());
                        return Fault.Unless(!Path.IsPathRooted(relative) && !relative.StartsWith($"..{Path.DirectorySeparatorChar}", StringComparison.Ordinal)
                            && relative is not "..", RhinoReason.OutOfRange, asset.Path).Map(_ => file);
                    }),
                None: () => FilePath.From(asset.Path))
                .Bind(file => Fault.Unless(File.Exists(file.To()), RhinoReason.Missing, file).Map(_ => file.To())),
        };

    internal bool Holds(string host, string formatted)
        => this switch {
            Flag => string.Equals(host, formatted, StringComparison.OrdinalIgnoreCase),
            Whole whole => Number<int>(host) == Some(whole.Value),
            Real real => Number<float>(host) == Some(real.Value),
            Colour { Value.IsEmpty: true } => host is NoColor,
            Colour colour => Triple<byte, Color>(host, static (r, g, b) => Color.FromArgb(r, g, b)) == Some(colour.Value),
            Id id => parseGuid(host) == Some(id.Value),
            Vector vector => Triple<double, Vector3d>(host, static (x, y, z) => new Vector3d(x, y, z))
                .Exists(held => held.EpsilonEquals(vector.Value, Rhino.RhinoMath.ZeroTolerance)),
            Text or Packaged => string.Equals(host, formatted, StringComparison.Ordinal),
        };

    internal static Option<T> Number<T>(string text) where T : struct, INumber<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) && T.IsFinite(value) ? value : None;

    private static Option<TResult> Triple<T, TResult>(string text, Func<T, T, T, TResult> make) where T : struct, INumber<T>
        => text.Split(',') is [var first, var second, var third]
            ? from x in Number<T>(first) from y in Number<T>(second) from z in Number<T>(third) select make(x, y, z)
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
        toSeq(Ordered).Iter(row => data[row.Section is null ? root : $"{root}\\{row.Section}"][row.Name] = row.Value);
        return data.ToString();
    }

    // --- [RECORDS]

    internal ModeRow[] Ordered
        => [.. toSeq<(ModeKey Key, string Value)>(Rows)
            .OrderBy(static row => row.Key.Section.ValueUnsafe(), StringComparer.Ordinal)
            .ThenBy(static row => row.Key.Entry, StringComparer.Ordinal)
            .Select(static row => new ModeRow(row.Key.Section.ValueUnsafe(), row.Key.Entry, row.Value))];

    internal static ModeTable Of(IEnumerable<ModeRow> rows)
        => new(toHashMap(rows.Select(static row => (new ModeKey(Optional(row.Section), row.Name), row.Value))));

    // --- [MERGES]

    internal static ModeTable Unconfigured { get; } = new(HashMap<ModeKey, string>());

    internal ModeTable With(ModeTable over) => new(Rows.AddOrUpdateRange(over.Rows.AsIterable()));

    internal ModeTable Restricted(ModeTable keys) => new(Rows.Filter((key, _) => keys.Rows.ContainsKey(key)));

    // --- [OWNERSHIP]

    internal ModeTable Owned => new(Rows.Filter(static (key, _) => key != ModeKey.Order && key != ModeKey.DerivedFrom));

    internal ModeTable Rebasing(ModeTable previous, ModeTable next)
        => new ModeTable(next.Rows.Filter((key, _) => Rows.ContainsKey(key) || !previous.Rows.ContainsKey(key)))
            .With(new ModeTable(Rows.Filter((key, value) => previous.Rows.Find(key) != Some(value))));
}

internal closed record ModeRecord {
    internal sealed record Baseline(ModeTable Table) : ModeRecord;
    internal sealed record Legacy(ModeTable Table) : ModeRecord;

    public static string Encode(ModeTable baseline) => JsonSerializer.Serialize(new Profile { Rows = baseline.Ordered }, DictionaryCodec.Options);

    public static Fin<ModeRecord> Decode(string stored)
        => stored.AsSpan().TrimStart().StartsWith("[", StringComparison.Ordinal)
            ? DictionaryCodec.Decoded(nameof(ModeRecord), () => JsonSerializer.Deserialize<ModeRow[]>(stored, DictionaryCodec.Options))
                .Map<ModeRecord>(static rows => new Legacy(ModeTable.Of(rows)))
            : DictionaryCodec.Decoded(nameof(ModeRecord), () => JsonSerializer.Deserialize<Profile>(stored, DictionaryCodec.Options))
                .Map<ModeRecord>(static profile => new Baseline(ModeTable.Of(profile.Rows)));

    private sealed record Profile {
        public required ModeRow[] Rows { get; init; }
    }
}

internal sealed record ModePatch(ModeTable Table, HashMap<ModeKey, ModeValue> Keys) {
    public static Fin<ModePatch> Of(HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package = default)
        => toSeq<(ModeKey Key, ModeValue Value)>(keys).Traverse(row => row.Value.Formatted(package).Map(text => (row.Key, text))).As()
            .Map(rows => new ModePatch(new ModeTable(toHashMap(rows)), keys));

    private bool Matches(ModeTable live, ModeKey key, string text)
        => live.Rows.Find(key).Exists(held => Keys.Find(key).Match(
            Some: value => value.Holds(held, text),
            None: () => string.Equals(held, text, StringComparison.Ordinal)));

    public ModePatch Applying(ModeTable current, ModeTable target)
        => new(target, Keys.Filter((key, _) => target.Rows.Find(key) != current.Rows.Find(key))
            .AddOrUpdateRange(Seq(ModeKey.PipelineId, ModeKey.DerivedFrom).Choose(key =>
                Conversions.Present(target.Rows.Find(key) != current.Rows.Find(key), key)
                    .Bind(held => target.Rows.Find(held).Bind(parseGuid).Map(id => (held, (ModeValue)new ModeValue.Id(id)))))));

    public Fin<Unit> Verify(Guid id, ModeTable live)
        => toSeq(Keys.Keys)
            .Filter(key => !Matches(live, key, Table.Rows[key]))
            .Strict() switch {
                { IsEmpty: true } => unit,
                var rejected => Fault.Of(RhinoReason.Declined, (id, Keys: rejected)),
            };
}

internal readonly record struct ModeRow(string? Section, string Name, string Value) {
    internal int Length => checked((Section?.Length ?? 0) + Name.Length + Value.Length);

    internal unsafe rhino_mode_row Encode(ushort* units) {
        int section = Section?.Length ?? 0;
        Section.AsSpan().CopyTo(new Span<char>(units, section));
        Name.AsSpan().CopyTo(new Span<char>(units + section, Name.Length));
        Value.AsSpan().CopyTo(new Span<char>(units + section + Name.Length, Value.Length));
        return new() {
            section = new() { units = units, count = (nuint)section },
            key = new() { units = units + section, count = (nuint)Name.Length },
            value = new() { units = units + section + Name.Length, count = (nuint)Value.Length },
        };
    }
}
