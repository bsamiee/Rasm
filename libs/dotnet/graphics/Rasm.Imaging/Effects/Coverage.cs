using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[DefaultProperty(nameof(Value))]
public sealed record Varying<T>(T Value) where T : notnull {
    [Description("Where the number is whole, and none keeps it even over a picture")]
    public Option<Coverage> Follows { get; init; }

    [Description("Share of the number left where coverage is 0, and below 0 it reverses")]
    [Range(-1d, 1d)]
    public float Least { get; init; }

    public EffectNeeds Needs => Follows.Map(static coverage => coverage.Needs).IfNone(EffectNeeds.None);

    public Varying<TOther> Map<TOther>(Func<T, TOther> map) where TOther : notnull => new(map(Value)) { Follows = Follows, Least = Least };

    public static implicit operator Varying<T>(T value) => new(value);
}

public sealed record Coverage(params Seq<CoverageLayer> Layers) {
    public static Coverage Whole { get; } = new();

    public static Coverage Highlights { get; } = new CoverageSource.Light(EdgeChannel.Luma, new LevelRange(4f * Metering.MiddleGray, float.PositiveInfinity));
    public static Coverage Shadows { get; } = new CoverageSource.Light(EdgeChannel.Luma, new LevelRange(float.NegativeInfinity, Metering.MiddleGray / 4f));
    public static Coverage Peaks { get; } = CoverageSource.Peaks.Default;
    public static Coverage Sky { get; } = CoverageSource.Sky.Default;
    public static Coverage Far { get; } = CoverageSource.Distance.Default;
    public static Coverage Near { get; } = new(new CoverageLayer(CoverageSource.Distance.Default) { Inverted = true });
    public static Coverage Floor { get; } = CoverageSource.Facing.Default;
    public static Coverage Center { get; } = CoverageSource.Shape.Default;
    public static Coverage Edges { get; } = new(new CoverageLayer(CoverageSource.Shape.Default) { Inverted = true });
    public static Coverage Banks { get; } = new(
        CoverageSource.Ramp.Default,
        new CoverageLayer(CoverageSource.Clouds.Default) {
            Response = ResponseCurve.Validated([
                new UnitPoint(Fraction.Clamped(0.42f), Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.Half), new UnitPoint(Fraction.Clamped(0.58f), Fraction.MaxValue),
            ]).ThrowIfFail(),
        });
    public static Coverage Clusters { get; } = CoverageSource.Scattered.Default;

    public static Seq<(string Name, Coverage Place)> Named { get; } = toSeq(typeof(Coverage).GetProperties(BindingFlags.Public | BindingFlags.Static))
        .Choose(static property => property.GetValue(null) is Coverage place ? Some((property.Name, place)) : None)
        .Strict();

    public static implicit operator Coverage(CoverageSource source) => new([new CoverageLayer(source)]);

    public Coverage Edited(Func<CoverageLayer, bool> matches, Func<Option<CoverageLayer>, Option<CoverageLayer>> change)
        => Layers.Map((layer, index) => (Layer: layer, Index: index)).Find(row => matches(row.Layer)).Match(
            Some: prior => new Coverage(Layers.Map((layer, index) => index == prior.Index ? change(Some(layer)) : Some(layer)).Somes().Strict()),
            None: () => new Coverage(Layers + change(None).ToSeq()));

    // --- [TITLES]

    public string Title(Func<Guid, Option<string>> ownerName, Func<UnitsNet.Length, string> formatLength, bool brief = false, Option<CultureInfo> culture = default) {
        CultureInfo language = culture.IfNone(CultureInfo.CurrentCulture);
        return Layers switch {
            [] => brief ? "" : "the whole picture",
            [var first] => Phrase(first, ownerName, formatLength, brief, language),
            [var first, ..] when brief => Phrase(first, ownerName, formatLength, brief, language)
                + string.Concat(Layers.Tail.Map(static layer => layer.Operation).Distinct()
                    .Map(static operation => operation.Map(add: " and more", subtract: " with exceptions", multiply: " in part"))),
            _ => string.Concat(Layers.Map((layer, index) => index is 0
                ? Phrase(layer, ownerName, formatLength, brief, language)
                : layer.Operation.Map(add: " and ", subtract: " except ", multiply: " in ") + Phrase(layer, ownerName, formatLength, brief, language))),
        };
    }

    private static string Phrase(CoverageLayer layer, Func<Guid, Option<string>> ownerName, Func<UnitsNet.Length, string> formatLength, bool brief, CultureInfo language) {
        bool inverted = layer.Inverted;
        return layer.Source switch {
            CoverageSource.Objects { Ids: var ids } => Owners(ids, "object", 2, inverted, brief, ownerName, language),
            CoverageSource.Materials { Ids: var ids } => Owners(ids, "material", 1, inverted, brief, ownerName, language),
            CoverageSource.Distance { Near: var near, Far: var far } => Bounds(near, far, 0d, inverted, "within", "beyond", "", formatLength),
            CoverageSource.Elevation { Low: var low, High: var high } => Bounds(low, high, double.NegativeInfinity, inverted, "below", "above", " high", formatLength),
            CoverageSource.Light { LuminanceRamp: true } => inverted ? "toward the shadows" : "toward the highlights",
            CoverageSource.Light { Levels: var levels } => (float.IsFinite(levels.Low), float.IsFinite(levels.High), inverted) switch {
                (true, false, false) or (false, true, true) => "the brighter part",
                (true, false, true) or (false, true, false) => "the darker part",
                (_, _, false) => "midtones",
                (_, _, true) => "shadows and highlights",
            },
            CoverageSource.Color => inverted ? "other colors" : "one color",
            CoverageSource.Ramp { Along: var along } => ((along.To.Vector - along.From.Vector) * (inverted ? -1f : 1f)) switch {
                var d when float.Abs(d.Y) >= float.Abs(d.X) && d.Y >= 0f => "toward the bottom",
                var d when float.Abs(d.Y) >= float.Abs(d.X) => "toward the top",
                { X: >= 0f } => "toward the right",
                _ => "toward the left",
            },
            CoverageSource.Shape { Region: var region } => inverted ? "the edges" : region.Placement.Center == UnitPoint.Center ? "the center" : "one spot",
            CoverageSource.Clouds => inverted ? "between patches" : "in patches",
            CoverageSource.Scattered => inverted ? "between clusters" : "in clusters",
            CoverageSource.Facing { Toward: var toward } => (inverted ? -toward.Z : toward.Z) switch {
                > 0f => "upward surfaces",
                < 0f => "downward surfaces",
                _ => "vertical surfaces",
            },
            CoverageSource.Image { Path: var path } => Place(path.Map(static file => Path.GetFileNameWithoutExtension(file)).IfNone("image"), inverted, brief),
            CoverageSource.Subject => inverted ? "the background" : "the subject",
            CoverageSource.Sky => inverted ? "the ground" : "the sky",
            CoverageSource.Peaks => inverted ? "outside the highlights" : "the highlights",
        };
    }

    private static string Owners(Seq<Guid> ids, string kind, int limit, bool inverted, bool brief, Func<Guid, Option<string>> ownerName, CultureInfo language) {
        Seq<Guid> owners = ids.Distinct().Strict();
        string Name(int index) => ownerName(owners[index]).Filter(static name => !string.IsNullOrWhiteSpace(name)).IfNone(kind);
        return Place(owners.Count switch {
            0 => $"no {kind}s",
            1 => Name(0),
            var count when brief && count > limit => $"{count.ToString(language)} {kind}s",
            2 => $"{Name(0)} and {Name(1)}",
            var count => $"{Name(0)}, {Name(1)} and {(count - 2).ToString(language)} more",
        }, inverted, brief);
    }

    private static string Place(string name, bool inverted, bool brief) => inverted ? $"outside {name}" : brief ? $"on {name}" : name;

    private static string Bounds(
        UnitsNet.Length start, UnitsNet.Length end, double floor, bool inverted, string under, string over, string suffix, Func<UnitsNet.Length, string> format)
        => (start.Meters.ToDouble() <= floor, double.IsPositiveInfinity(end.Meters.ToDouble()) || start == end, inverted) switch {
            (true, _, false) => $"{under} {format(end)}",
            (true, _, true) => $"{over} {format(end)}",
            (_, true, false) => $"{over} {format(start)}",
            (_, true, true) => $"{under} {format(start)}",
            (false, false, false) => $"{format(start)} to {format(end)}{suffix}",
            (false, false, true) => $"{format(end)} to {format(start)}{suffix}",
        };

    // --- [LOWERING]

    public EffectNeeds Needs => Layers.Fold(EffectNeeds.None, static (needs, layer) => needs + layer.Source.Needs);

    public Fin<Seq<Mask>> Masks(Picture input, EffectContext context) => Layers.Traverse(layer => layer.Mask(input, context)).As().Map(static masks => masks.Somes());

    internal Fin<Seq<Mask>> Masks(Picture input, EffectContext context, Coverage modulation)
        => modulation.Layers.IsEmpty ? Masks(input, context)
            : Layers.IsEmpty ? modulation.Masks(input, context)
            : from placement in Masks(input, context)
              from strength in modulation.Masks(input, context)
              from combined in placement.IsEmpty ? strength
                  : strength.ForAll(static mask => mask.Operation == MaskOperation.Multiply) ? placement + strength
                  : Plane(strength, context.Extent).Map(plane => placement +
                      plane.Map(matte => new Mask(MaskOperation.Multiply, new MaskKey.Lightness(context.Working), Some(matte), Inverted: false)).ToSeq())
              select combined;

    public Fin<Option<Picture>> Plane(Picture input, EffectContext context) => Masks(input, context).Bind(masks => Plane(masks, context.Extent));

    internal static Fin<Option<Picture>> Plane(Seq<Mask> masks, PixelExtent extent)
        => masks switch {
            [] => Option<Picture>.None,
            [{ Inverted: false, Matte: var matte } only] when only.Operation != MaskOperation.Subtract => matte,
            _ => Picture.Table([Vector4.One])
                .Map(texel => new Picture.Filtered(texel, new ImageFilter.Scale(extent, Sampling.Nearest)))
                .Map(full => Some<Picture>(BlendingMode.Normal.Composite(full, full, 1f, masks, AlphaComposition.DestIn))),
        };
}

public sealed record CoverageLayer(CoverageSource Source) {
    private static readonly uint s_stream = HashSeed.Named("mask");

    [Description("How this layer joins the layers above it")] public MaskOperation Operation { get; init; } = MaskOperation.Multiply;
    public bool Inverted { get; init; }
    [Description("Curve the coverage passes through")] public ResponseCurve Response { get; init; } = ResponseCurve.Identity;

    public static implicit operator CoverageLayer(CoverageSource source) => new(source);

    internal Fin<Option<Mask>> Mask(Picture input, EffectContext context)
        => from found in Source.Plane(input, context with { Stream = s_stream })
           from shaped in found.Traverse(plane => Response == ResponseCurve.Identity ? plane : Curve.Map(Picture (curve) => new Picture.Point(plane, curve))).As()
           select shaped.Map(plane => new Mask(Operation, new MaskKey.Lightness(context.Working), Some(plane), Inverted));

    private Fin<ColorTransform.ChannelCurve> Curve
        => Lut1D.From(Fraction.Partition(257).Map(at => (float)Response.At(at)).Bind(static level => Seq(level, level, level)).ToArray(), Vector3.Zero, Vector3.One)
            .Map(static table => new ColorTransform.ChannelCurve(table));
}
