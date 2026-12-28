using System.ComponentModel;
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

[Description("What a host solves for one effect at the moment of a picture. Its settings name volumes and seas by number, counted from 1")]
public sealed record EffectSupply {
    public Seq<VolumeGrid> Volumes { get; init; }
    public Seq<SeaRelief> Seas { get; init; }

    [Description("Draws a scene of volumes over a picture in linear Rec.709 light with embers in it, which light the smoke around them and are lit and hidden by it in turn. A volume of the form Sprites asks for them")]
    public Option<Func<VolumeScene, Picture, EffectContext, Fin<Picture>>> Embers { get; init; }
}

public sealed record EffectContext(PixelExtent Extent, Gamut Working, DisplayDevice Display) {
    public Transfer Signal { get; init; } = new Transfer.Linear();
    [Description("Size of the whole picture and the place in it where the drawn window starts")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }

    [Description("Size of the whole picture, which lengths stated as a share of it measure against")]
    public PixelExtent Canvas => Window.Map(static held => held.Extent).IfNone(Extent);

    [Description("All of the picture at the size OverviewOf gives, beside a window of a large one, with what is known of it at that size. An effect that reads far from a pixel reads it there, so its window can stay small")]
    public Option<(Picture Input, EffectContext Context)> Overview { get; init; }

    [Description("That picture as the effect drawn finds it")]
    internal Func<Fin<Option<(Picture Input, EffectContext Context)>>> Surveyed { get; init; } = static () => Option<(Picture Input, EffectContext Context)>.None;

    [Description("Draws what a step makes of all of the picture a window is cut from, as far as the graph has led, under a name of its own")]
    internal Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> Sweeps { get; init; }

    [Description("The same for the picture as the effect drawn finds it")]
    internal Func<UInt128, EffectSweep, Option<Seq<Picture>>> Swept { get; init; } = static (_, _) => None;

    [Description("First pixel of what is drawn in the whole picture")]
    internal Point Origin => Window.Map(static held => held.Origin).IfNone(Point.Empty);

    public Option<OutputDepth> Depth { get; init; }
    public double Exposure { get; init; }

    [Description("Width of the whole picture on paper")]
    public Option<UnitsNet.Length> PrintWidth { get; init; }

    public Option<Camera> Camera { get; init; }
    public Option<Camera> PreviousCamera { get; init; }
    public Option<SceneLights> Lights { get; init; }
    public HashMap<Guid, ushort> Owners { get; init; }
    public Option<Picture> Subject { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public HashMap<PlaneRole, Picture> Guides { get; init; }
    [Description("The picture before the first effect, which a key can read in place of the graded one. It goes along where an effect moves the picture")]
    public Option<(Picture Pass, ColorEncoding Encoding)> SourceColor { get; init; }
    public HashMap<string, PixelFrame> Images { get; init; }
    public HashMap<string, ColorTransform> Luts { get; init; }
    public HashMap<string, PictureSequence> Clips { get; init; }

    [Description("What a host solves for an effect, by the id of the effect, at the moment of the picture that asks. An effect whose solve failed is left out of the picture, and the failure tells why")]
    public HashMap<Guid, Fin<Func<EffectContext, EffectSupply>>> Solved { get; init; }

    [Description("Volumes and seas for a single effect or sky. A chain takes each effect's supply from Solved")]
    public EffectSupply Supply { get; init; } = new();

    [Description("Regions found in the picture, as the stones of a wall, which CoverageSource.Regions follows")]
    public Option<RegionMap> Regions { get; init; }

    [Description("Light around the scene past the edges of the picture, which water, rain and wet ground mirror: the map a rendered scene is lit by, with the turn that leads from the world to it. A photographic studio without it")]
    public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }

    [Description("Depths of the scene in meters from beside its camera, as a host drew them for EffectChain.Sights, each with the camera that saw it. One among the things of a scene takes in every side at once")]
    public HashMap<SceneSight, (Camera Camera, Picture Depth)> Sights { get; init; }

    [Description("Sky drawn before, whose clouds and scene shadows shade the water and ground")]
    internal Option<SkyView> Above { get; init; }

    [Description("Shot the picture is a frame of. Where none is given, every frame is the picture in hand")]
    public Option<Shot> Shot { get; init; }

    [Description("A frame of the shot as the effect drawn finds it, at the size drawn or at one that stays whatever size is drawn")]
    internal Func<int, Option<PixelExtent>, Fin<(IEffect State, Picture Input, EffectContext Context)>> Ahead { get; init; } = static (frame, _) => Fault.Of(ImagingReason.Missing, (nameof(Shot), frame));

    [Description("The effect drawn without any picture: a name of its settings at all times, and its settings at one time of the shot")]
    internal (Func<UInt128> Key, Func<NodaTime.Duration, Fin<IEffect>> At) Alone { get; init; } = (static () => UInt128.Zero, static time => Fault.Of(ImagingReason.Missing, (nameof(Shot), time)));

    [Description("Names a frame of the shot as the effect drawn finds it, with the settings it is drawn by")]
    internal Func<int, UInt128> Key { get; init; } = static _ => UInt128.Zero;

    public bool Rendering { get; init; }

    [Description("Whether the picture is one of a view that moves on, drawn quickly and from what the one before it left. Any other is finished, and the same whatever was drawn before")]
    public bool Live { get; init; }

    [Description("How far the denoiser that draws this reads around a pixel, unset where a window cannot be cleaned on its own")]
    public Option<Func<GuidePrefilter, Fin<EffectReach>>> Denoiser { get; init; }

    [Description("How far the renderer that draws this reads around a pixel in a step it plans itself, unset where nothing tells")]
    public Option<Func<PictureStep, Fin<EffectReach>>> Reads { get; init; }

    [Description("Stream every seed of this drawing takes, which each kind of effect has for itself")]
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

    [Description("Turns a pixel of the drawn window into a point of the placement, measured in short sides of the whole picture")]
    public Matrix3x2 Frame(FieldPlacement placement)
        => Window.Fold(placement.Frame(Canvas), static (frame, held) => Matrix3x2.CreateTranslation(held.Origin.X, held.Origin.Y) * frame);

    [Description("Camera that faces a picture nobody took a camera for. The origin of its world stands at the placement, z runs up the picture, y into it, and the short side spans a distance")]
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

    [Description("Camera of the whole picture, of which that of a window shows a part")]
    internal Fin<Camera> WholeView => View.Bind(camera => Window.Map(held => camera.Around(held.Extent, held.Origin)).IfNone(camera));

    internal Fin<ViewSurface> Surface
        => (View, Required(PlaneRole.Depth)).Apply((camera, depth) => new ViewSurface(camera, depth) {
            Normals = Guide(PlaneRole.Normal), Albedo = Guide(PlaneRole.Albedo), Working = Working, Window = Window, PrintWidth = PrintWidth, Stream = Stream,
            Before = PreviousCamera.Map(previous => (previous, NodaTime.Duration.FromSeconds(1d / Shot.Map(static shot => shot.Rate).IfNone(24d)))),
            Frame = PreviousCamera.Map(_ => uint.CreateTruncating(Number)).IfNone(0u),
        }).As();

    [Description("Those surfaces with the samples a clock draws, which a hold keeps for as long as it lasts")]
    internal Fin<ViewSurface> Sampled(EffectClock clock) => Surface.Map(surface => clock.Hold.IsSome ? surface with { Frame = clock.At(this).Period } : surface);

    public Fin<PixelFrame> Image(string path) => Images.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<ColorTransform> Lut(string path) => Luts.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    [Description("Pictures of a clip in the light of this one, at the rate the clip states")]
    public Fin<PictureSequence> Clip(Clip clip)
        => Clips.Find(clip.Source).ToFin(Fault.Of(ImagingReason.Missing, clip.Source))
            .Map(held => held with { Rate = clip.Rate.IfNone(held.Rate), Picture = index => Lit(held.Picture(index)) });

    private Picture Lit(Picture picture) => picture.Content.Encoding.Fold(picture, (source, stated) => source.Converted(stated, ColorEncoding.Linear(Working)));

    [Description("Number of the frame drawn")]
    public int Number => Time.Map(Numbered).IfNone(0);

    internal int Numbered(NodaTime.Duration time) => Shot.Map(shot => PictureSequence.At(time, shot.Rate)).IfNone(0);

    internal Option<Shot> Playback => Shot.Filter(shot => !shot.Unstated && Time.IsSome && shot.Contains(Number));

    [Description("Frame of the shot at a time, as the effect that asks finds it, with what is known of that frame")]
    public Fin<(Picture Input, EffectContext Context)> At(NodaTime.Duration time) => Ahead(Numbered(time), None).Map(static held => (held.Input, held.Context));

    [Description("Another frame of the shot as the effect that asks finds it, none past either end. One a shot of a stated length has and nobody rendered yet fails by its number, so no picture is finished without it")]
    internal Fin<Option<(IEffect State, Picture Input, EffectContext Context)>> Neighbor(int frame)
        => Shot.Filter(shot => shot.Contains(frame)).Match<Fin<Option<(IEffect, Picture, EffectContext)>>>(
            Some: shot => Ahead(frame, None).Map(Some).BindFail(error => shot.Frames.IsSome ? error : Option<(IEffect, Picture, EffectContext)>.None),
            None: static () => Option<(IEffect, Picture, EffectContext)>.None);

    [Description("Light of the frames before and after this one, each with the effect that asks as it is then and what is known of that frame. Fewer where the shot begins or ends, none for a still")]
    internal Fin<Seq<(IEffect State, Picture Light, EffectContext Context)>> Beside
        => Playback.ToSeq().Bind(shot => Seq(Number - 1, Number + 1).Map(number => (Shot: shot, Number: number)))
            .Traverse(at => Neighbor(at.Number).Map(found => found.Filter(_ => at.Shot.Key(at.Number) != at.Shot.Key(Number)))).As()
            .Map(static found => found.Somes().Map(static held => (held.State, held.Context.Decoded(held.Input), held.Context)).Strict());

    [Description("Vectors that lead from the light of this frame to that of another, with their trust")]
    internal Picture Motion(Picture light, Picture other) => Generated(new OpticalFlow(light, other, FlowSettings.Default));

    [Description("Motion of a picture since the frame before, how its vectors read, and the seconds between both. None for a still")]
    internal Fin<Option<(Picture Vectors, shading_motion_field Field, float Seconds)>> Since(Picture seen, ColorEncoding encoding)
        => Playback.Traverse(shot => Neighbor(Number - 1).Map(found => {
            Picture before = found.Map(held => held.Input.Converted(held.Context.Encoding, encoding)).IfNone(seen);
            float seconds = (float)(1d / shot.Rate);
            return (Motion(seen, before), ShadingTypes.shading_motion_field_displacement(-seconds), seconds);
        })).As();

    [Description("Light reaching the scene and open water or ground at a height, with rainfall in alpha")]
    internal Picture Sunlight(SkyView sky, UnitsNet.Length level)
        => Generated(new Sunlight(sky with { Depth = Guide(PlaneRole.Depth) }, level));

    [Description("Direction toward the sun of the scene")]
    internal Option<Vector3> Sun => Lights.Bind(static lights => lights.Sun.Map(static sun => sun.AsVector3()));

    public Fin<Vector4> Light(Guid light) => Lights.Bind(held => held.Lights.Find(light)).ToFin(Fault.Of(ImagingReason.Missing, light));

    [Description("This context once the picture has moved. Planes of the scene lie where the picture shows them, for the effects that read them next")]
    internal EffectContext Moved(Warp warp) {
        Warp plain = warp with { Softened = None, Fringe = None, Dispersion = 0f, Earlier = [] };
        return this with {
            Guides = Guides.Map((role, plane) => plane.Through(plain, role)),
            Subject = Subject.Map(plane => plane.Through(plain, PlaneRole.Mask)),
            SourceColor = SourceColor.Map(source => (source.Pass.Through(plain), source.Encoding)),
            Regions = Regions.Filter(held => Window.IsNone && held.Extent == Extent).Map(held => held.Moved(plain)),
        };
    }

    [Description("Names what holds for every frame of a shot at any size: the colors and the files its effects read")]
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

    [Description("Size of the overview of a picture: halved, once at least, until no side is longer than 2,048 pixels")]
    public static Fin<PixelExtent> OverviewOf(PixelExtent whole) {
        const int Longest = 1 << 11;
        int halvings = int.Max(1, 32 - BitOperations.LeadingZeroCount((uint)(int.Max(whole.Width, whole.Height) - 1) / Longest));
        return PixelExtent.Validated(int.Max(whole.Width >> halvings, 1), int.Max(whole.Height >> halvings, 1));
    }

    [Description("Times a whole picture was halved to one of this size")]
    internal static int Halvings(PixelExtent whole, PixelExtent size) => (int)double.Round(double.Log2((double)int.Max(whole.Width, whole.Height) / int.Max(size.Width, size.Height)), MidpointRounding.ToEven);

    [Description("All of the picture as the effect drawn finds it, with what is known of it and the times it was halved: the one in hand, or in a window its overview")]
    public Fin<(Picture Input, EffectContext Context, int Halvings)> Entire(Picture input)
        => Window.IsNone
            ? Fin.Succ((Input: input, Context: this, Halvings: 0))
            : from surveyed in Surveyed()
              from whole in surveyed.ToFin(Fault.Of(ImagingReason.Missing, nameof(Overview)))
              select (whole.Input, whole.Context, Halvings(Canvas, whole.Context.Extent));

    [Description("Pictures of numbers a step makes of all of the picture at its full size. They are drawn part by part once, at the first window that reads them, and stand whole beside each. None where the picture is not drawn in windows")]
    internal Option<Seq<Picture>> Gathered(EffectSweep sweep) => Swept(Key(Number), sweep);

    [Description("Light of all of the picture beside a window and the depth of its scene, for what mirrors them. They are made of its own pixels at half its size, or at the first smaller one a window can hold, so a mirrored front stays sharp. Where nothing is drawn ahead they come from the overview. None where the picture is not drawn in windows")]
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

    [Description("Whole picture, and the part of it that is drawn")]
    private (PixelExtent Extent, UnitRect Part) Whole
        => Window.Map(held => (held.Extent, new UnitRect(
            UnitPoint.Clamped(new Vector2(held.Origin.X, held.Origin.Y) / held.Extent.Point(Vector2.One)),
            UnitPoint.Clamped((new Vector2(held.Origin.X, held.Origin.Y) + Extent.Point(Vector2.One)) / held.Extent.Point(Vector2.One))))).IfNone((Extent, UnitRect.Unit));

    [Description("Numbers of a field over this picture, as many as its pixels or fewer")]
    internal Picture Drawn(Field numbers, double seconds = 0d, Option<PixelExtent> extent = default)
        => new Picture.Pattern(extent.IfNone(Extent), numbers) { Whole = Some(Whole), Seconds = seconds, Stated = new PixelContent.Values() };

    [Description("Colors of a field over this picture, softened over a width in pixels. The softer they are, the smaller they are drawn before they are laid back")]
    internal Picture Painted(Field colors, double seconds = 0d, double softness = 0d) {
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

    [Description("A step done on this picture made so many times smaller each way, under the fine detail the picture had. The step is handed what makes any picture as small")]
    internal Fin<Picture> Smaller(Picture input, int times, Func<Func<Picture, Picture>, Picture> step)
        => times is 1 ? step(static picture => picture)
            : PixelExtent.Validated((Extent.Width + times - 1) / times, (Extent.Height + times - 1) / times).Map(Picture (size) => {
                Func<Picture, Picture> scaled = picture => new Picture.Filtered(picture, new ImageFilter.Scale(size, Resampling.Linear));
                return new Picture.Filtered(input, new ImageFilter.Residual(scaled(input), step(scaled)));
            });

    // --- [LAYERS]

    internal Picture Generated(PictureGenerator generator) => new Picture.Generated(Extent, generator);

    [Description("Elements of a population as a layer of this picture, their light alone where they only add it")]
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

    [Description("How far a layer gathers the light around it, 0 where it keeps its own")]
    internal Option<EffectReach> Diffusing(Option<ShortSideLength> radius)
        => radius.Match(Some: reach => Reach(new ImageFilter.Gaussian(reach.Pixels(Canvas) / 3d, WrapMode.Clamp)), None: static () => new EffectReach(0));

    // --- [COLORS]

    public EffectContext Shown(DisplayDevice display)
        => this with { Display = display, Working = display.Encoding.Gamut, Signal = display.Encoding.Transfer, DisplayReferred = true };

    public SignalLight Encoded(Unicolour color) => new(Working.Linear(color), Signal.Encode);

    [Description("Transfer from light to the code values a codec or a damaged signal works on. Linear where the picture holds those already")]
    public Transfer Codes
        => (DisplayReferred, Signal, Display.Encoding.Transfer) switch {
            (true, not Transfer.Linear, _) => new Transfer.Linear(),
            (_, _, Transfer.Linear) => Transfer.Gamma.Srgb,
            (_, _, var shown) => shown,
        };

    [Description("A picture sent through a step that takes and gives light, or code values where the picture holds those")]
    internal Fin<Picture> Transmitted(Picture input, Func<Picture, Fin<Picture>> step) => DisplayReferred ? step(input) : step(Decoded(input)).Map(sent => Encoded(sent));

    internal Picture Decoded(Picture pass) => Signal is Transfer.Linear ? pass : new Picture.Transformed(pass, Signal.Decode);

    internal Picture Encoded(Picture pass) => Signal is Transfer.Linear ? pass : new Picture.Transformed(pass, Signal.Encode);

    public Fin<RampTable> Ramp(ColorRamp ramp) => RampTable.Of(ramp, Working);

    public Fin<Picture> Table(Seq<Unicolour> colors) => Picture.Table([.. colors.Map(Working.Linear)]).Map(straight => new Picture.Transformed(straight.Opaque, Signal.Encode).WithAlpha(straight));

    public Fin<Picture> Associated(ImmutableArray<Vector4> lights)
        => PixelFrame.Row(lights.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Working)))
            .Map(Picture (row) => new Picture.Transformed(Picture.Of(row), Signal.Encode));
}

[Description("Frames at a steady rate, each with the picture a chain of effects starts from and what is known of it")]
public sealed record Shot(
    [property: Description("Frames a second")] double Rate,
    [property: Description("Names what a frame shows, so a frame rendered again has another key")] Func<int, UInt128> Key,
    [property: Description("A frame by its number at the size drawn. Asked for a size, it is as near to it as the source comes, and the context names the size it has")]
    Func<int, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> Frame) {
    [Description("How many frames it has. Unset, a frame its source lacks counts as one past the end")]
    public Option<int> Frames { get; init; }

    [Description("Whether nobody stated a shot, so every frame is the picture in hand and none tells what its viewer saw before")]
    internal bool Unstated { get; init; }

    internal bool Contains(int frame) => frame >= 0 && !Frames.Exists(count => frame >= count);
}

public sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Lights);

public sealed record EffectClock(NodaTime.Duration Clock, float Pace) {
    public static EffectClock Default { get; } = new(NodaTime.Duration.Zero, Pace: 1f);

    private static readonly Int128 s_wrap = NodaTime.Duration.FromSeconds(1 << 14).ToInt128Nanoseconds();

    [Description("Time held at each sample. Omit to run continuously with one seed")]
    public Option<Hold> Hold { get; init; }

    public EffectNeeds Needs => new() { Time = Pace is not 0f };

    internal EffectNeeds Reseeding => Hold.IsSome ? Needs : EffectNeeds.None;

    public (NodaTime.Duration Time, NodaTime.Duration Held, uint Period) At(EffectContext context) {
        NodaTime.Duration time = NodaTime.Duration.FromNanoseconds((Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % s_wrap);
        (NodaTime.Duration held, uint period) = Hold.Map(hold => hold.At(time)).IfNone((time, 0u));
        return (time, held, period);
    }

    [Description("Time of the shot at which this clock reads another time. None for a clock that stands still, and for a picture without a time")]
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

    public (NodaTime.Duration Held, uint Period) At(NodaTime.Duration time) {
        Int128 interval = _value.ToInt128Nanoseconds();
        (Int128 quotient, Int128 remainder) = Int128.DivRem(time.ToInt128Nanoseconds(), interval);
        Int128 period = remainder < 0 ? quotient - 1 : quotient;
        return (NodaTime.Duration.FromNanoseconds(interval * period), uint.CreateTruncating(period));
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null : Fault.Of(ImagingReason.Range, value);
}
