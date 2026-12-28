using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Effect whose settings alone say where each point goes")]
public readonly union WarpShape(RadialWarp, WaveWarp, RippleWarp, PoleWarp, Turbulence, EdgeCurl, Liquify);

public enum WarpSides {
    Both,
    [Description("Where a folded picture faces the viewer")] Front,
    [Description("Where it is turned over")] Back,
}

[Description("Way from a point of the result to the picture. Matrices are for row vectors, and moves are in short sides")]
public closed record WarpMap {
    public sealed record Homography([property: Description("Takes a pixel of the result to the picture. Its third column gives frames back")] Matrix4x4 Matrix) : WarpMap {
        public Homography(Matrix3x2 transform) : this(new Matrix4x4(transform)) { }
    }

    [Description("Planes that meet, as the walls of a corner. A pixel goes onto the plane it lies in, or the nearest, from 0 to 1, and from there to the picture")]
    public sealed record Faces(Seq<(Matrix4x4 Onto, Matrix4x4 Taken)> Planes) : WarpMap;

    [Description("Turn between the lens the result is seen through and the one that took the picture")]
    public sealed record Lens(LensProjection Output, LensProjection Input, Quaternion Turn) : WarpMap;

    [Description("Reads where to go in a picture")]
    public closed record Pictured(Picture Plane) : WarpMap {
        [Description("Farthest the picture moves a point, in short sides right and down, by which a window knows what to read. None has it read everything")]
        public Option<Vector2> Farthest { get; init; }
    }

    [Description("Reads the place itself, as shares of the picture with coverage in the fourth lane. Other programs count the shares of its height upward")]
    public sealed record Places(Picture Plane, bool Upward = false) : Pictured(Plane);

    [Description("Moves by the lanes of a plane, which the gain takes to the way right, the way down, frames back and coverage")]
    public sealed record Offsets(Picture Plane, Matrix4x4 Gain) : Pictured(Plane) {
        [Description("How the plane is read. Nearest takes each pixel whole, as the moves of a sort want, where any other tears one between two that part")]
        public Sampling Sampling { get; init; } = Sampling.Linear;
    }

    [Description("Moves by the rise of the height in the third lane over a short side, and by a share of the first two lanes as they are")]
    public sealed record Slopes(Picture Plane, Matrix3x2 Gain, float Carried = 0f) : Pictured(Plane);

    [Description("Carries the picture along its motion for so many seconds, below 0 against it")]
    public sealed record Motion(Picture Plane, shading_motion_field Field, float Seconds) : Pictured(Plane);

    [Description("Control points from corner to corner, row by row, each the place of the picture it shows as shares. The picture bends smoothly between them")]
    public sealed record Lattice(int Columns, Seq<Vector2> Points) : WarpMap;

    [Description("Crossings of lines ruled evenly over the picture, row by row: where each lands, right and down as shares, how high the sheet lies there, and its coverage. Where two parts land on one place the higher hides the lower")]
    public sealed record Landings(int Columns, Seq<Vector4> Crossings) : WarpMap;

    public sealed record Drawn(WarpShape Shape, HashSeed Seed = default, double Time = 0d) : WarpMap;

    [Description("Strength of the move, 1 for the whole and below 0 the other way")]
    public VaryingNumber Share { get; init; } = new(1f);

    [Description("How the picture this map reads ends at its sides and at its top and bottom. None lets the next map go on past them")]
    public Option<(WrapMode Across, WrapMode Down)> Border { get; init; }
}

[Description("Move of a whole picture. Warps that follow each other read it once, as one")]
public sealed record Warp {
    public static Warp Unmoved { get; } = new();

    [Description("Maps at moments that stand evenly over the exposure. A pixel follows the way from one to the next")]
    public Seq<Seq<WarpMap>> Moments { get; }

    [Description("Light the picture takes in at each of the moments")]
    public Shutter Shutter { get; private init; } = Shutter.Instant;

    [Description("Pictures before this one, the newest first, which maps reach by the frames back they answer")] public Seq<Picture> Earlier { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;
    public VaryingNumber Share { get; init; } = new(1f);

    [Description("Share of the distance from the axis of a lens by which red leaves green half a short side out, and the power by which that grows. Blue leaves the other way")]
    public Option<(float Amount, float Power, Vector2 Axis)> Fringe { get; init; }
    [Description("Picture seen where the warp bends the light, as through frosted glass")] public Option<Picture> Softened { get; init; }

    [Description("Share of the move by which red leaves green, as in glass. Blue leaves the other way")] public float Dispersion { get; init; }
    [Description("Share of the width over which the two sides of a repeating picture meet")] public float Seam { get; init; }

    [Description("Most places read for one pixel of the result")] public int Taps { get; init; } = 64;

    [Description("Sides of a folded picture that show")] public WarpSides Sides { get; init; }

    [Description("Whole picture the maps count their places in, and the part of it that is drawn. None where that is all of it")]
    public Option<(PixelExtent Extent, Rectangle Part)> Window { get; init; }

    [Description("The first map takes a pixel of the result, the last ends in the picture")]
    public Warp(params Seq<WarpMap> maps) => Moments = [maps.Strict()];

    private Warp(Warp held, Seq<Seq<WarpMap>> moments) : this(held) => Moments = moments.Map(static maps => maps.Strict()).Strict();

    [Description("Moves the picture while the shutter is open and its rows are read. The function answers the maps a number of exposures, and of seconds, from the pictured moment")]
    public static Warp Exposed(Shutter shutter, int moments, Func<double, double, Seq<WarpMap>> maps) {
        double read = shutter.Read;
        Shutter held = shutter.Seconds > NodaTime.Duration.Zero || read > 0d ? shutter : shutter with { Seconds = NodaTime.Duration.FromSeconds(1) };
        double open = held.Seconds.TotalSeconds;
        return moments <= 1 ? new(maps(shutter.Phase, shutter.Phase * shutter.Seconds.TotalSeconds))
            : new(Unmoved, toSeq(Range(0, moments)).Map(index => {
                double at = held.Phase * open + ((double)index / (moments - 1) - 0.5d) * (open + read);
                return maps(at / (open > 0d ? open : read), held == shutter ? at : 0d);
            })) { Shutter = held };
    }

    public bool Still => Softened.IsNone && Fringe.IsNone && Moments.ForAll(static maps => maps.IsEmpty);

    [Description("What an effect answers that moves the picture this way")]
    public Option<EffectResult> Result => Still ? None : Some<EffectResult>(new EffectResult.Movement(this));

    [Description("The same move where an effect draws a part of a picture, with every map stated for the whole")]
    public Warp In(EffectContext context)
        => this with { Window = context.Window.Map(held => (held.Extent, new Rectangle(held.Origin.X, held.Origin.Y, context.Extent.Width, context.Extent.Height))) };

    [Description("How far a pixel reads through the maps, none where all of the picture decides")]
    public Option<EffectReach> Reach(EffectContext context)
        => Still ? new EffectReach(0) : context.Reads.Bind(reads => reads(new STMap(this with { Window = None }, context.Canvas)).ToOption());

    // --- [CHAINS]

    internal Warp Shared(VaryingNumber share) {
        VaryingNumber placed = Window.Fold(share, static (held, window) => held.Within(window.Extent, window.Part));
        return share.Whole ? this
            : Softened.IsNone && Fringe.IsNone && Moments.ForAll(static maps => maps is [{ Share.Whole: true }])
                ? new(this, Moments.Map(maps => maps.Map(map => map with { Share = placed })))
                : this with { Share = placed };
    }

    internal Option<Warp> After(Warp earlier)
        => Joins && earlier.Joins && Window == earlier.Window && Fringe.IsNone && Seam is 0f && Earlier.IsEmpty
            && (Moments.Count is 1 || earlier.Moments.Count is 1 || (Moments.Count, Shutter) == (earlier.Moments.Count, earlier.Shutter))
            && Continues(Sampler.Across, earlier.Sampler.Across) && Continues(Sampler.Down, earlier.Sampler.Down)
            ? Some(new Warp(earlier, toSeq(Range(0, int.Max(Moments.Count, earlier.Moments.Count)))
                .Map(index => Bounded(Moments[index % Moments.Count], earlier.Sampler) + earlier.Moments[index % earlier.Moments.Count])) {
                Shutter = Moments.Count > earlier.Moments.Count ? Shutter : earlier.Shutter,
                Sampler = earlier.Sampler with { Sampling = Sampler.Sampling.Reach > earlier.Sampler.Sampling.Reach ? Sampler.Sampling : earlier.Sampler.Sampling },
                Taps = int.Max(Taps, earlier.Taps),
            })
            : None;

    [Description("The same move in two readings: the maps past a number of them, whose picture the ones before read")]
    internal (Warp First, Warp Then) Parted(int maps)
        => (new(this, Moments.Map(held => held.Skip(maps))), new(this with { Earlier = [], Fringe = None, Seam = 0f }, Moments.Map(held => held.Take(maps))));

    private bool Joins => Share.Whole && Softened.IsNone && Dispersion is 0f && Sides is WarpSides.Both && Sampler.Sampling != Sampling.Nearest;

    private Seq<WarpMap> Bounded(Seq<WarpMap> maps, Sampler before)
        => (Sampler.Across, Sampler.Down) == (before.Across, before.Down)
            ? maps
            : maps.Init + maps.Last.Map(last => last with { Border = last.Border || Some((Sampler.Across, Sampler.Down)) }).ToSeq();

    private static bool Continues(WrapMode later, WrapMode earlier) => later != WrapMode.Periodic || earlier == WrapMode.Periodic;
}

public sealed record STMap(Warp Warp, PixelExtent Source) : PictureGenerator;

[Description("Places of the picture that maps read, as shares of it downward and past its edges, for a chain that goes on from them")]
public sealed record TracedWarp(Warp Warp) : ImageFilter;
