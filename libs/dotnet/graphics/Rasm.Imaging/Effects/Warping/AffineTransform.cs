using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AffineTransform([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<AffineTransform>, IDomains<AffineTransform> {
    public Vector2 Offset { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Vector2 Stretch { get; init; } = Vector2.One;
    public Angle SkewX { get; init; } = Angle.Zero;
    public Angle SkewY { get; init; } = Angle.Zero;
    public UnitPoint Pivot { get; init; } = UnitPoint.Center;
    public Vector2 Travel { get; init; } = Vector2.Zero;
    public Angle Turn { get; init; } = Angle.Zero;
    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static AffineTransform Default { get; } = new() { Rotation = Angle.FromDegrees(3), Stretch = new Vector2(1.08f) };

    public static Seq<DomainRule<AffineTransform>> Domains { get; } = Seq<Expression<Func<AffineTransform, Angle>>>(static held => held.SkewX, static held => held.SkewY)
        .Map(static skew => DomainRule.Of(skew, static _ => Scale.Angle.Within(-double.Pi / 2d, double.Pi / 2d)))
        .Add(DomainRule.Of(static (AffineTransform state) => state.Zoom, static _ => Scale.Free.Above(float.Epsilon) with { Usual = Some((0.5d, 2d)) }))
        .Strict();

    public EffectNeeds Needs => Motion.Shake is { Still: true } or { Rate: 0f, Sway: 0f } ? EffectNeeds.None : Motion.Shake.Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from path in (
                   Pose.Validated(Travel * context.Extent.ShortSide, (float)Turn.Radians, new Vector2(Zoom), Vector2.Zero, context.Extent.Point(Pivot.Vector)),
                   Pose.Validated(
                       Offset * context.Extent.ShortSide, (float)Rotation.Radians, Stretch, new Vector2((float)SkewX.Radians, (float)SkewY.Radians),
                       context.Extent.Point(Pivot.Vector)))
               .Apply((motion, placed) => Motion.Path(motion, placed.Inverse, Resampling, context))
               .As()
               .Flatten()
           let radius = (Vector2.Max(Pivot.Vector, Vector2.One - Pivot.Vector) * new Vector2(context.Extent.Width, context.Extent.Height)).Length()
           let sweep = Travel.Length() * context.Extent.ShortSide + radius * (double.Abs(Turn.Radians) + double.Abs(double.Log(Zoom)))
           let shake = Motion.Shake
           let drift = shake.Amplitude.Length() * context.Extent.ShortSide + radius * (double.Abs(shake.Rotation.Radians) + double.Abs(double.Log(shake.Zoom)))
           let rate = float.Lerp(shake.Sway, shake.Rate, shake.Tremor)
           let distance = sweep + drift * double.Tau * double.Abs(rate * Motion.Shutter.TotalSeconds)
           let samples = int.Max(1, int.Min(context.Samples, int.CreateSaturating(double.Ceiling(distance / 2d))))
           let exposure = (
                   (Travel, Turn, Zoom) != (Vector2.Zero, Angle.Zero, 1f),
                   (Offset, Rotation, Stretch, SkewX, SkewY) != (Vector2.Zero, Angle.Zero, Vector2.One, Angle.Zero, Angle.Zero),
                   Motion.Shake.Still,
                   Motion.Shutter == NodaTime.Duration.Zero) switch {
                       (false, false, true, _) => Option<Seq<WarpSample>>.None,
                       (true, _, _, _) or (false, _, false, false) => Some(CoordinateMap.Integrated((context with { Samples = samples }).Integration, path)),
                       (false, true, true, _) or (false, _, false, true) => Some(Seq(path(0.5d))),
                   }
           select exposure.Map(EffectResult (held) => new EffectResult.Movement(held));
}

public sealed record CameraShake : IEffect<CameraShake>, IDomains<CameraShake> {
    public static Seq<DomainRule<CameraShake>> Domains { get; } = [
        DomainRule.Of(static (CameraShake state) => state.Motion.Shake.Rate, static _ => Scale.Free with { Usual = Some((0d, 20d)) }),
    ];

    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static CameraShake Default { get; } = new() {
        Motion = new ShutterMotion { Shake = new Shake { Amplitude = new Vector2(0.003f), Rotation = Angle.FromDegrees(0.15) } },
    };

    private AffineTransform Transform => new() { Motion = Motion, Resampling = Resampling };

    public EffectNeeds Needs => Transform.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => Transform.Pass(input, context);
}

public sealed record ShutterMotion(float Position = 0.5f) {
    public Shake Shake { get; init; } = Shake.Default;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.Zero;
    [Description("Share of the exposure spent opening and closing the shutter, from a box to a triangle")]
    public Fraction Taper { get; init; } = Fraction.MinValue;

    public static ShutterMotion Default { get; } = new();

    internal Fin<Func<double, WarpSample>> Path(Pose motion, Matrix3x2 placed, Resampling resampling, EffectContext context)
        => (Shake.Still switch {
            true => Fin.Succ(CoordinateMap (float share) => new CoordinateMap.Planar(motion.Partial(share).Inverse * placed, resampling.Sampling, resampling.Edges)),
            false =>
                from shake in PoseShake.Validated(
                    Shake.Rate, Shake.Amplitude, (float)Shake.Rotation.Radians, Shake.Zoom, Shake.Octaves, HashSeed.Of(NoiseSequence.CameraShake, Shake.Seed),
                    Shake.Sway, Shake.Tremor, Shake.Coupling)
                let start = (float)Shake.Clock.At(context).Held.TotalSeconds
                let shutter = (float)Shutter.TotalSeconds
                select new Func<float, CoordinateMap>(share => new CoordinateMap.Shaken(
                    shake, start + shutter * share, motion.Partial(share).Inverse, placed, resampling.Sampling, resampling.Edges)),
        })
            .Map(Func<double, WarpSample> (map) => time => new WarpSample(map((float)time - Position),
                Vector4.One * (Taper == Fraction.MinValue ? 1f : float.Min(1f, 2f * (float)double.Min(time, 1d - time) / Taper))));
}

public sealed record Shake([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f, float Rate = 5f, int Seed = 0) {
    [Description("Slow changes of direction per second")]
    public float Sway { get; init; } = 0.8f;
    [Description("Share of motion at the faster rate")]
    [Range(0f, 1f)]
    public float Tremor { get; init; } = 0.25f;
    [Description("Share of roll following horizontal sway")]
    [Range(0f, 1f)]
    public float Coupling { get; init; } = 0.5f;
    public Vector2 Amplitude { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Octaves Octaves { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public static Shake Default { get; } = new();

    public bool Still => (Amplitude, Rotation, Zoom) == (Default.Amplitude, Default.Rotation, Default.Zoom);
}
