using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union WarpShape(RadialWarp, WaveWarp, RippleWarp, PoleWarp, Turbulence, EdgeCurl, Liquify);

public enum WarpSides {
    Both,
    Front,
    Back,
}

public closed record WarpMap {
    public sealed record Homography(Matrix4x4 Matrix) : WarpMap {
        public Homography(Matrix3x2 transform) : this(new Matrix4x4(transform)) { }
    }

    public sealed record Faces(Seq<(Matrix4x4 Onto, Matrix4x4 Taken)> Planes) : WarpMap;

    public sealed record Lens(LensProjection Output, LensProjection Input, Quaternion Turn) : WarpMap;

    public closed record Pictured(Picture Plane) : WarpMap {
        public Option<Vector2> Farthest { get; init; }
    }

    public sealed record Places(Picture Plane, bool Upward = false) : Pictured(Plane);

    public sealed record Offsets(Picture Plane, Matrix4x4 Gain) : Pictured(Plane) {
        public Sampling Sampling { get; init; } = Sampling.Linear;
    }

    public sealed record Slopes(Picture Plane, Matrix3x2 Gain, float Carried = 0f) : Pictured(Plane);

    public sealed record Motion(Picture Plane, shading_motion_field Field, float Seconds) : Pictured(Plane);

    public sealed record Lattice(int Columns, Seq<Vector2> Points) : WarpMap;

    public sealed record Landings(int Columns, Seq<Vector4> Crossings) : WarpMap;

    public sealed record Drawn(WarpShape Shape, HashSeed Seed = default, double Time = 0d) : WarpMap;

    public VaryingNumber Share { get; init; } = new(1f);

    public Option<(WrapMode Across, WrapMode Down)> Border { get; init; }
}

public closed record WarpEffect {
    private protected abstract Fin<Warp> Moving(EffectContext context);

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).ToOption().Bind(warp => warp.Reach(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Map(warp => warp.In(context).Result);
}

public sealed record Warp {
    public static Warp Unmoved { get; } = new();

    public Seq<Seq<WarpMap>> Moments { get; }

    public Shutter Shutter { get; private init; } = Shutter.Instant;

    public Seq<Picture> Earlier { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;
    public VaryingNumber Share { get; init; } = new(1f);

    public Option<(float Amount, float Power, Vector2 Axis)> Fringe { get; init; }
    public Option<Picture> Softened { get; init; }

    public float Dispersion { get; init; }
    public float Seam { get; init; }

    public int Taps { get; init; } = 64;

    public WarpSides Sides { get; init; }

    public Option<(PixelExtent Extent, Rectangle Part)> Window { get; init; }

    public Warp(params Seq<WarpMap> maps) => Moments = [maps.Strict()];

    private Warp(Warp held, Seq<Seq<WarpMap>> moments) : this(held) => Moments = moments.Map(static maps => maps.Strict()).Strict();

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

    public Option<EffectResult> Result => Still ? None : Some<EffectResult>(new EffectResult.Movement(this));

    public Warp In(EffectContext context)
        => this with { Window = context.Window.Map(held => (held.Extent, new Rectangle(held.Origin.X, held.Origin.Y, context.Extent.Width, context.Extent.Height))) };

    public Option<EffectReach> Reach(EffectContext context)
        => Still ? new EffectReach(0) : context.Reach(new STMap(this with { Window = None }, context.Canvas));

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

    public (Warp First, Warp Then) Parted(int maps)
        => (new(this, Moments.Map(held => held.Skip(maps))), new(this with { Earlier = [], Fringe = None, Seam = 0f }, Moments.Map(held => held.Take(maps))));

    private bool Joins => Share.Whole && Softened.IsNone && Dispersion is 0f && Sides is WarpSides.Both && Sampler.Sampling is not Sampling.Nearest;

    private Seq<WarpMap> Bounded(Seq<WarpMap> maps, Sampler before)
        => (Sampler.Across, Sampler.Down) == (before.Across, before.Down)
            ? maps
            : maps.Init + maps.Last.Map(last => last with { Border = last.Border || Some((Sampler.Across, Sampler.Down)) }).ToSeq();

    private static bool Continues(WrapMode later, WrapMode earlier) => later is not WrapMode.Periodic || earlier is WrapMode.Periodic;
}

public sealed record STMap(Warp Warp, PixelExtent Source) : PictureGenerator;

public sealed record TracedWarp(Warp Warp) : ImageFilter;
