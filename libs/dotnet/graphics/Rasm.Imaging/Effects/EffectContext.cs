using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Imaging.Warping;
using Rasm.Storage.Digests;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectSupply {
    public Seq<VolumeGrid> Volumes { get; init; }
    public Seq<SeaRelief> Seas { get; init; }

    public Option<Func<VolumeScene, Picture, EffectContext, Fin<Picture>>> Embers { get; init; }
}

public sealed record EffectContext(PixelExtent Extent, Gamut Working, DisplayDevice Display) {
    public Transfer Signal { get; init; } = new Transfer.Linear();
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }

    public PixelExtent Canvas => Window.Map(static held => held.Extent).IfNone(Extent);

    public Option<(Picture Input, EffectContext Context)> Overview { get; init; }

    internal Func<Fin<Option<(Picture Input, EffectContext Context)>>> Surveyed { get; init; } = static () => Option<(Picture Input, EffectContext Context)>.None;

    internal Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> Sweeps { get; init; }

    internal Func<UInt128, EffectSweep, Option<Seq<Picture>>> Swept { get; init; } = static (_, _) => None;

    internal Point Origin => Window.Map(static held => held.Origin).IfNone(Point.Empty);

    public Option<OutputDepth> Depth { get; init; }
    public double Exposure { get; init; }

    public Option<UnitsNet.Length> PrintWidth { get; init; }

    public Option<Camera> Camera { get; init; }
    public Option<Camera> PreviousCamera { get; init; }
    public Option<SceneLights> Lights { get; init; }
    public HashMap<Guid, ushort> Owners { get; init; }
    public Option<Picture> Subject { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public HashMap<PlaneRole, Picture> Guides { get; init; }
    public Option<(Picture Pass, ColorEncoding Encoding)> SourceColor { get; init; }
    public HashMap<string, PixelFrame> Images { get; init; }
    public HashMap<string, ColorTransform> Luts { get; init; }
    public HashMap<string, PictureSequence> Clips { get; init; }

    public HashMap<Guid, Fin<Func<EffectContext, EffectSupply>>> Solved { get; init; }

    public EffectSupply Supply { get; init; } = new();

    public Option<RegionMap> Regions { get; init; }

    public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }

    public HashMap<SceneSight, (Camera Camera, Picture Depth)> Sights { get; init; }

    internal Option<SkyView> Above { get; init; }

    public Option<Shot> Shot { get; init; }

    internal Func<int, Option<PixelExtent>, Fin<(IEffect State, Picture Input, EffectContext Context)>> Ahead { get; init; } = static (frame, _) => Fault.Of(ImagingReason.Missing, (nameof(Shot), frame));

    internal (Func<UInt128> Key, Func<NodaTime.Duration, Fin<IEffect>> At) Alone { get; init; } = (static () => UInt128.Zero, static time => Fault.Of(ImagingReason.Missing, (nameof(Shot), time)));

    internal Func<int, UInt128> Key { get; init; } = static _ => UInt128.Zero;

    public bool Rendering { get; init; }

    public bool Live { get; init; }

    public Option<Func<GuidePrefilter, Fin<EffectReach>>> Denoiser { get; init; }

    public Option<Func<PictureStep, Fin<EffectReach>>> Reads { get; init; }

    public uint Stream { get; init; }

    public bool DisplayReferred { get; init; }
    public ColorEncoding Encoding => new(Working, Signal);
    public float ReferenceWhite { get; init; } = 1f;
    public BlendingSpace Blending
        => (DisplayReferred, Signal is Transfer.Linear) switch {
            (false, true) => new BlendingSpace.SceneLinear(Working) { White = ReferenceWhite },
            (true, true) => new BlendingSpace.Display(Working) { White = ReferenceWhite },
            (_, false) => new BlendingSpace.Signal(Working),
        };

    // --- [PLACES]

    public Matrix3x2 Frame(FieldPlacement placement)
        => Window.Fold(placement.Frame(Canvas), static (frame, held) => Matrix3x2.CreateTranslation(held.Origin.X, held.Origin.Y) * frame);

    internal Fin<Camera> Flat(FieldPlacement placement, UnitsNet.Length side) {
        float meters = (float)side.Meters;
        Matrix3x2 frame = Frame(placement with { Rotation = UnitsNet.Angle.Zero }) * Matrix3x2.CreateScale(meters);
        Vector2 last = Vector2.Transform(new Vector2(Extent.Width, Extent.Height), frame);
        return ViewWindow.Validated((frame.Translation + last) / 2f, Vector2.Abs(last - frame.Translation)).Map(window => new Camera(
            Matrix4x4.CreateRotationZ(-(float)placement.Rotation.Radians) * new Matrix4x4(1f, 0f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, -1f, 0f, 0f, 0f, -8f * meters, 0f, 1f),
            new LensProjection.Orthographic(Extent, window), None));
    }

    // --- [READS]

    public Option<Picture> Guide(PlaneRole role) => Guides.Find(role);

    internal Fin<Picture> Required(PlaneRole role) => Guide(role).ToFin(Fault.Of(ImagingReason.Missing, role));

    internal Fin<Camera> View => Camera.ToFin(Fault.Of(ImagingReason.Missing, nameof(Camera)));

    internal Fin<Camera> WholeView => View.Bind(camera => Window.Map(held => camera.Around(held.Extent, held.Origin)).IfNone(camera));

    internal Fin<ViewSurface> Surface
        => (View, Required(PlaneRole.Depth)).Apply((camera, depth) => new ViewSurface(camera, depth) {
            Normals = Guide(PlaneRole.Normal), Albedo = Guide(PlaneRole.Albedo), Working = Working, Window = Window, PrintWidth = PrintWidth, Stream = Stream,
            Before = PreviousCamera.Map(previous => (previous, NodaTime.Duration.FromSeconds(1d / Shot.Map(static shot => shot.Rate).IfNone(24d)))),
            Frame = PreviousCamera.Map(_ => uint.CreateTruncating(Number)).IfNone(0u),
        }).As();

    internal Fin<ViewSurface> Sampled(EffectClock clock) => Surface.Map(surface => clock.Hold.IsSome ? surface with { Frame = clock.At(this).Period } : surface);

    public Fin<PixelFrame> Image(string path) => Images.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<ColorTransform> Lut(string path) => Luts.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<PictureSequence> Clip(Clip clip)
        => Clips.Find(clip.Source).ToFin(Fault.Of(ImagingReason.Missing, clip.Source))
            .Map(held => held with { Rate = clip.Rate.IfNone(held.Rate), Picture = index => Lit(held.Picture(index)) });

    private Picture Lit(Picture picture) => picture.Content.Encoding.Fold(picture, (source, stated) => source.Converted(stated, ColorEncoding.Linear(Working)));

    public int Number => Time.Map(Numbered).IfNone(0);

    internal int Numbered(NodaTime.Duration time) => Shot.Map(shot => PictureSequence.At(time, shot.Rate)).IfNone(0);

    internal Option<Shot> Playback => Shot.Filter(shot => !shot.Unstated && Time.IsSome && shot.Contains(Number));

    public Fin<(Picture Input, EffectContext Context)> At(NodaTime.Duration time) => Ahead(Numbered(time), None).Map(static held => (held.Input, held.Context));

    internal Fin<Option<(IEffect State, Picture Input, EffectContext Context)>> Neighbor(int frame)
        => Shot.Filter(shot => shot.Contains(frame)).Match<Fin<Option<(IEffect, Picture, EffectContext)>>>(
            Some: shot => Ahead(frame, None).Map(Some).BindFail(error => shot.Frames.IsSome ? error : Option<(IEffect, Picture, EffectContext)>.None),
            None: static () => Option<(IEffect, Picture, EffectContext)>.None);

    internal Fin<Seq<(IEffect State, Picture Light, EffectContext Context)>> Beside
        => Playback.ToSeq().Bind(shot => Seq(Number - 1, Number + 1).Map(number => (Shot: shot, Number: number)))
            .Traverse(at => Neighbor(at.Number).Map(found => found.Filter(_ => at.Shot.Key(at.Number) != at.Shot.Key(Number)))).As()
            .Map(static found => found.Somes().Map(static held => (held.State, held.Context.Decoded(held.Input), held.Context)).Strict());

    internal Picture Motion(Picture light, Picture other) => Generated(new OpticalFlow(light, other, FlowSettings.Default));

    internal Fin<Option<(Picture Vectors, shading_motion_field Field, float Seconds)>> Since(Picture seen, ColorEncoding encoding)
        => Playback.Traverse(shot => Neighbor(Number - 1).Map(found => {
            Picture before = found.Map(held => held.Input.Converted(held.Context.Encoding, encoding)).IfNone(seen);
            float seconds = (float)(1d / shot.Rate);
            return (Motion(seen, before), ShadingTypes.shading_motion_field_displacement(-seconds), seconds);
        })).As();

    internal Picture Sunlight(SkyView sky, UnitsNet.Length level)
        => Generated(new Sunlight(sky with { Depth = Guide(PlaneRole.Depth) }, level));

    internal Option<Vector3> Sun => Lights.Bind(static lights => lights.Sun.Map(static sun => sun.AsVector3()));

    public Fin<Vector4> Light(Guid light) => Lights.Bind(held => held.Lights.Find(light)).ToFin(Fault.Of(ImagingReason.Missing, light));

    internal EffectContext Moved(Warp warp) {
        Warp plain = warp with { Softened = None, Fringe = None, Dispersion = 0f, Earlier = [] };
        return this with {
            Guides = Guides.Map((role, plane) => plane.Through(plain, role)),
            Subject = Subject.Map(plane => plane.Through(plain, PlaneRole.Mask)),
            SourceColor = SourceColor.Map(source => (source.Pass.Through(plain), source.Encoding)),
            Regions = Regions.Filter(held => Window.IsNone && held.Extent == Extent).Map(held => held.Moved(plain)),
        };
    }

    internal XxHash128 Settled(XxHash128 digest) {
        XxHash128 written = digest.Integer(BitConverter.DoubleToUInt64Bits(Exposure)).Flag(Rendering).Flag(Live).Flag(DisplayReferred).Single(ReferenceWhite)
            .Optional(PrintWidth, static (held, width) => held.Integer(BitConverter.DoubleToUInt64Bits(width.Meters))).Integer(BitConverter.DoubleToUInt64Bits(Display.Peak.Nits)).Matrix(Display.LimitingGamut.ToXyz);
        Encoding.AppendDigest(written);
        Display.Encoding.AppendDigest(written);
        return written
            .Rows(toSeq(Enumerable.OrderBy(Images.AsIterable(), static file => file.Key, StringComparer.Ordinal)), static (held, file) => held.Text(file.Key).Integer(file.Value.Digest))
            .Rows(toSeq(Enumerable.OrderBy(Luts.AsIterable(), static file => file.Key, StringComparer.Ordinal)), static (held, file) => held.Text(file.Key).Integer(RuntimeHelpers.GetHashCode(file.Value)))
            .Rows(toSeq(Enumerable.OrderBy(Clips.AsIterable(), static file => file.Key, StringComparer.Ordinal)), static (held, file) => held.Text(file.Key).Integer(file.Value.Key(0)));
    }

    // --- [WHOLE_PICTURE]

    public static Fin<PixelExtent> OverviewOf(PixelExtent whole) {
        const int Longest = 1 << 11;
        int halvings = int.Max(1, 32 - BitOperations.LeadingZeroCount((uint)(int.Max(whole.Width, whole.Height) - 1) / Longest));
        return PixelExtent.Validated(int.Max(whole.Width >> halvings, 1), int.Max(whole.Height >> halvings, 1));
    }

    internal static int Halvings(PixelExtent whole, PixelExtent size) => (int)double.Round(double.Log2((double)int.Max(whole.Width, whole.Height) / int.Max(size.Width, size.Height)), MidpointRounding.ToEven);

    public Fin<(Picture Input, EffectContext Context, int Halvings)> Entire(Picture input)
        => Window.IsNone
            ? Fin.Succ((Input: input, Context: this, Halvings: 0))
            : from surveyed in Surveyed()
              from whole in surveyed.ToFin(Fault.Of(ImagingReason.Missing, nameof(Overview)))
              select (whole.Input, whole.Context, Halvings(Canvas, whole.Context.Extent));

    internal Option<Seq<Picture>> Gathered(EffectSweep sweep) => Swept(Key(Number), sweep);

    internal Fin<(Option<Picture> Light, Option<Picture> Depth)> Mirrored(ColorEncoding light) {
        int times = 1 << Enumerable.Range(1, 31).First(halvings => (long)(Canvas.Width >> halvings) * (Canvas.Height >> halvings) <= WindowedPicture.DrawnPixels
            && int.Max(Canvas.Width, Canvas.Height) >> halvings <= ShadingTypes.shading_grid_longest_side);
        return Window.Bind(_ => Gathered(new EffectSweep(times, Guide(PlaneRole.Depth).IsSome ? 2 : 1, new EffectReach(2 * times, times), Reduced))).Match(
            Some: static drawn => Fin.Succ((drawn.Head, drawn.At(1))),
            None: () => Surveyed().Map(whole => (whole.Map(held => held.Input.Converted(held.Context.Encoding, light)), whole.Bind(static held => held.Context.Guide(PlaneRole.Depth)))));

        Fin<Seq<Picture>> Reduced(Picture picture, EffectContext found)
            => PixelExtent.Validated((found.Extent.Width + times - 1) / times, (found.Extent.Height + times - 1) / times).Map(size =>
                Seq<Picture>(new Picture.Filtered(picture.Converted(found.Encoding, light), new ImageFilter.Scale(size, Resampling.Linear)))
                    + found.Guide(PlaneRole.Depth).Map(Picture (depth) => new Picture.Filtered(depth, new ImageFilter.Scale(size, Resampling.Nearest))).ToSeq());
    }

    // --- [VARIATION]

    public HashSeed Seeded(int seed, uint draw = 0u) => new(seed, draw, Stream);

    public Fin<VaryingNumber> Varied(Picture input, Varying<float> number)
        => number.Follows.Traverse(coverage => coverage.Plane(input, this)).As().Map(plane => new VaryingNumber(number.Value, number.Least, plane.Flatten()));

    internal Fin<VaryingNumber> Varied(Picture input, Varying<ShortSideLength> length) => Varied(input, length.Map(size => (float)size.Pixels(Canvas)));

    internal VaryingNumber Placed(VaryingNumber number) => Window.Fold(number, (held, window) => held.Within(window.Extent, new Rectangle(window.Origin, new Size(Extent.Width, Extent.Height))));

    public Fin<PointScatter> Scattered(Picture input, Scatter scatter, NodaTime.Duration time, uint draw = 0u)
        => Scattered(input, scatter, time, Seeded(scatter.Seed).Use(1u, draw));

    private Fin<PointScatter> Scattered(Picture input, Scatter scatter, NodaTime.Duration time, HashSeed seed)
        => from valid in Fault.Unless(scatter.IsValid, ImagingReason.Range, scatter)
           from places in scatter.Fitted(Canvas)
           from size in Varied(input, places.Size.Map(static side => (float)side))
           from density in Varied(input, places.Density)
           from gain in Varied(input, places.Brightness.Map(float.Exp2))
           from attractor in places.Attraction is 0f ? new VaryingNumber(0f) : Varied(input, new Varying<float>(1f) { Follows = places.Attractor })
           from stream in places.Alignment > 0f ? places.Stream.Traverse(Required).As() : Option<Picture>.None
           from sites in places.Relaxation.Traverse(rounds => PixelExtent.Validated(rounds.Tile, rounds.Tile)
               .Map(Picture (tile) => new Picture.Generated(tile, new ScatterSites((uint)places.Seed, rounds)))).As()
           select new PointScatter(places, Placed(density), Placed(size), Placed(gain), time.TotalSeconds, seed) {
               Attractor = Placed(attractor), Stream = stream, StreamArea = stream.Bind(_ => Window.Map(_ => Whole.Part)), Sites = sites,
               Travel = places.Anchor.Map(at => DistanceField.Point(Canvas, at) - new Vector2(places.Spacing / 2f)).IfNone(Vector2.Zero),
           };

    public Fin<PointPopulation> Populated(Picture input, Scatter scatter, Option<Clustering> clustering, NodaTime.Duration time)
        => from elements in Scattered(input, scatter, time)
           from clusters in clustering.Traverse(given => Scattered(input, given.Places, time, Seeded(given.Places.Seed).Use(2u))
               .Map(places => (Places: places with { Gain = places.Gain with { Value = places.Gain.Value * given.Members } }, given.Shape))).As()
           select new PointPopulation(elements, clusters);

    // --- [FIELDS]

    private (PixelExtent Extent, UnitRect Part) Whole
        => Window.Map(held => (held.Extent, new UnitRect(
            UnitPoint.Clamped(new Vector2(held.Origin.X, held.Origin.Y) / held.Extent.Point(Vector2.One)),
            UnitPoint.Clamped((new Vector2(held.Origin.X, held.Origin.Y) + Extent.Point(Vector2.One)) / held.Extent.Point(Vector2.One))))).IfNone((Extent, UnitRect.Unit));

    internal Picture Drawn(Field numbers, double seconds = 0d, Option<PixelExtent> extent = default)
        => new Picture.Pattern(extent.IfNone(Extent), numbers) { Whole = Some(Whole), Seconds = seconds, Stated = new PixelContent.Values() };

    public Picture Painted(Field colors, double seconds = 0d, double softness = 0d) {
        const int Longest = ShadingTypes.shading_grid_longest_side;
        (PixelExtent canvas, UnitRect part) = Whole;
        return new Picture.Pattern(Extent, softness > 1d ? Softened() : colors) { Whole = Some((canvas, part)), Seconds = seconds }.Converted(ColorEncoding.LinearSrgb, Encoding);

        Field Softened() {
            double step = double.Max(1d, softness / 16d);
            Vector2 whole = canvas.Point(Vector2.One);
            Vector2 margin = new Vector2((float)(1.3d * softness + 2d)) / whole;
            UnitRect around = new(UnitPoint.Clamped(part.Low.Vector - margin), UnitPoint.Clamped(part.High.Vector + margin));
            Vector2 size = Vector2.Clamp((around.High.Vector - around.Low.Vector) * whole / (float)step, Vector2.One, new Vector2(Longest));
            Picture drawn = new Picture.Pattern(PixelExtent.Validated((int)float.Ceiling(size.X), (int)float.Ceiling(size.Y)).ThrowIfFail(), colors) { Whole = Some((canvas, around)), Seconds = seconds };
            return Field.Of(new Picture.Filtered(drawn, new ImageFilter.Gaussian(double.Sqrt((softness * softness - step * step) / 12d) / step, WrapMode.Clamp)), Sampling.Cubic, area: around);
        }
    }

    internal Fin<Picture> Smaller(Picture input, int times, Func<Func<Picture, Picture>, Picture> step)
        => times is 1 ? step(static picture => picture)
            : PixelExtent.Validated((Extent.Width + times - 1) / times, (Extent.Height + times - 1) / times).Map(Picture (size) => {
                Func<Picture, Picture> scaled = picture => new Picture.Filtered(picture, new ImageFilter.Scale(size, Resampling.Linear));
                return new Picture.Filtered(input, new ImageFilter.Residual(scaled(input), step(scaled)));
            });

    // --- [LAYERS]

    internal Picture Generated(PictureGenerator generator) => new Picture.Generated(Extent, generator);

    internal Picture Drawn(PopulationLayer layer) {
        Picture drawn = Generated(layer with { Window = Window });
        return (layer.Additivity is 1f ? drawn.Opaque : drawn).Converted(ColorEncoding.Linear(Working), Encoding);
    }

    internal EffectResult Replacement(PictureGenerator generator) => Generated(generator);

    internal EffectResult Light(PictureGenerator generator) => new EffectResult.Layer(Generated(generator)) { AddsLight = true };

    internal EffectResult Layer(PictureGenerator generator, Func<Picture, Picture>? finish = null)
        => new EffectResult.Layer(finish is null ? Generated(generator) : finish(Generated(generator)));

    public Picture Diffused(Picture layer, Picture input, Option<ShortSideLength> radius)
        => radius.Fold(layer, (held, reach) => held.Times(new Picture.Filtered(input.Straight, new ImageFilter.Gaussian(reach.Pixels(Canvas) / 3d, WrapMode.Clamp))));

    internal Option<EffectReach> Reach(PictureStep step) => Reads.Bind(reads => reads(step).ToOption());

    internal Option<EffectReach> Diffusing(Option<ShortSideLength> radius)
        => radius.Match(Some: reach => Reach(new ImageFilter.Gaussian(reach.Pixels(Canvas) / 3d, WrapMode.Clamp)), None: static () => new EffectReach(0));

    // --- [COLORS]

    public EffectContext Shown(DisplayDevice display)
        => this with { Display = display, Working = display.Encoding.Gamut, Signal = display.Encoding.Transfer, DisplayReferred = true };

    public SignalLight Encoded(Unicolour color) => new(Working.Linear(color), Signal.Encode);

    public Transfer Codes
        => (DisplayReferred, Signal, Display.Encoding.Transfer) switch {
            (true, not Transfer.Linear, _) => new Transfer.Linear(),
            (_, _, Transfer.Linear) => Transfer.Gamma.Srgb,
            (_, _, var shown) => shown,
        };

    internal Fin<Picture> Transmitted(Picture input, Func<Picture, Fin<Picture>> step) => DisplayReferred ? step(input) : step(Decoded(input)).Map(sent => Encoded(sent));

    internal Picture Decoded(Picture pass) => Signal is Transfer.Linear ? pass : new Picture.Transformed(pass, Signal.Decode);

    internal Picture Encoded(Picture pass) => Signal is Transfer.Linear ? pass : new Picture.Transformed(pass, Signal.Encode);

    public Fin<RampTable> Ramp(ColorRamp ramp) => RampTable.Of(ramp, Working);

    public Fin<Picture> Table(Seq<Unicolour> colors) => Picture.Table([.. colors.Map(Working.Linear)]).Map(straight => new Picture.Transformed(straight.Opaque, Signal.Encode).WithAlpha(straight));

    public Fin<Picture> Associated(ImmutableArray<Vector4> lights)
        => PixelFrame.Row(lights.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Working)))
            .Map(Picture (row) => new Picture.Transformed(Picture.Of(row), Signal.Encode));
}

public sealed record Shot(
    double Rate,
    Func<int, UInt128> Key,
    Func<int, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> Frame) {
    public Option<int> Frames { get; init; }

    internal bool Unstated { get; init; }

    internal bool Contains(int frame) => frame >= 0 && !Frames.Exists(count => frame >= count);
}

public sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Lights);

public sealed record EffectClock(NodaTime.Duration Clock, float Pace) {
    public static EffectClock Default { get; } = new(NodaTime.Duration.Zero, Pace: 1f);

    private static readonly Int128 s_wrap = NodaTime.Duration.FromSeconds(1 << 14).ToInt128Nanoseconds();

    public Option<Hold> Hold { get; init; }

    public EffectNeeds Needs => new() { Time = Pace is not 0f };

    internal EffectNeeds Reseeding => Hold.IsSome ? Needs : EffectNeeds.None;

    public (NodaTime.Duration Time, NodaTime.Duration Held, uint Period) At(EffectContext context) {
        NodaTime.Duration time = NodaTime.Duration.FromNanoseconds((Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % s_wrap);
        (NodaTime.Duration held, uint period) = Hold.Map(hold => hold.At(time)).IfNone((time, 0u));
        return (time, held, period);
    }

    public Option<NodaTime.Duration> When(EffectContext context, NodaTime.Duration time)
        => context.Time.Filter(_ => Pace is not 0f).Map(now => now - (At(context).Time - time) / Pace);
}

[ValueObject<NodaTime.Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Hold {
    private static readonly NodaTime.Duration s_shortest = NodaTime.Duration.FromMilliseconds(1);
    private static readonly NodaTime.Duration s_longest = NodaTime.Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(s_shortest);

    public static Hold Clamped(NodaTime.Duration interval) => new(NodaTime.Duration.Max(s_shortest, NodaTime.Duration.Min(s_longest, interval)));

    public (NodaTime.Duration Held, uint Period) At(NodaTime.Duration time) {
        Int128 interval = _value.ToInt128Nanoseconds();
        (Int128 quotient, Int128 remainder) = Int128.DivRem(time.ToInt128Nanoseconds(), interval);
        Int128 period = remainder < 0 ? quotient - 1 : quotient;
        return (NodaTime.Duration.FromNanoseconds(interval * period), uint.CreateTruncating(period));
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null : Fault.Of(ImagingReason.Range, value);
}
