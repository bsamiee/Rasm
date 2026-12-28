using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AffineTransform([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] [property: Usual(0.5d, 2d)] float Zoom = 1f) : IEffect<AffineTransform> {
    [Usual(-0.5d, 0.5d)] public Vector2 Offset { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] [Usual(0.5d, 2d)] public Vector2 Stretch { get; init; } = Vector2.One;
    [Range(-double.Pi / 2d, double.Pi / 2d, MinimumIsExclusive = true, MaximumIsExclusive = true)] public Angle SkewX { get; init; } = Angle.Zero;
    [Range(-double.Pi / 2d, double.Pi / 2d, MinimumIsExclusive = true, MaximumIsExclusive = true)] public Angle SkewY { get; init; } = Angle.Zero;
    public UnitPoint Pivot { get; init; } = UnitPoint.Center;
    [Usual(-0.5d, 0.5d)] public Vector2 Travel { get; init; } = Vector2.Zero;
    public Angle Turn { get; init; } = Angle.Zero;
    public Shake Shake { get; init; } = Shake.Default;
    public Shutter Shutter { get; init; } = Shutter.Instant;
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static AffineTransform Default { get; } = new() { Rotation = Angle.FromDegrees(3), Stretch = new Vector2(1.08f) };
    public static AffineTransform CameraShake { get; } = new() { Shake = new Shake { Amplitude = new Vector2(0.001f), Rotation = Angle.FromDegrees(0.05) } };

    public EffectNeeds Needs => Shake is { Still: true } or { Rate: 0f, Sway: 0f } ? EffectNeeds.None : Shake.Clock.Needs;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) {
        PixelExtent extent = context.Canvas;
        double start = Shake.Clock.At(context).Held.TotalSeconds;
        double open = Shutter.Seconds.TotalSeconds + Shutter.Read;
        bool swept = (Travel, Turn, Zoom) != (Vector2.Zero, Angle.Zero, 1f) || (!Shake.Still && open > 0d);
        Matrix4x4 rest = Back(Offset, (float)Rotation.Radians, Stretch, new Vector2((float)SkewX.Radians, (float)SkewY.Radians));
        return (Warp.Exposed(Shutter, swept ? Moments(extent, open) : 1, (share, seconds) => {
            Matrix4x4 moved = Back(Travel * (float)share, (float)((double)Turn.Radians * share), new Vector2(float.Pow(Zoom, (float)share)), Vector2.Zero)
                * (Shake.Still ? rest : Shake.At(start + seconds, context.Seeded(Shake.Seed), extent) * rest);
            return moved.IsIdentity ? [] : [new WarpMap.Homography(moved)];
        }) with { Sampler = Sampler }).In(context);

        Matrix4x4 Back(Vector2 offset, float turn, Vector2 scale, Vector2 skew) {
            Vector2 pivot = extent.Point(Pivot.Vector);
            return new(Matrix3x2.CreateTranslation(-offset * extent.ShortSide) * Matrix3x2.CreateRotation(turn, pivot)
                * Matrix3x2.CreateSkew(0f, -skew.Y, pivot) * Matrix3x2.CreateSkew(-skew.X, 0f, pivot) * Matrix3x2.CreateScale(Vector2.One / scale, pivot));
        }
    }

    [Description("Moments between which a pixel leaves the straight way by less than a quarter of its size")]
    private int Moments(PixelExtent extent, double seconds) {
        double radius = (Vector2.Max(Pivot.Vector, Vector2.One - Pivot.Vector) * new Vector2(extent.Width, extent.Height)).Length();
        double bends = (double.Abs((double)Turn.Radians) + double.Abs(double.Log(Zoom))) * double.Sqrt(radius / 2d);
        double strays = Shake.Amplitude.Length() * extent.ShortSide + radius * (double.Abs((double)Shake.Rotation.Radians) + double.Abs(double.Log(Shake.Zoom)));
        double turns = double.Tau * float.Max(Shake.Sway, Shake.Tremor is 0f ? 0f : Shake.Rate) * seconds;
        return int.Clamp(2 + int.CreateSaturating(double.Ceiling(bends + turns * double.Sqrt(strays / 2d))), 2, 32);
    }
}

public sealed record Shake(
    [property: Description("Size it commonly reaches, 1 for none")][property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f,
    [property: Description("Fast changes of direction per second")][property: Range(0f, 1000f)] [property: Usual(0d, 20d)] float Rate = 5f, int Seed = 0) {
    [Description("Slow changes of direction per second")][Range(0f, 1000f)] [Usual(0d, 2d)] public float Sway { get; init; } = 0.8f;
    [Description("Share of motion at the faster rate")][Range(0f, 1f)] public float Tremor { get; init; } = 0.25f;
    [Description("Share of roll following horizontal sway")][Range(0f, 1f)] public float Coupling { get; init; } = 0.5f;
    [Description("Short sides the picture commonly strays, rarely past three times as far")][Usual(0d, 0.05d)] public Vector2 Amplitude { get; init; } = Vector2.Zero;
    [Description("Angle it commonly turns, rarely past three times as far")] public Angle Rotation { get; init; } = Angle.Zero;
    [Description("Layers of motion, each faster than the one before")][Range(1, 8)] public int Layers { get; init; } = 3;
    [Description("Rate of a layer over the one below it. 2 trembles evenly, more in bursts")][Range(1f, 8f)] [Usual(1.5d, 4d)] public float Lacunarity { get; init; } = 2f;
    [Description("Size of a layer over the one below it")][Range(0f, 1f)] public float Roughness { get; init; } = 0.5f;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public static Shake Default { get; } = new();

    public bool Still => (Amplitude, Rotation, Zoom) == (Default.Amplitude, Default.Rotation, Default.Zoom);

    [Description("Takes a pixel of the shaken picture to the still one, a number of seconds in")]
    internal Matrix4x4 At(double seconds, HashSeed seed, PixelExtent extent)
        => WarpPoses.imaging_warp_shake_at(new imaging_warp_shake {
            amplitude = Amplitude, rotation = float.Abs((float)Rotation.Radians), zoom = float.Abs(float.Log2(Zoom)), sway = Sway, tremor = Rate, tremble = Tremor,
            coupling = Coupling, roughness = Roughness, lacunarity = Lacunarity, octaves = (uint)Layers, seed = XxHash32.HashToUInt32(MemoryMarshal.AsBytes([seed])),
        }, seconds, extent.Point(Vector2.One));
}

public sealed record CornerPin : IEffect<CornerPin> {
    private static readonly Seq<Vector2> s_frame = [Vector2.Zero, Vector2.UnitX, Vector2.One, Vector2.UnitY];

    [Description("Corners of each plane in the picture as shares of it, four at a time around from the top left. They can lie outside it, and planes that share two meet without a seam")]
    public Seq<Vector2> Taken { get; init; } = s_frame;
    [Description("Where the result shows those corners")] public Seq<Vector2> Shown { get; init; } = s_frame;
    [Description("Sides of a plane that show. One whose corners go round the other way is seen from behind, as the back of a page that turns")] public WarpSides Sides { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static CornerPin Default { get; } = new() { Taken = [new(0.055f, 0f), new(0.945f, 0f), Vector2.One, Vector2.UnitY] };

    public bool Idle => Taken == Shown;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).ToOption().Bind(warp => warp.Reach(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Map(static warp => warp.Result);

    private Fin<Warp> Moving(EffectContext context) {
        return from paired in Fault.Unless(!Taken.IsEmpty && Taken.Count % 4 is 0 && Taken.Count == Shown.Count, ImagingReason.Miscounted, (Taken.Count, Shown.Count))
               from planes in toSeq(Range(0, Taken.Count / 4)).Traverse(plane => (Quad(Shown, plane), Quad(Taken, plane))
                   .Apply(static (shown, taken) => (Onto: shown.Inverse, Taken: taken.Homography))).As()
               select new Warp(planes is [var only] ? new WarpMap.Homography(only.Onto * only.Taken) : new WarpMap.Faces(planes)) { Sampler = Sampler, Sides = Sides }.In(context);

        Fin<FrameQuad> Quad(Seq<Vector2> corners, int plane)
            => corners.Skip(4 * plane).Map(context.Canvas.Point).Strict() is [var topLeft, var topRight, var bottomRight, var bottomLeft, ..]
                ? FrameQuad.Validated(topLeft, topRight, bottomRight, bottomLeft)
                : Fault.Of(ImagingReason.Miscounted, corners.Count);
    }
}
