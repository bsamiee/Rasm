using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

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

    // --- [NAMED]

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
            Response = ToneCurve.Validated([
                new UnitPoint(Fraction.Clamped(0.42f), Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.Half), new UnitPoint(Fraction.Clamped(0.58f), Fraction.MaxValue),
            ]).ThrowIfFail(),
        });
    public static Coverage Clusters { get; } = CoverageSource.Scattered.Default;

    public static Seq<(string Name, Coverage Place)> Named { get; } = toSeq(typeof(Coverage).GetProperties(BindingFlags.Public | BindingFlags.Static))
        .Choose(static property => property.GetValue(null) is Coverage place ? Some((property.Name, place)) : None)
        .Strict();

    public static implicit operator Coverage(CoverageSource source) => new([new CoverageLayer(source)]);

    // --- [TITLES]

    public string Title(Func<Guid, Option<string>> ownerName, Func<UnitsNet.Length, string> formatLength, bool brief = false, Option<CultureInfo> culture = default) {
        CultureInfo language = culture.IfNone(CultureInfo.CurrentCulture);
        return Layers switch {
            [] => brief ? "" : "the whole picture",
            [var first] => Phrase(first, ownerName, formatLength, brief, language),
            [var first, ..] when brief => $"{Phrase(first, ownerName, formatLength, brief, language)} and more",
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

    public Fin<Seq<Mask>> Masks(PixelPass input, EffectContext context) => Layers.Traverse(layer => layer.Mask(input, context)).As().Map(static masks => masks.Somes());

    public Fin<Option<PixelPass>> Plane(PixelPass input, EffectContext context) => Masks(input, context).Bind(masks => Plane(masks, context.Extent));

    internal static Fin<Option<PixelPass>> Plane(Seq<Mask> masks, PixelExtent extent)
        => masks switch {
            [] => Option<PixelPass>.None,
            [{ Inverted: false, Matte: var matte } only] when only.Operation != MaskOperation.Subtract => matte,
            _ => PixelPass.Table([Vector4.One])
                .Map(texel => new PixelPass.Filtered(texel, new ImageFilter.Scale(extent, Sampling.Nearest)))
                .Map(full => Some<PixelPass>(BlendingMode.Normal.Composite(full, full, 1f, masks, AlphaComposition.DestIn))),
        };
}

public sealed record CoverageLayer(CoverageSource Source) {
    [Description("How this layer joins the layers above it")] public MaskOperation Operation { get; init; } = MaskOperation.Multiply;
    public bool Inverted { get; init; }
    [Description("Curve the coverage passes through")] public ToneCurve Response { get; init; } = ToneCurve.Identity;

    public static implicit operator CoverageLayer(CoverageSource source) => new(source);

    internal Fin<Option<Mask>> Mask(PixelPass input, EffectContext context)
        => from found in Source.Plane(input, context)
           from shaped in found.Traverse(plane => Response == ToneCurve.Identity ? plane : Curve.Map(PixelPass (curve) => new PixelPass.Point(plane, curve))).As()
           select shaped.Map(plane => new Mask(Operation, new MaskKey.Lightness(context.Working), Some(plane), Inverted));

    private Fin<ColorTransform.ChannelCurve> Curve
        => Lut1D.From(Fraction.Partition(257).Map(at => (float)Response.At(at)).Bind(static level => Seq(level, level, level)).ToArray(), Vector3.Zero, Vector3.One)
            .Map(static table => new ColorTransform.ChannelCurve(table));
}

public closed record CoverageSource {
    private const int Turns = 8;

    // --- [PLACES]

    public sealed record Ramp([property: Description("Coverage rises from 0 at the first point to 1 at the second")] UnitLine Along) : CoverageSource {
        public static Ramp Default { get; } = new(new UnitLine(UnitPoint.Top, UnitPoint.Bottom));
    }

    public sealed record Shape(ShapePrimitive Region, [property: Description("Distance in from the outline where coverage is whole")] ShortSideLength Feather) : CoverageSource {
        public static Shape Default { get; } = new(ShapePrimitive.Default, ShortSideLength.Create(0.35f));
    }

    public sealed record Clouds(NoiseSource Noise, int Seed = 0) : CoverageSource {
        public static Clouds Default { get; } = new(NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(4f, 0.5f, 2f), 0.4f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(0.45f),
            ScaleY = ShortSideLength.Create(0.3f),
        });

        public EffectClock Clock { get; init; } = EffectClock.Default;
    }

    public sealed record Scattered(
        Scatter Elements, [property: Description("0 draws sharp discs, 1 discs that fade from their center")][property: Range(0d, 1d)] float Softness = 1f)
        : CoverageSource {
        public static Scattered Default { get; } = new(new Scatter(ShortSideLength.Create(0.34f), ShortSideLength.Create(0.075f)) { Density = 0.6f, Growth = 1f });

        public EffectClock Clock { get; init; } = EffectClock.Default;
    }

    public sealed record Image(Option<string> Path = default) : CoverageSource;

    // --- [LIGHT]

    public sealed record Light(
        EdgeChannel Channel,
        LevelRange Levels,
        [property: Description("Width coverage rises over, as a share of the level it rises at")][property: Range(0d, 2d)] float Softness = 1f) : CoverageSource {
        public static Light Default { get; } = new(EdgeChannel.Luma, new LevelRange(Metering.MiddleGray, float.PositiveInfinity));
    }

    public sealed record Color(HueRange Range) : CoverageSource {
        public static Color Default { get; } = new(HueRange.Open);

        public static Color GreenScreen { get; } = new(HueRange.Create(new(0.5f, 1f, 0f), new(0.22f, 1.98f, float.PositiveInfinity), new(0.12f, 0f, 0f)));
    }

    public sealed record Peaks(
        [property: Description("Radius of the largest peak")] ShortSideLength Size,
        [property: Description("Stops a peak stands above the ring around it at its own size")][property: Range(0d, 10d)] float Stops,
        [property: Description("Stops below the brightest light of the picture where peaks end")][property: Range(0d, 10d)] float Within) : CoverageSource {
        public static Peaks Default { get; } = new(ShortSideLength.Create(0.01f), 1f, 0.25f);
    }

    // --- [SCENE]

    public sealed record Sky(
        [property: Description("Distance where the sky begins. Where depth is unknown the sky is keyed from the picture, grown from its top edge through light like the sky's")]
        UnitsNet.Length Beyond) : CoverageSource {
        public static Sky Default { get; } = new(UnitsNet.Length.FromKilometers(1));
    }

    public sealed record Distance(
        [property: Description("Distance where coverage is 0")] UnitsNet.Length Near,
        [property: Description("Distance where coverage is whole")] UnitsNet.Length Far) : CoverageSource {
        public static Distance Default { get; } = new(UnitsNet.Length.FromMeters(5), UnitsNet.Length.FromMeters(50));
    }

    public sealed record Elevation(
        [property: Description("Height where coverage is 0")] UnitsNet.Length Low,
        [property: Description("Height where coverage is whole")] UnitsNet.Length High) : CoverageSource {
        public static Elevation Default { get; } = new(UnitsNet.Length.Zero, UnitsNet.Length.FromMeters(10));
    }

    public sealed record Facing(Vector3 Toward, [property: Description("Angle from that direction where coverage ends")] Angle Within) : CoverageSource {
        public static Facing Default { get; } = new(Vector3.UnitZ, Angle.FromDegrees(30));
    }

    public sealed record Objects(Seq<Guid> Ids = default) : CoverageSource;

    public sealed record Materials(Seq<Guid> Ids = default) : CoverageSource;

    public sealed record Subject : CoverageSource;

    // --- [LOWERING]

    public EffectNeeds Needs
        => this switch {
            Ramp or Shape or Light or Color or Peaks => EffectNeeds.None,
            Clouds clouds => clouds.Noise.Animated ? clouds.Clock.Needs : EffectNeeds.None,
            Scattered { Elements: var elements, Clock: var clock } => elements.Timed(clock),
            Image { Path: var path } => new() { Images = path.ToSeq() },
            Distance or Elevation or Sky => new() { Guides = [GuideRole.Depth] },
            Facing => new() { Guides = [GuideRole.Normal] },
            Objects { Ids: var ids } => new() { Guides = [GuideRole.ObjectId], Owners = ids },
            Materials { Ids: var ids } => new() { Guides = [GuideRole.MaterialId], Owners = ids },
            Subject => new() { Subject = true },
        };

    internal Fin<Option<PixelPass>> Plane(PixelPass input, EffectContext context)
        => this switch {
            Ramp { Along: var along } => Ramped(along, context).Map(static plane => Some(plane)),
            Shape { Region: var region, Feather: var feather } =>
                from field in region.Field(context.Extent)
                from plane in Regioned(new DistanceField.Inverted(field), feather, context)
                select Some(plane),
            Clouds clouds =>
                from noise in clouds.Noise.Validated()
                from plane in Coarse(context, frame => new ProceduralField.Noise(
                    noise, frame, clouds.Clock.At(context).Held.TotalSeconds, HashSeed.Of(NoiseSequence.Coverage, clouds.Seed)))
                select Some(plane),
            Scattered { Elements: var elements, Softness: var softness, Clock: var clock } =>
                from placed in context.Scattered(input, elements, NoiseSequence.Coverage, clock.At(context).Held)
                from plane in Coarse(context, _ => new ProceduralField.ScatterCoverage(placed, softness))
                select Some(plane),
            Image { Path: var path } => path.Traverse(context.Image).As().Map(found => found.Map(frame => Leveled(
                new PixelPass.Filtered(PixelPass.Of(frame.As(new PixelContent.Values())), new ImageFilter.Scale(context.Extent, Sampling.Linear)),
                context.Working.Luminance, 0f, 1f))),
            Light { Channel: var channel, Levels: var levels, Softness: var softness } => Windowed(
                new PixelPass.Positional(
                    new PixelPass.Positional(input, new PositionalOperation.Unpremultiply()), new PositionalOperation.EdgeSource(channel.Plane(context.Working))).Opaque,
                levels, softness),
            Color { Range: var range } => Some(new PixelPass.Point(
                input.Straight, ColorTransform.Of([context.Signal.Decode, range.Weight(GradingStyle.Linear, context.Working)])).Opaque),
            Peaks { Size: var size, Stops: var stops, Within: var within } =>
                Some<PixelPass>(Peaked(input, size.Pixels(context.Extent) / (4d * double.Sqrt(2d)), stops, within, context)),
            Sky { Beyond: var beyond } => context.Guide(GuideRole.Depth)
                .Match<Fin<PixelPass>>(Some: depth => Leveled(depth, new Vector3(1f / 3f), (float)beyond.Meters / 2f, (float)beyond.Meters), None: () => Keyed(input, context))
                .Map(plane => Some(Leveled(
                    new PixelPass.Filtered(plane, new ImageFilter.Guided(input.Straight, 4 * int.Max(2, context.Extent.ShortSide / 360) + 1, 1e-3f)),
                    Vector3.UnitX, 0.15f, 0.85f))),
            Distance { Near: var near, Far: var far } => context.Required(GuideRole.Depth)
                .Map(depth => Some(Leveled(depth, new Vector3(1f / 3f), (float)near.Meters, (float)far.Meters))),
            Elevation { Low: var low, High: var high } =>
                from depth in context.Required(GuideRole.Depth)
                from camera in context.View
                select Some(Leveled(
                    new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity)), Vector3.UnitZ, (float)low.Meters, (float)high.Meters)),
            Facing { Toward: var toward, Within: var within } =>
                from normal in context.Required(GuideRole.Normal)
                let edge = float.Cos((float)within.Radians)
                select Some(Leveled(normal, Vector3.Normalize(toward), edge, float.Lerp(edge, 1f, 0.5f))),
            Objects { Ids: var ids } => Owned(GuideRole.ObjectId, ids, context),
            Materials { Ids: var ids } => Owned(GuideRole.MaterialId, ids, context),
            Subject => context.Subject.ToFin(Fault.Of(ImagingReason.Missing, nameof(context.Subject))).Map(static plane => Some(plane)),
        };

    // --- [PLANES]

    private static Fin<PixelPass> Coarse(EffectContext context, Func<Matrix3x2, ProceduralField> field)
        => PixelExtent.Validated((context.Extent.Width + 3) / 4, (context.Extent.Height + 3) / 4).Map(PixelPass (extent) => new PixelPass.Generated(extent, field(
            Matrix3x2.CreateTranslation(new Vector2(0.5f))
                * Matrix3x2.CreateScale((float)context.Extent.Width / extent.Width, (float)context.Extent.Height / extent.Height)
                * Matrix3x2.CreateTranslation(new Vector2(-0.5f))
                * FieldPlacement.Default.Frame(context.Extent))));

    private static Fin<PixelPass> Regioned(DistanceField region, float feather, EffectContext context)
        => Coarse(context, frame => new ProceduralField.Focus(region, frame, float.Max(feather, 1f / context.Extent.ShortSide), 1, 1f));

    private static Fin<PixelPass> Ramped(UnitLine along, EffectContext context) {
        Vector2 start = DistanceField.Point(context.Extent, along.From);
        Vector2 run = DistanceField.Point(context.Extent, along.To) - start;
        return Regioned(DistanceField.HalfPlane(context.Extent, start, Angle.FromRadians(double.Atan2(run.Y, run.X))), run.Length(), context);
    }

    private static PixelPass Leveled(PixelPass plane, Vector3 weights, float low, float high)
        => new PixelPass.Point(plane, ColorTransform.Of([
            new ColorTransform.Affine(new Matrix4x4(
                weights.X, weights.X, weights.X, 0f, weights.Y, weights.Y, weights.Y, 0f, weights.Z, weights.Z, weights.Z, 0f, 0f, 0f, 0f, 1f)),
            new ColorTransform.Range(Some((low, 0f)), Some((high, 1f))),
        ])).Opaque;

    private static Fin<PixelPass> Keyed(PixelPass input, EffectContext context) {
        int cell = int.Max(4, context.Extent.ShortSide / 48);
        PixelPass like = context.Field(new ProceduralField.SkyLikeness(input.Straight, context.Working));
        return from coarse in PixelExtent.Validated((context.Extent.Width + cell - 1) / cell, (context.Extent.Height + cell - 1) / cell)
               let blocks = new PixelPass.Filtered(Eroded(like, 2 * cell + 1), new ImageFilter.Scale(coarse, Sampling.Nearest))
               let open = Swept(blocks, new PixelPass.Point(blocks, new ColorTransform.Affine(Matrix4x4.CreateScale(0f))), coarse)
               let seeded = new PixelPass.Filtered(open, new ImageFilter.Scale(context.Extent, Sampling.Linear))
               let sky = Swept(Eroded(like, 3), seeded, context.Extent)
               select (PixelPass)BlendingMode.Multiply.Composite(like, Dilated(sky, 3), 1f, []);
    }

    private static PixelPass Swept(PixelPass mask, PixelPass reached, PixelExtent extent)
        => Enumerable.Range(0, 2 * Turns).Aggregate(reached, (held, turn) => new PixelPass.Generated(extent, new ProceduralField.SkySweep(mask, held, 1 - turn % 2)));

    private static PixelPass Peaked(PixelPass input, double sigma, float stops, float within, EffectContext context) {
        PixelPass light = input.Straight;
        PixelPass Blurred(double width) => new PixelPass.Filtered(light, new ImageFilter.Gaussian(width, WrapMode.Clamp));
        return context.Field(new ProceduralField.Peaks(
            light, Blurred(sigma), Blurred(2d * sigma), Blurred(4d * sigma), Blurred(8d * sigma),
            new PixelPass.Measured(light, new Measurement.Luminance(FrameStatistic.White, context.Working)), stops, within, context.Working));
    }

    private static PixelPass.Filtered Dilated(PixelPass plane, int width) {
        ImmutableArray<float> probe = [.. Enumerable.Repeat(0f, width)];
        return new PixelPass.Filtered(new PixelPass.Filtered(plane, new ImageFilter.Dilate(width, 1, probe)), new ImageFilter.Dilate(1, width, probe));
    }

    private static PixelPass.Point Eroded(PixelPass plane, int width) => Inverted(Dilated(Inverted(plane), width));

    private static PixelPass.Point Inverted(PixelPass plane) => new(plane, new ColorTransform.Range(Some((0f, 1f)), Some((1f, 0f))));

    private static Option<PixelPass> Windowed(PixelPass plane, LevelRange levels, float softness)
        => Seq((Level: levels.Low, Side: -1f), (Level: levels.High, Side: 1f))
            .Filter(static end => float.IsFinite(end.Level))
            .Map(end => (end.Level, Reach: end.Side * float.Max(float.Abs(end.Level) * softness / 2f, 1e-6f)))
            .Map(end => (PixelPass)new PixelPass.Point(plane, new ColorTransform.Range(Some((end.Level + end.Reach, 0f)), Some((end.Level - end.Reach, 1f)))))
            .Fold(Option<PixelPass>.None, static (held, next) => Some(held.Map(PixelPass (other) => BlendingMode.Multiply.Composite(other, next, 1f, [])).IfNone(next)));

    private static Fin<Option<PixelPass>> Owned(GuideRole role, Seq<Guid> ids, EffectContext context)
        => from guide in context.Required(role)
           from matte in ImageFile.Matte(guide, toMap(ids.Choose(context.Owners.Find).Distinct().Map(static index => (index, Vector3.One))))
           select Some(matte.Opaque);
}
