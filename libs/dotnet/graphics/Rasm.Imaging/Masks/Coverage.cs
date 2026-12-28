using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Reflection;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CoverageSource {
    private static readonly PixelExtent s_skyProfile = PixelExtent.Validated(4, 1).ThrowIfFail();

    // --- [PLACES]

    public sealed record Ramp([property: Description("Coverage rises from 0 at the first point to 1 at the second")] UnitLine Along) : CoverageSource {
        public static Ramp Default { get; } = new(new UnitLine(UnitPoint.Top, UnitPoint.Bottom));
    }

    public sealed record Shape(ShapePrimitive Region, [property: Description("Distance in from the outline where coverage is whole")] ShortSideLength Feather) : CoverageSource {
        public static Shape Default { get; } = new(ShapePrimitive.Default, ShortSideLength.Create(0.35f));
    }

    public sealed record Clouds(NoiseSource Noise, int Seed = 0) : CoverageSource {
        public static Clouds Default { get; } = new(NoiseSource.Default with {
            Octaves = new Octaves { Detail = 4f },
            Distortion = 0.112f,
            ScaleX = ShortSideLength.Create(0.45f),
            ScaleY = ShortSideLength.Create(0.3f),
        });

        public EffectClock Clock { get; init; } = EffectClock.Default;
    }

    public sealed record Scattered(
        Scatter Elements, [property: Description("0 draws sharp discs, 1 discs that fade from their center")][property: Range(0d, 1d)] float Softness = 1f)
        : CoverageSource {
        public static Scattered Default { get; } = new(new Scatter(ShortSideLength.Create(0.34f), ShortSideLength.Create(0.075f)) { Density = 0.6f, Sizes = Distribution.PerLevel(1f, 1) });

        public EffectClock Clock { get; init; } = EffectClock.Default;

        internal Fin<PopulationLayer> Discs(Picture input, EffectContext context)
            => from placed in context.Scattered(input, Elements, Clock.At(context).Held)
               from white in RampTable.From([Vector4.One])
               select new PopulationLayer(new PointPopulation(placed), white) { Softness = Softness, Window = context.Window };
    }

    [Description("Patches of every size, from specks to the reach stated, which cover a share of the picture as soil and wear do")]
    public sealed record Soil(
        [property: Description("Distance across the largest patches")] ShortSideLength Reach, [property: Range(0d, 1d)] float Share = 0.2f, int Seed = 0) : CoverageSource {
        public static Soil Default { get; } = new(ShortSideLength.Create(0.09f));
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
        [property: Description("Radius of the largest peak")][property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] ShortSideLength Size,
        [property: Description("Stops a peak stands above the ring around it at its own size")][property: Range(0d, 10d)] float Stops,
        [property: Description("Stops below the brightest light of the picture where peaks end")][property: Range(0d, 10d)] float Within) : CoverageSource {
        public static Peaks Default { get; } = new(ShortSideLength.Create(0.01f), 1f, 1.5f);
    }

    [Description("Dust, hairs, scratches and dirt that lie on a scan, a print or a film")]
    public sealed record Dust([property: Description("Stops a speck stands out before it counts")][property: Range(0f, 8f), Usual(0.1d, 2d)] float Threshold = 0.3f) : CoverageSource {
        public static Dust Default { get; } = new();

        [Description("Half width of the widest speck, hair or scratch")]
        public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));

        [Description("Times the texture around it a speck has to stand out")]
        [Range(0f, 64f)] public float Isolation { get; init; } = 6f;

        [Description("Share in which dark specks count, as dust on a print")]
        [Range(0f, 1f)] public float Dark { get; init; } = 1f;

        [Description("Share in which bright specks count, as dust on a negative and scratches")]
        [Range(0f, 1f)] public float Bright { get; init; } = 1f;

        [Description("Compares a frame of a shot with the ones before and after it, moved onto it, so fine things of the scene stay. A still is compared with itself alone")]
        public bool Frames { get; init; }

        [Description("Places to protect during the search, such as stars, freckles or the print of a fabric")]
        public Option<Coverage> Kept { get; init; }

        internal DefectSearch Search(EffectContext context, Option<Picture> kept = default) {
            float radius = float.Max(1f, float.Round((float)Radius.Pixels(context.Canvas), MidpointRounding.ToEven));
            return new(Threshold, context.Working) { Spots = radius, Isolation = Isolation, Dark = Dark, Bright = Bright, Reach = 5f * radius, Growth = float.Max(1f, radius / 2f), Kept = kept };
        }

        internal Fin<Picture> Marked(Picture input, EffectContext context) => Kept.Traverse(place => place.Share(input, context)).As().Bind(kept => {
            (Picture light, DefectSearch search) = (context.Decoded(input), Search(context, kept));
            Picture still = new Picture.Filtered(light, search);
            Picture without = new Picture.Filtered(light, new RepairFilter(still) { Widest = Across(context).Map(static pixels => (float)pixels) });
            return (Frames ? context.Beside : Seq<(IEffect State, Picture Light, EffectContext Context)>())
                .Map(beside => beside.Map(held => (Picture: held.Light, Motion: Some(context.Motion(without, held.Light)))).Strict() switch {
                    [] => still,
                    [var first, ..] frames => new Picture.Filtered(light, search with { Frames = Some((first, frames[^1])) }),
                })
                .Map(static marks => new Picture.Positional(marks, new PositionalOperation.Channels(marks, ChannelSource.InputAlpha, ChannelSource.InputAlpha, ChannelSource.InputAlpha, ChannelSource.InputAlpha)).Opaque);
        });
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

    [Description("Regions found in the picture, as the stones of a wall, each covered in one share all over. The share rises with a trait of the region, or with a draw each has for itself")]
    public sealed record Regions(
        [property: Description("Omit for the draw, which runs from 0 to 1")] Option<RegionTrait> Trait = default,
        [property: Description("Trait where coverage is 0")] float Low = 0f,
        [property: Description("Trait where coverage is whole. Equal to the other end it parts the regions in two")] float High = 1f, int Seed = 0) : CoverageSource {
        public static Regions Default { get; } = new();

        [Description("Keys of the regions it may cover. All of them when empty")]
        public Seq<uint> Keys { get; init; }

        internal Field Share(RegionMap found, HashSeed seed) {
            LanguageExt.HashSet<uint> chosen = toHashSet(Keys);
            return found.Number(region => (chosen.IsEmpty || chosen.Contains(region.key), Trait.Map(trait => trait.Of(region)).IfNone(() => seed.Use(region.key).Share)) switch {
                (false, _) => 0f,
                (true, var level) when Low == High => level >= Low ? 1f : 0f,
                (true, var level) => float.Clamp((level - Low) / (High - Low), 0f, 1f),
            });
        }
    }

    [Description("Whether another finds its place the same way, whatever line, range or owners each states. Light counts by the channel it reads")]
    public bool Alike(CoverageSource other)
        => GetType() == other.GetType() && (this is not Light own || other is not Light others || own.Channel == others.Channel);

    // --- [LOWERING]

    public EffectNeeds Needs
        => this switch {
            Ramp or Shape or Soil or Light or Color or Peaks => EffectNeeds.None,
            Clouds clouds => clouds.Noise.Animated ? clouds.Clock.Needs : EffectNeeds.None,
            Scattered { Elements: var elements, Clock: var clock } => elements.Timed(clock),
            Image { Path: var path } => new() { Images = path.ToSeq() },
            Distance or Elevation => new() { Guides = [PlaneRole.Depth] },
            Dust { Frames: var frames, Kept: var kept } => new EffectNeeds { Shot = frames, Time = frames } + kept.Map(static place => place.Needs).IfNone(EffectNeeds.None),
            Sky => new() { OptionalGuides = [PlaneRole.Depth] },
            Facing => new() { Guides = [PlaneRole.Normal] },
            Objects { Ids: var ids } => new() { Guides = [PlaneRole.ObjectId], Owners = ids },
            Materials { Ids: var ids } => new() { Guides = [PlaneRole.MaterialId], Owners = ids },
            Subject => new() { Subject = true },
            Regions => new() { Regions = true },
        };

    [Description("How far finding the place reads around a pixel, none when the whole picture decides it")]
    internal Option<EffectReach> ReachOf(EffectContext context)
        => this switch {
            Ramp or Shape or Soil or Image or Light or Color or Distance or Elevation or Facing or Objects or Materials or Subject or Regions => new EffectReach(0),
            Clouds => new EffectReach(4, 4),
            Dust { Frames: false } dust =>
                from reads in context.Reads
                from place in dust.Kept.Traverse(kept => kept.Reach(context)).As()
                from found in reads(dust.Search(context, place.Map(static _ => (Picture)new Picture.Frame()))).ToOption()
                select found + place.IfNone(new EffectReach(0)),
            Sky => context.Guide(PlaneRole.Depth).Map(static _ => new EffectReach(0)),
            Scattered scattered => scattered.Discs(new Picture.Frame(), context).ToOption().Bind(layer => layer.Reach(context)),
            Dust or Peaks => None,
        };

    [Description("Pixels across the widest thing it covers, none where nothing but the picture tells")]
    internal Option<double> Across(EffectContext context) {
        return this switch {
            Shape { Region: var region } => region.Across(context.Canvas),
            Dust dust => Marked(dust.Search(context)),
            Ramp or Soil or Light or Color or Distance or Elevation or Facing or Objects or Materials or Subject or Regions or Clouds or Sky or Scattered or Image or Peaks => None,
        };

        static double Marked(DefectSearch search) => 2d * (search.Spots + search.Growth);
    }

    internal Fin<Option<Picture>> Plane(Picture input, EffectContext context)
        => this switch {
            Ramp { Along: var along } => Some(context.Drawn(FieldPlacement.Default
                .Way(context.Canvas, DistanceField.Point(context.Canvas, along.From), DistanceField.Point(context.Canvas, along.To)).Y.Through((0f, 0f), (1f, 1f)))),
            Shape { Region: var region, Feather: var feather } =>
                from field in region.Field(context.Canvas)
                from inside in new DistanceField.Inverted(field).Drawn(FieldPlacement.Default, context.Canvas)
                select Some(context.Drawn(inside.Through((0f, 0f), (float.Max(feather, 1f / context.Canvas.ShortSide), 1f)))),
            Clouds clouds =>
                PixelExtent.Validated((context.Extent.Width + 3) / 4, (context.Extent.Height + 3) / 4).Map(extent => Some(context.Drawn(
                    clouds.Noise.Share(context.Seeded(clouds.Seed), FieldPlacement.Default, context.Canvas), clouds.Clock.At(context).Held.TotalSeconds, extent))),
            Scattered scattered => scattered.Discs(input, context).Map(layer => Some(context.Generated(layer))),
            Soil { Reach: var reach, Share: var share, Seed: var seed } => Some(context.Drawn(new Patches(reach, share).Drawn(context.Seeded(seed)))),
            Image { Path: var path } => path.Traverse(context.Image).As().Map(found => found.Map(frame =>
                Leveled(context.Drawn(Field.Of(Some(Fitted(frame, context.Canvas)), Sampling.Linear)), context.Working.Luminance, 0f, 1f))),
            Light { LuminanceRamp: true, Channel: var channel, Levels: var stops } =>
                Fault.Unless(channel == EdgeChannel.Luma && stops.Low is > 0f && float.IsFinite(stops.High) && float.Log2(stops.High) > float.Log2(stops.Low),
                    ImagingReason.Range, stops)
                .Map(_ => Some(ProjectedLevel(context.Decoded(input.Straight), context.Working.Luminance, [
                    new ColorTransform.Log(LogCurve.Allocation(float.Log2(stops.Low), float.Log2(stops.High), 0f)),
                    new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))),
                ]))),
            Light { Channel: var channel, Levels: var levels, Softness: var softness } =>
                !float.IsFinite(levels.Low) && !float.IsFinite(levels.High)
                    ? Option<Picture>.None
                    : Some(Keyed(context.Decoded(input), Leveled(channel, context.Working, levels, softness))),
            Color { Range: var range, FromSource: var fromSource } =>
                Some(KeyedColor((fromSource ? context.SourceColor : None).IfNone((input, context.Encoding)), range)),
            Peaks { Size: var size, Stops: var stops, Within: var within } =>
                Some(context.Generated(new PeakKey(context.Decoded(input), (float)size.Pixels(context.Canvas), stops, within, context.Working))),
            Dust dust => dust.Marked(input, context).Map(static marks => Some(marks)),
            Sky { Beyond: var beyond } => context.Guide(PlaneRole.Depth)
                .Match<Fin<Picture>>(
                    Some: depth => Keyed(depth, MaskKey.Rising(PixelMeasure.Red, (float)beyond.Meters / 2f, (float)beyond.Meters)),
                    None: () => KeyedSky(input, context))
                .Map(static plane => Some(plane)),
            Distance { Near: var near, Far: var far } => context.Required(PlaneRole.Depth)
                .Map(depth => Some(Keyed(depth, MaskKey.Rising(PixelMeasure.Red, (float)near.Meters, (float)far.Meters)))),
            Elevation { Low: var low, High: var high } =>
                from depth in context.Required(PlaneRole.Depth)
                from camera in context.View
                select Some<Picture>(new Picture.Masked(new Picture.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity)), [
                    new Mask(MaskOperation.Multiply, MaskKey.Rising(PixelMeasure.Light, (float)low.Meters, (float)high.Meters) with { Axis = Vector3.UnitZ }, None, Inverted: false),
                    new Mask(MaskOperation.Multiply, new MaskKey(PixelMeasure.Distance) { Levels = Some(new LevelRange(float.NegativeInfinity, float.PositiveInfinity)) }, Some(depth), Inverted: false),
                ])),
            Facing { Toward: var toward, Within: var within } =>
                from valid in Fault.Unless(
                    float.IsFinite(toward.X) && float.IsFinite(toward.Y) && float.IsFinite(toward.Z) && toward.LengthSquared() > 0f,
                    ImagingReason.Range, toward)
                from normal in context.Required(PlaneRole.Normal)
                let edge = float.Cos((float)within.Radians)
                select Some(Keyed(normal, MaskKey.Rising(PixelMeasure.Facing, edge, float.Lerp(edge, 1f, 0.5f)) with { Axis = Vector3.Normalize(toward) })),
            Objects { Ids: var ids } => Owned(PlaneRole.ObjectId, ids, context),
            Materials { Ids: var ids } => Owned(PlaneRole.MaterialId, ids, context),
            Subject => context.Subject.ToFin(Fault.Of(ImagingReason.Missing, nameof(context.Subject))).Map(static plane => Some(plane)),
            Regions regions => context.Regions.ToFin(Fault.Of(ImagingReason.Missing, nameof(context.Regions))).Map(found => Some(context.Drawn(regions.Share(found, context.Seeded(regions.Seed))))),
        };

    // --- [PLANES]

    [Description("A picture from a file, made smaller first where it is larger than the one it lies over")]
    private static Picture Fitted(PixelFrame frame, PixelExtent canvas) {
        Picture given = Picture.Of(frame.As(new PixelContent.Values()));
        PixelExtent size = PixelExtent.Validated(int.Min(frame.Extent.Width, canvas.Width), int.Min(frame.Extent.Height, canvas.Height)).ThrowIfFail();
        return size == frame.Extent ? given : new Picture.Filtered(given, new ImageFilter.Scale(size, Resampling.Linear));
    }

    private static Picture KeyedColor((Picture Pass, ColorEncoding Encoding) source, HueRange range)
        => new Picture.Masked(source.Pass.Converted(source.Encoding, ColorEncoding.Linear(source.Encoding.Gamut)), range.Selection(GradingStyle.Linear, source.Encoding.Gamut));

    private static Picture Keyed(Picture picture, MaskKey key) => new Picture.Masked(picture, [new Mask(MaskOperation.Multiply, key, None, Inverted: false)]);

    private static MaskKey Leveled(EdgeChannel channel, Gamut working, LevelRange levels, float softness) {
        return channel.Measure switch {
            PixelMeasure.Hue => new MaskKey(PixelMeasure.Hue) { Levels = Some(levels), Softness = softness * 0.125f },
            var share and (PixelMeasure.Saturation or PixelMeasure.Coverage) => new MaskKey(share) { Levels = Some(levels), Softness = softness * 0.25f },
            var light => new MaskKey(light) { Axis = working.Luminance, Levels = Some(new LevelRange(Stops(levels.Low), Stops(levels.High))), Stops = true, Softness = softness * 0.75f },
        };

        static float Stops(float light) => float.IsFinite(light) ? float.Log2(float.Max(light, 1e-6f)) : light;
    }

    private static Picture Leveled(Picture plane, Vector3 weights, float low, float high)
        => ProjectedLevel(plane, weights, [new ColorTransform.Range(Some((low, 0f)), Some((high, 1f)))]);

    [Description("One weighted sum of its colors in every channel, taken through what follows")]
    internal static Picture ProjectedLevel(Picture plane, Vector3 weights, Seq<ColorTransform> transforms)
        => new Picture.Point(plane, ColorTransform.Of([
            new ColorTransform.Affine(new Matrix4x4(
                weights.X, weights.X, weights.X, 0f, weights.Y, weights.Y, weights.Y, 0f, weights.Z, weights.Z, weights.Z, 0f, 0f, 0f, 0f, 1f)),
            .. transforms,
        ])).Opaque;

    private static Picture KeyedSky(Picture input, EffectContext context) {
        Picture linear = input.Converted(context.Encoding, ColorEncoding.LinearSrgb);
        Picture profile = new Picture.Generated(s_skyProfile, new SkyKeyProfile(linear));
        return context.Generated(new SkyKey(linear, profile));
    }

    private static Fin<Option<Picture>> Owned(PlaneRole role, Seq<Guid> ids, EffectContext context)
        => from guide in context.Required(role)
           from matte in PositionalOperation.Matte.Of(guide, toMap(ids.Choose(context.Owners.Find).Distinct().Map(static index => (index, Vector3.One))))
           select Some(matte.Opaque);
}

public sealed record SkyKeyProfile(Picture Input, float Band = 0.14f, Option<Picture> Matte = default) : PictureGenerator;

public sealed record SkyKey(Picture Input, Picture Profile, float ReachRetention = 0.8f, Option<Picture> Matte = default) : PictureGenerator;

[Description("Where the light of a picture stands above its surroundings. The size is the radius of the largest peak in pixels")]
public sealed record PeakKey(Picture Input, float Size, float Stops, float Within, Gamut Working) : PictureGenerator;

[Description("Takes a backing out of a picture, by how far the backing's own channel stands above the other two. To key in part, mix the result with the picture before it")]
public sealed record ChromaKey(params Seq<Vector3> Backings) : PositionalOperation {
    [Description("The backing alone, lit as it is in the shot, at any size. It takes the place of the lights above")] public Option<Picture> Plate { get; init; }
    [Description("Light the new ground throws on the subject, as a blurred picture of it gives, at any size")] public Option<Picture> Ground { get; init; }
    [Description("Light it throws the same everywhere, where there is no such picture")] public Vector3 Light { get; init; }
    [Description("Where everything is subject whatever its color, in red")] public Option<Picture> Core { get; init; }
    [Description("Where nothing is, in red, as for a rig beyond the edge of the screen")] public Option<Picture> Holdout { get; init; }
    [Description("0 lets more of the backing through glass and smoke, 1 keeps yellows and cyans whole")] public float Balance { get; init; } = 0.5f;
    [Description("Shares of the backing at the ends of the matte: all subject up to the first, nothing else from the second")] public LevelRange Bounds { get; init; } = new(0.1f, 0.9f);
    [Description("Share of the backing's light taken off the subject, which gets as much of the new ground's in its place")] public float Spill { get; init; } = 0.5f;
}

public sealed record Coverage(params Seq<CoverageLayer> Layers) {
    public static Coverage Whole { get; } = new();

    public static Coverage Highlights { get; } = new CoverageSource.Light(EdgeChannel.Luma, new LevelRange(Metering.Light(2d), float.PositiveInfinity));
    public static Coverage Shadows { get; } = new CoverageSource.Light(EdgeChannel.Luma, new LevelRange(float.NegativeInfinity, Metering.Light(-2d)));
    public static Coverage Peaks { get; } = CoverageSource.Peaks.Default;
    public static Coverage Dust { get; } = CoverageSource.Dust.Default;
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

    [Description("The layers that find their place as a source does")]
    public Seq<CoverageLayer> Alike(CoverageSource source) => Layers.Filter(layer => layer.Source.Alike(source)).Strict();

    [Description("Changes one of the layers alike a source, or adds one where there are fewer")]
    public Coverage Edited(CoverageSource source, Func<Option<CoverageLayer>, Option<CoverageLayer>> change, int occurrence = 0)
        => Layers.Map((layer, index) => (Layer: layer, Index: index)).Filter(row => row.Layer.Source.Alike(source)).At(occurrence).Match(
            Some: prior => new Coverage(Layers.Map((layer, index) => index == prior.Index ? change(Some(layer)) : Some(layer)).Somes().Strict()),
            None: () => new Coverage(Layers + change(None).ToSeq()));

    // --- [LOWERING]

    public EffectNeeds Needs => Layers.Fold(EffectNeeds.None, static (needs, layer) => needs + layer.Source.Needs);

    [Description("How far finding the place reads around a pixel, none when the whole picture decides it")]
    public Option<EffectReach> Reach(EffectContext context)
        => Layers.Traverse(layer => layer.Source.ReachOf(context)).As().Map(static reaches => reaches.Fold(new EffectReach(0), static (held, reach) => held | reach));

    [Description("Pixels across the widest thing it covers, none where nothing but the picture tells")]
    internal Option<double> Across(EffectContext context)
        => Layers.Exists(static layer => layer.Operation == MaskOperation.Add) ? None
            : Layers.Filter(static layer => !layer.Inverted && layer.Operation == MaskOperation.Multiply).Choose(layer => layer.Source.Across(context))
                .Fold(Option<double>.None, static (held, pixels) => held.Map(narrower => double.Min(narrower, pixels)) || Some(pixels));

    public Fin<Seq<Mask>> Masks(Picture input, EffectContext context) => Layers.Traverse(layer => layer.Mask(input, context)).As().Map(static masks => masks.Somes());

    internal Fin<Seq<Mask>> Masks(Picture input, EffectContext context, Varying<float> share)
        => from placement in Masks(input, context)
           from followed in share.Follows.Traverse(coverage => coverage.Masks(input, context)).As()
           let strength = followed.IfNone([])
           from combined in share.Least is 0f && (placement.IsEmpty || strength.ForAll(static mask => mask.Operation == MaskOperation.Multiply))
               ? placement + strength
               : Plane(strength, context.Extent).Map(plane => placement + plane.Map(matte => new Mask(MaskOperation.Multiply, MaskKey.Lightness(context.Working),
                   Some(share.Least is 0f ? matte : new Picture.Point(matte, new ColorTransform.Affine(
                       Matrix4x4.CreateScale(1f - share.Least) * Matrix4x4.CreateTranslation(new Vector3(share.Least))))), Inverted: false)).ToSeq())
           select combined;

    public Fin<Option<Picture>> Plane(Picture input, EffectContext context) => Masks(input, context).Bind(masks => Plane(masks, context.Extent));

    internal Fin<Picture> Share(Picture input, EffectContext context)
        => Plane(input, context).Bind(static plane => plane.Match(Some: static held => Fin.Succ(held), None: static () => Picture.Table([Vector4.One])));

    internal static Fin<Option<Picture>> Plane(Seq<Mask> masks, PixelExtent extent)
        => masks switch {
            [] => Option<Picture>.None,
            [{ Inverted: false, Matte: var matte } only] when only.Operation != MaskOperation.Subtract => matte,
            _ => Picture.Table([Vector4.One])
                .Map(texel => new Picture.Filtered(texel, new ImageFilter.Scale(extent, Resampling.Nearest)))
                .Map(full => Some<Picture>(new Picture.Masked(full, masks))),
        };
}

public sealed record CoverageLayer(CoverageSource Source) {
    private static readonly uint s_stream = HashSeed.Named("mask");

    [Description("How this layer joins the layers above it")] public MaskOperation Operation { get; init; } = MaskOperation.Multiply;
    public bool Inverted { get; init; }
    [Description("Curve the coverage passes through")] public ResponseCurve Response { get; init; } = ResponseCurve.Identity;

    public static implicit operator CoverageLayer(CoverageSource source) => new(source);

    public Fraction At(Fraction covered) => Inverted ? Response.At(covered).Complement : Response.At(covered);

    internal Fin<Option<Mask>> Mask(Picture input, EffectContext context)
        => from found in Source.Plane(input, context with { Stream = s_stream })
           from shaped in found.Traverse(plane => Response == ResponseCurve.Identity ? plane : Curve.Map(Picture (curve) => new Picture.Point(plane, curve))).As()
           select shaped.Map(plane => new Mask(Operation, MaskKey.Lightness(context.Working), Some(plane), Inverted));

    private Fin<ColorTransform.ChannelCurve> Curve
        => Lut1D.From(Fraction.Partition(257).Map(at => (float)Response.At(at)).Bind(static level => Seq(level, level, level)).ToArray(), Vector3.Zero, Vector3.One)
            .Map(static table => new ColorTransform.ChannelCurve(table));
}
