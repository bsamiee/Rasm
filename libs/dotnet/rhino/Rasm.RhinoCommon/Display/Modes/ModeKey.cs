using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using IniParser.Model;
using IniParser.Model.Configuration;
using IniParser.Parser;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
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

    private const string Section = @"Objects\Technical";
    private static readonly ModeKey s_usage = new(Section, "TechnicalUsageMask");

    public ModeSetting<bool> Visibility => new(Shown, Show);

    public ModeField<int> Thickness
        => new(new ModeKey(Section, $"{Prefix}Thickness"), ModeValue.Number<int>, static value => new ModeValue.Whole(value));

    public ModeField<Color> Color
        => new(new ModeKey(Section, $"{Prefix}Color"), ModeValue.ReadColor, static value => new ModeValue.Colour(value));

    public ModeField<bool> ColorSource => new(
        table => table.Rows.Find(s_usage).Bind(ModeValue.Number<int>).Map(mask => (mask & Bit) is not 0),
        (table, fixedColor) => HashMap<ModeKey, ModeValue>((s_usage,
            new ModeValue.Whole(Mask(table, fixedColor ? Bit : 0, Bit)))));

    public DisplayModeAppearance Stroke(Option<Color> fixedColor, int thickness)
        => Visibility.Set(value: true) + Thickness.Set(thickness) + ColorSource.Set(fixedColor.IsSome)
            + fixedColor.Match(Color.Set, static () => DisplayModeAppearance.Empty);

    internal static DisplayModeAppearance Sources(int enabled, int changed)
        => DisplayModeAppearance.Profile((table, _) =>
            HashMap<ModeKey, ModeValue>((s_usage, new ModeValue.Whole(Mask(table, enabled, changed)))));

    private static int Mask(ModeTable table, int enabled, int changed)
        => (table.Rows.Find(s_usage).Bind(ModeValue.Number<int>).IfNone(0) & ~changed) | enabled;

    [UseDelegateFromConstructor]
    internal partial bool Shown(DisplayPipelineAttributes attributes);

    [UseDelegateFromConstructor]
    internal partial void Show(DisplayPipelineAttributes attributes, bool shown);
}

public sealed record TechnicalStyle(TechnicalLine Line, Option<Color> Fixed, int Thickness) {
    public static DisplayModeAppearance Edits(Seq<TechnicalStyle> styles) {
        HashMap<TechnicalLine, TechnicalStyle> selected = HashMap<TechnicalLine, TechnicalStyle>().AddOrUpdateRange(styles.Map(static style => (style.Line, style)));
        Seq<TechnicalLine> lines = toSeq(TechnicalLine.Items);
        int enabled = toSeq(selected.Values).Filter(static style => style.Fixed.IsSome).Sum(static style => style.Line.Bit);
        return lines.Fold(TechnicalLine.Sources(enabled, lines.Sum(static line => line.Bit)), (layer, line) =>
            layer + selected.Find(line).Match(
                Some: style => line.Visibility.Set(value: true) + line.Thickness.Set(style.Thickness)
                    + style.Fixed.Match(line.Color.Set, static () => DisplayModeAppearance.Empty),
                None: () => line.Visibility.Set(value: false)));
    }
}

public sealed record ParallelLineShading(byte WidthInPixels, byte SeparationInLines, int RotationInDegrees) {
    private const string Section = "Shading";

    public static ModeField<bool> Enabled { get; } = new(new ModeKey(Section, "ShadingEffect"),
        static text => ModeValue.Number<int>(text).Map(static effect => effect is 1), static enabled => new ModeValue.Whole(enabled ? 1 : 0));

    public static ModeField<byte> Width { get; } = new(new ModeKey(Section, "ParallelLineWidth"), ModeValue.Number<byte>, static value => new ModeValue.Whole(value));
    public static ModeField<byte> Separation { get; } = new(new ModeKey(Section, "ParallelLineSeparation"), ModeValue.Number<byte>, static value => new ModeValue.Whole(value));
    public static ModeField<int> Rotation { get; } = new(new ModeKey(Section, "ParallelLineRotation"), ModeValue.Number<int>, static value => new ModeValue.Whole(value));

    public DisplayModeAppearance Appearance
        => Enabled.Set(value: true) + Width.Set(WidthInPixels) + Separation.Set(SeparationInLines) + Rotation.Set(RotationInDegrees);

    public static DisplayModeAppearance Reset()
        => Enabled.Reset() + Width.Reset() + Separation.Reset() + Rotation.Reset();
}

public sealed class ModeField<T> {
    private readonly Func<ModeTable, Option<T>> _read;
    private readonly Func<ModeTable, T, HashMap<ModeKey, ModeValue>> _write;
    private readonly Func<T, DisplayModeAppearance> _set;
    private readonly Func<ModeTable, ModeTable, Fin<HashMap<ModeKey, ModeValue>>> _reset;

    public ModeField(ModeKey key, Func<string, Option<T>> decode, Func<T, ModeValue> encode)
        : this(table => table.Rows.Find(key).Bind(decode), (_, value) => HashMap<ModeKey, ModeValue>((key, encode(value)))) {
        _set = value => new([], _write(ModeTable.Unconfigured, value));
        _reset = (_, basis) => basis.Rows.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))
            .Map(value => HashMap<ModeKey, ModeValue>((key, new ModeValue.Text(value))));
    }

    internal ModeField(Func<ModeTable, Option<T>> read, Func<ModeTable, T, HashMap<ModeKey, ModeValue>> write) {
        _read = read;
        _write = write;
        _set = value => DisplayModeAppearance.Profile((current, _) => write(current, value));
        _reset = (current, basis) => read(basis).ToFin(Fault.Of(RhinoReason.Missing, this)).Map(value => write(current, value));
    }

    public Option<T> Read(ModeTable source) => _read(source);

    public DisplayModeAppearance Set(T value) => _set(value);

    public DisplayModeAppearance Reset() => DisplayModeAppearance.Profile(_reset, needsBasis: true);

    public DisplayModeAppearance Derive<TSource>(ModeField<TSource> source, Func<TSource, T> derive)
        => DisplayModeAppearance.Profile((current, _) => source.Read(current)
            .ToFin(Fault.Of(RhinoReason.Missing, source)).Map(value => _write(current, derive(value))));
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
            Colour colour => ReadColor(host) == Some(colour.Value),
            Id id => parseGuid(host) == Some(id.Value),
            Vector vector => Triple<double, Vector3d>(host, static (x, y, z) => new Vector3d(x, y, z))
                .Exists(held => held.EpsilonEquals(vector.Value, Rhino.RhinoMath.ZeroTolerance)),
            Text or Packaged => string.Equals(host, formatted, StringComparison.Ordinal),
        };

    internal static Option<T> Number<T>(string text) where T : struct, INumber<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) && T.IsFinite(value) ? value : None;

    internal static Option<Color> ReadColor(string text)
        => text is NoColor ? Some(Color.Empty) : Triple<byte, Color>(text, static (r, g, b) => Color.FromArgb(r, g, b));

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

    // --- [OWNERSHIP]

    internal ModeTable Owned => new(Rows.Filter(static (key, _) => key != ModeKey.Order && key != ModeKey.DerivedFrom));

    internal ModeTable Rebasing(ModeTable previous, ModeTable next)
        => new ModeTable(next.Rows.Filter((key, _) => Rows.ContainsKey(key) || !previous.Rows.ContainsKey(key)))
            .With(new ModeTable(Rows.Filter((key, value) => previous.Rows.Find(key) != Some(value))));
}

internal sealed record ModeProfile(Seq<ModeRow> Rows, Option<ModeNativeProfile> Native = default) {
    internal ModeTable Table => ModeTable.Of(Rows);
}

internal sealed record ModeNativeProfile {
    public Option<double> SsaoRadiusMultiplier { get; init; }
    public Option<bool> CustomRenderMeshes { get; init; }
    public Option<bool> PostGamma { get; init; }
    public Option<Color> FadeColor { get; init; }
    public Option<float> FadeAmount { get; init; }
    public Option<float> Dither { get; init; }
    public Option<float> HatchStrength { get; init; }
    public Option<float> HatchWidth { get; init; }
    public Option<Option<ModeIsoProfile>> Iso { get; init; }
    public HashMap<Guid, string> Lights { get; init; }

    internal static ModeNativeProfile Empty { get; } = new();

    internal static IO<ModeNativeProfile> Read(DisplayModeDescription draft)
        => from rendering in DisplayModes.Rendering.Read(draft)
           from fade in DisplayModes.ColorFade.Read(draft)
           from dither in DisplayModes.DitherTransparency.Read(draft)
           from hatch in DisplayModes.DiagonalHatch.Read(draft)
           from iso in IO.lift(() => DisplayModes.ReadIso(draft))
           from lights in DisplayModes.LightRig(draft, held => IO.lift(() => Archived(held)))
           select new ModeNativeProfile {
               SsaoRadiusMultiplier = Some(rendering.SsaoRadiusMultiplier),
               CustomRenderMeshes = Some(rendering.CustomRenderMeshes),
               PostGamma = Some(rendering.PostGamma),
               FadeColor = Some(fade.Color),
               FadeAmount = Some(fade.Amount),
               Dither = Some(dither),
               HatchStrength = Some(hatch.Strength),
               HatchWidth = Some(hatch.WidthInPixels),
               Iso = Some(iso),
               Lights = lights,
           };

    internal IO<Unit> Write(DisplayModeDescription draft)
        => from rendering in when(SsaoRadiusMultiplier.IsSome || CustomRenderMeshes.IsSome || PostGamma.IsSome,
               DisplayModes.Rendering.Read(draft).Bind(value => DisplayModes.Rendering.Write(draft, value with {
                   SsaoRadiusMultiplier = SsaoRadiusMultiplier.IfNone(value.SsaoRadiusMultiplier),
                   CustomRenderMeshes = CustomRenderMeshes.IfNone(value.CustomRenderMeshes),
                   PostGamma = PostGamma.IfNone(value.PostGamma),
               }))).As()
           from fade in when(FadeColor.IsSome || FadeAmount.IsSome, DisplayModes.ColorFade.Read(draft).Bind(value =>
               DisplayModes.ColorFade.Write(draft, (FadeColor.IfNone(value.Color), FadeAmount.IfNone(value.Amount))))).As()
           from dither in Dither.Traverse(value => DisplayModes.DitherTransparency.Write(draft, value)).As()
           from hatch in when(HatchStrength.IsSome || HatchWidth.IsSome, DisplayModes.DiagonalHatch.Read(draft).Bind(value =>
               DisplayModes.DiagonalHatch.Write(draft, (HatchStrength.IfNone(value.Strength), HatchWidth.IfNone(value.WidthInPixels))))).As()
           from iso in Iso.Traverse(value => IO.lift(() => DisplayModes.WriteIso(draft, value))).As()
           from lamps in when(!Lights.IsEmpty, DisplayModes.LightRig(draft, held => WithLights(draft, held))).As()
           select unit;

    internal ModeNativeProfile Rebasing(ModeNativeProfile previous, ModeNativeProfile next)
        => new() {
            SsaoRadiusMultiplier = Merged(SsaoRadiusMultiplier, previous.SsaoRadiusMultiplier, next.SsaoRadiusMultiplier),
            CustomRenderMeshes = Merged(CustomRenderMeshes, previous.CustomRenderMeshes, next.CustomRenderMeshes),
            PostGamma = Merged(PostGamma, previous.PostGamma, next.PostGamma),
            FadeColor = Merged(FadeColor, previous.FadeColor, next.FadeColor),
            FadeAmount = Merged(FadeAmount, previous.FadeAmount, next.FadeAmount),
            Dither = Merged(Dither, previous.Dither, next.Dither),
            HatchStrength = Merged(HatchStrength, previous.HatchStrength, next.HatchStrength),
            HatchWidth = Merged(HatchWidth, previous.HatchWidth, next.HatchWidth),
            Iso = (from live in Iso.Bind(identity)
                   from prior in previous.Iso.Bind(identity)
                   from desired in next.Iso.Bind(identity)
                   select Some(live.Rebasing(prior, desired))) || Merged(Iso, previous.Iso, next.Iso),
            Lights = next.Lights.AddOrUpdateRange(Lights.Filter((id, body) => previous.Lights.Find(id) != Some(body)).AsIterable()),
        };

    internal ModeNativeProfile Selected(NativeAppearance fields)
        => new() {
            SsaoRadiusMultiplier = fields.HasFlag(NativeAppearance.Rendering) ? SsaoRadiusMultiplier : None,
            CustomRenderMeshes = fields.HasFlag(NativeAppearance.Rendering) ? CustomRenderMeshes : None,
            PostGamma = fields.HasFlag(NativeAppearance.Rendering) ? PostGamma : None,
            FadeColor = fields.HasFlag(NativeAppearance.Fade) ? FadeColor : None,
            FadeAmount = fields.HasFlag(NativeAppearance.Fade) ? FadeAmount : None,
            Dither = fields.HasFlag(NativeAppearance.Dither) ? Dither : None,
            HatchStrength = fields.HasFlag(NativeAppearance.Hatch) ? HatchStrength : None,
            HatchWidth = fields.HasFlag(NativeAppearance.Hatch) ? HatchWidth : None,
            Iso = fields.HasFlag(NativeAppearance.Iso) ? Iso : None,
        };

    internal ModeNativeProfile ChangesFrom(ModeNativeProfile baseline) => Rebasing(baseline, Empty);

    internal ModeNativeProfile With(ModeNativeProfile overlay) => overlay.Rebasing(Empty, this);

    private static Option<T> Merged<T>(Option<T> current, Option<T> previous, Option<T> next) => current == previous ? next : current;

    private static Fin<HashMap<Guid, string>> Archived(Seq<(Guid Id, Light Light)> lights) {
        using Light defaults = new();
        return lights.Filter(static entry => entry.Id != Guid.Empty).Traverse(entry => {
            (entry.Light.Id, entry.Light.Diffuse, entry.Light.Specular, entry.Light.Direction) =
                (defaults.Id, defaults.Diffuse, defaults.Specular, defaults.Direction);
            return RhinoArchive.FromObject(entry.Light).Map(archive => (entry.Id, archive.ToJson()));
        }).As().Map(static entries => toHashMap(entries));
    }

    private IO<Unit> WithLights(DisplayModeDescription draft, Seq<(Guid Id, Light Light)> source)
        => source.MapM(entry => Lights.Find(entry.Id).Match(
                Some: body => Scopes.Acquired(IO.lift(() => RhinoArchive.FromJson(body).Bind(static archive => archive.ToObject<Light>())))
                    .Map(light => {
                        (light.Id, light.Diffuse, light.Specular, light.Direction) = (entry.Id, entry.Light.Diffuse, entry.Light.Specular, entry.Light.Direction);
                        return light;
                    }),
                None: () => IO.pure(entry.Light)))
            .Bind(lights => IO.lift(() => DisplayModes.WriteLights(draft, lights))).Bracket();
}

internal sealed record ModeIsoProfile(IsoDrawMode Mode, int Frequency, int Count, Seq<Color> Bands,
    Color GapColor, double GapSize, double Falloff, double RotationRadians, bool DiscardGap, Point3d Point, Vector3d Direction) {
    internal static ModeIsoProfile From(IsoDrawEffect effect)
        => new(effect.DrawMode, effect.Frequency, effect.UsedBandColorCount,
            toSeq(Enumerable.Range(0, (int)rhino_mode_iso_capacity.bands).Select(effect.GetBandColor)), effect.GapColor, effect.GapSize,
            effect.Falloff, effect.RotationRadians, effect.DiscardGap, effect.Point, effect.Direction);

    internal static ModeIsoProfile From(rhino_mode_iso effect, Seq<Color> bands)
        => new((IsoDrawMode)effect.mode, effect.frequency, effect.used_band_count, bands, Native.Argb(effect.gap_color),
            effect.gap_size, effect.falloff, effect.rotation_radians, effect.discard_gap, effect.point, effect.direction);

    internal ModeIsoProfile Rebasing(ModeIsoProfile previous, ModeIsoProfile next)
        => new(Merged(Mode, previous.Mode, next.Mode), Merged(Frequency, previous.Frequency, next.Frequency),
            Merged(Count, previous.Count, next.Count), next.Bands.Map((color, index) => Merged(Bands[index], previous.Bands[index], color)).Strict(),
            Merged(GapColor, previous.GapColor, next.GapColor), Merged(GapSize, previous.GapSize, next.GapSize),
            Merged(Falloff, previous.Falloff, next.Falloff), Merged(RotationRadians, previous.RotationRadians, next.RotationRadians),
            Merged(DiscardGap, previous.DiscardGap, next.DiscardGap), Merged(Point, previous.Point, next.Point),
            Merged(Direction, previous.Direction, next.Direction));

    private static T Merged<T>(T current, T previous, T next) => EqualityComparer<T>.Default.Equals(current, previous) ? next : current;

    internal IsoDrawEffect Effect() {
        IsoDrawEffect effect = new() {
            DrawMode = Mode,
            Frequency = Frequency,
            UsedBandColorCount = Count,
            GapColor = GapColor,
            GapSize = GapSize,
            Falloff = Falloff,
            RotationRadians = RotationRadians,
            DiscardGap = DiscardGap,
            Point = Point,
            Direction = Direction,
        };
        Bands.ToIterable().Iter((index, color) => effect.SetBandColor(color, index));
        return effect;
    }
}

internal sealed record ModePatch(ModeTable Table, HashMap<ModeKey, ModeValue> Keys) {
    internal static ModePatch Empty { get; } = new(ModeTable.Unconfigured, []);

    internal ModePatch With(ModePatch later)
        => new(Table.With(later.Table), Keys.AddOrUpdateRange(later.Keys.AsIterable()));

    internal ModePatch WithoutRegistration
        => new(new ModeTable(Table.Rows.Filter(static (key, _) => !key.IsRegistration)), Keys.Filter(static (key, _) => !key.IsRegistration));

    public static Fin<ModePatch> Of(HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package = default)
        => toSeq<(ModeKey Key, ModeValue Value)>(keys).Traverse(row => row.Value.Formatted(package).Map(text => (row.Key, text))).As()
            .Map(rows => new ModePatch(new ModeTable(toHashMap(rows)), keys));

    public ModePatch Applying(ModeTable current, ModeTable target)
        => new(target, Keys.Filter((key, _) => target.Rows.Find(key) != current.Rows.Find(key))
            .AddOrUpdateRange(Seq(ModeKey.PipelineId, ModeKey.DerivedFrom).Choose(key =>
                Conversions.Present(target.Rows.Find(key) != current.Rows.Find(key), key)
                    .Bind(held => target.Rows.Find(held).Bind(parseGuid).Map(id => (held, (ModeValue)new ModeValue.Id(id)))))));

    public Fin<Unit> Verify(Guid id, ModeTable live)
        => toSeq(Keys.Filter((key, value) => !Table.Rows.Find(key).Exists(text => live.Rows.Find(key).Exists(held => value.Holds(held, text)))).Keys).Strict() switch {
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
