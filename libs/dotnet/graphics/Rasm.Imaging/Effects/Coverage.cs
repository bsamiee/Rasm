using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Values;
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

    public Fin<Seq<Mask>> Masks(PixelPass input, EffectContext context) => Layers.Traverse(layer => layer.Mask(input, context)).As().Map(static masks => masks.Somes());

    internal Fin<Seq<Mask>> Masks(PixelPass input, EffectContext context, Coverage modulation)
        => modulation.Layers.IsEmpty ? Masks(input, context)
            : Layers.IsEmpty ? modulation.Masks(input, context)
            : from placement in Masks(input, context)
              from strength in modulation.Masks(input, context)
              from combined in placement.IsEmpty ? strength
                  : strength.ForAll(static mask => mask.Operation == MaskOperation.Multiply) ? placement + strength
                  : Plane(strength, context.Extent).Map(plane => placement +
                      plane.Map(matte => new Mask(MaskOperation.Multiply, new MaskKey.Lightness(context.Working), Some(matte), Inverted: false)).ToSeq())
              select combined;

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
    private static readonly ColorEncoding s_linearSrgb = new(Gamut.StandardRgb, new Transfer.Linear());
    private static readonly PixelExtent s_skyProfile = PixelExtent.Validated(4, 1).ThrowIfFail();

    // --- [PLACES]

    public sealed record Ramp([property: Description("Coverage rises from 0 at the first point to 1 at the second")] UnitLine Along) : CoverageSource {
        public static Ramp Default { get; } = new(new UnitLine(UnitPoint.Top, UnitPoint.Bottom));
    }

    public sealed record Shape(ShapePrimitive Region, [property: Description("Distance in from the outline where coverage is whole")] ShortSideLength Feather) : CoverageSource {
        public static Shape Default { get; } = new(ShapePrimitive.Default, ShortSideLength.Create(0.35f));
    }

    public sealed record Clouds(NoiseSource Noise, int Seed = 0, float FourthCoordinate = 0f) : CoverageSource {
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
        [property: Description("Softness of the coverage transition around each bound")][property: Range(0d, 2d)] float Softness = 1f) : CoverageSource {
        public static Light Default { get; } = new(EdgeChannel.Luma, new LevelRange(Metering.MiddleGray, float.PositiveInfinity));

        [Description("Increase continuously between two positive luminance bounds, spaced in stops")]
        public bool LuminanceRamp { get; init; }
    }

    public sealed record Color(HueRange Range) : CoverageSource {
        public static Color Default { get; } = new(HueRange.Open);

        public static Color GreenScreen { get; } = Screen(Vector3.UnitY).ThrowIfFail();

        [Description("Key the source picture before grading")]
        public bool FromSource { get; init; }

        public static Fin<Color> Screen(Vector3 light, float tolerance = 0.18f, float softness = 0.12f) => HueRange.Screen(light, tolerance, softness).Map(static range => new Color(range));

        public static Fin<Color> Hue(Vector3 light, float width, float feather)
            => from chromatic in Fault.Unless(HueRange.HasHue(light), ImagingReason.Range, light)
               from range in HueRange.TryCreate(Vector3.Zero, new Vector3(width, float.PositiveInfinity, float.PositiveInfinity),
                   new Vector3(feather, 0f, 0f), out HueRange? made, out Fault<ImagingReason>? fault) ? Fin.Succ(made) : fault
               from sampled in range.Around(light)
               select new Color(sampled);
    }

    public sealed record Peaks(
        [property: Description("Radius of the largest peak")] ShortSideLength Size,
        [property: Description("Stops a peak stands above the ring around it at its own size")][property: Range(0d, 10d)] float Stops,
        [property: Description("Stops below the brightest light of the picture where peaks end")][property: Range(0d, 10d)] float Within) : CoverageSource {
        public static Peaks Default { get; } = new(ShortSideLength.Create(0.01f), 1f, 1.5f);
    }

    // --- [SCENE]

    public sealed record Sky(
        [property: Description("Distance where the sky begins. Where depth is unknown the sky is keyed perceptually from the picture and refined at edges")]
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
                    noise, frame, clouds.Clock.At(context).Held.TotalSeconds, HashSeed.Of(NoiseSequence.Coverage, clouds.Seed), clouds.FourthCoordinate))
                select Some(plane),
            Scattered { Elements: var elements, Softness: var softness, Clock: var clock } =>
                from placed in context.Scattered(input, elements, NoiseSequence.Coverage, clock.At(context).Held)
                from plane in Coarse(context, _ => new ProceduralField.ScatterCoverage(placed, softness))
                select Some(plane),
            Image { Path: var path } => path.Traverse(context.Image).As().Map(found => found.Map(frame => Leveled(
                new PixelPass.Filtered(PixelPass.Of(frame.As(new PixelContent.Values())), new ImageFilter.Scale(context.Extent, Sampling.Linear)),
                context.Working.Luminance, 0f, 1f))),
            Light { LuminanceRamp: true, Channel: var channel, Levels: var stops } =>
                Fault.Unless(channel == EdgeChannel.Luma && stops.Low is > 0f && float.IsFinite(stops.High) && float.Log2(stops.High) > float.Log2(stops.Low),
                    ImagingReason.Range, stops)
                .Map(_ => Some(ProjectedLevel(Linear(input.Straight, context), context.Working.Luminance, [
                    new ColorTransform.Log(LogCurve.Allocation(float.Log2(stops.Low), float.Log2(stops.High), 0f)),
                    new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))),
                ]))),
            Light { Channel: var channel, Levels: var levels, Softness: var softness } =>
                !float.IsFinite(levels.Low) && !float.IsFinite(levels.High)
                    ? Option<PixelPass>.None
                    : Some(context.Field(new ProceduralField.LevelKey(Linear(input, context), channel.Plane(context.Working), levels, softness))),
            Color { Range: var range, FromSource: var fromSource } =>
                Some(KeyedColor((fromSource ? context.SourceColor : None).IfNone((input, context.Encoding)), range)),
            Peaks { Size: var size, Stops: var stops, Within: var within } =>
                Some<PixelPass>(Peaked(input, size.Pixels(context.Extent) / (4d * double.Sqrt(2d)), stops, within, context)),
            Sky { Beyond: var beyond } => context.Guide(GuideRole.Depth)
                .Match<Fin<PixelPass>>(
                    Some: depth => context.Field(new ProceduralField.GeometryKey(depth, (float)beyond.Meters / 2f, (float)beyond.Meters)),
                    None: () => KeyedSky(input, context))
                .Map(static plane => Some(plane)),
            Distance { Near: var near, Far: var far } => context.Required(GuideRole.Depth)
                .Map(depth => Some(context.Field(new ProceduralField.GeometryKey(depth, (float)near.Meters, (float)far.Meters)))),
            Elevation { Low: var low, High: var high } =>
                from depth in context.Required(GuideRole.Depth)
                from camera in context.View
                select Some(context.Field(new ProceduralField.GeometryKey(
                    new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity)),
                    (float)low.Meters, (float)high.Meters, Axis: Some(Vector3.UnitZ), Depth: Some(depth)))),
            Facing { Toward: var toward, Within: var within } =>
                from valid in Fault.Unless(
                    float.IsFinite(toward.X) && float.IsFinite(toward.Y) && float.IsFinite(toward.Z) && toward.LengthSquared() > 0f,
                    ImagingReason.Range, toward)
                from normal in context.Required(GuideRole.Normal)
                let edge = float.Cos((float)within.Radians)
                select Some(context.Field(new ProceduralField.GeometryKey(normal, edge, float.Lerp(edge, 1f, 0.5f), Axis: Some(Vector3.Normalize(toward))))),
            Objects { Ids: var ids } => Owned(GuideRole.ObjectId, ids, context),
            Materials { Ids: var ids } => Owned(GuideRole.MaterialId, ids, context),
            Subject => context.Subject.ToFin(Fault.Of(ImagingReason.Missing, nameof(context.Subject))).Map(static plane => Some(plane)),
        };

    // --- [PLANES]

    private static PixelPass Linear(PixelPass input, EffectContext context) => context.Formed ? new PixelPass.Point(input, context.Signal.Decode) : input;

    private static PixelPass LinearSrgb(PixelPass input, EffectContext context) => context.Encoding == s_linearSrgb ? input : new PixelPass.Point(input, context.Encoding.To(s_linearSrgb));

    private static PixelPass KeyedColor((PixelPass Pass, ColorEncoding Encoding) source, HueRange range)
        => new PixelPass.Point(source.Pass.Straight, ColorTransform.Of([
            source.Encoding.Transfer.Decode, range.Weight(GradingStyle.Linear, source.Encoding.Gamut),
        ])).Opaque;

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
        => ProjectedLevel(plane, weights, [new ColorTransform.Range(Some((low, 0f)), Some((high, 1f)))]);

    private static PixelPass ProjectedLevel(PixelPass plane, Vector3 weights, Seq<ColorTransform> transforms)
        => new PixelPass.Point(plane, ColorTransform.Of([
            new ColorTransform.Affine(new Matrix4x4(
                weights.X, weights.X, weights.X, 0f, weights.Y, weights.Y, weights.Y, 0f, weights.Z, weights.Z, weights.Z, 0f, 0f, 0f, 0f, 1f)),
            .. transforms,
        ])).Opaque;

    private static PixelPass KeyedSky(PixelPass input, EffectContext context) {
        PixelPass linear = LinearSrgb(input.Straight, context);
        PixelPass profile = new PixelPass.Generated(s_skyProfile, new ProceduralField.SkyProfile(linear));
        return context.Field(new ProceduralField.SkyKey(linear, profile));
    }

    private static PixelPass.Generated Peaked(PixelPass input, double sigma, float stops, float within, EffectContext context) {
        int step = int.Clamp(int.CreateSaturating(double.Round(sigma, MidpointRounding.AwayFromZero)), 1, context.Extent.ShortSide);
        PixelExtent extent = step is 1 ? context.Extent : PixelExtent.Validated(context.Extent.Width / step, context.Extent.Height / step).ThrowIfFail();
        PixelPass scaled = step is 1 ? input : new PixelPass.Filtered(input, new ImageFilter.Scale(extent, Sampling.Linear));
        PixelPass light = Linear(scaled.Straight, context);
        double scale = sigma * extent.ShortSide / context.Extent.ShortSide;
        PixelPass Blurred(double width) => new PixelPass.Filtered(light, new ImageFilter.Gaussian(width, WrapMode.Clamp));
        return new PixelPass.Generated(extent, new ProceduralField.Peaks(
            light, Blurred(scale), Blurred(2d * scale), Blurred(4d * scale), Blurred(8d * scale),
            new PixelPass.Measured(light, new Measurement.Luminance(FrameStatistic.Maximum, context.Working)), stops, within, context.Working));
    }

    private static Fin<Option<PixelPass>> Owned(GuideRole role, Seq<Guid> ids, EffectContext context)
        => from guide in context.Required(role)
           from matte in PositionalOperation.Matte.Of(guide, toMap(ids.Choose(context.Owners.Find).Distinct().Map(static index => (index, Vector3.One))))
           select Some(matte.Opaque);
}
