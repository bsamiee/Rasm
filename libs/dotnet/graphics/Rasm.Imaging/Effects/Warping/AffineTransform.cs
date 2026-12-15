using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AffineTransform([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<AffineTransform>, IDomains<AffineTransform> {
    public Vector2 Offset { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Vector2 Scale { get; init; } = Vector2.One;
    public Angle SkewX { get; init; } = Angle.Zero;
    public Angle SkewY { get; init; } = Angle.Zero;
    public UnitPoint Pivot { get; init; } = UnitPoint.Center;
    public Vector2 Travel { get; init; } = Vector2.Zero;
    public Angle Turn { get; init; } = Angle.Zero;
    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static AffineTransform Default { get; } = new();

    public static Seq<DomainRule<AffineTransform>> Domains { get; } = Seq<Expression<Func<AffineTransform, Angle>>>(held => held.SkewX, held => held.SkewY)
        .Map(static skew => DomainRule.Of(skew, static _ => Rasm.UI.Editing.Quantities.Scale.Angle.Within(-double.Pi / 2d, double.Pi / 2d)))
        .Strict();

    public EffectNeeds Needs
        => Motion.Shake switch { { Still: true } or { Rate: 0f } => EffectNeeds.None,
            { Clock: var clock } => clock.Needs,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => from path in (
                   Pose.Validated(Travel * context.Extent.ShortSide, (float)Turn.Radians, new Vector2(Zoom), Vector2.Zero, context.Extent.Point(Pivot.Vector)),
                   Pose.Validated(
                       Offset * context.Extent.ShortSide, (float)Rotation.Radians, Scale, new Vector2((float)SkewX.Radians, (float)SkewY.Radians),
                       context.Extent.Point(Pivot.Vector)))
               .Apply((motion, placed) => Motion.Path(motion, placed.Inverse, Resampling, context))
               .As()
               .Flatten()
           let samples = (
                   (Travel, Turn, Zoom) != (Default.Travel, Default.Turn, Default.Zoom),
                   (Offset, Rotation, Scale, SkewX, SkewY) != (Default.Offset, Default.Rotation, Default.Scale, Default.SkewX, Default.SkewY),
                   Motion.Shake.Still,
                   Motion.Shutter == NodaTime.Duration.Zero) switch {
                       (false, false, true, _) => Option<Seq<WarpSample>>.None,
                       (true, _, _, _) or (false, _, false, false) => Some(CoordinateMap.Integrated(context.Integration, path)),
                       (false, true, true, _) or (false, _, false, true) => Some(Seq(path(0d))),
                   }
           select samples.Map(PixelPass (held) => new PixelPass.Warped(input, held));
}

public sealed record CameraShake : IEffect<CameraShake> {
    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Periodic };

    public static CameraShake Default { get; } = new();

    private AffineTransform Transform => AffineTransform.Default with { Motion = Motion, Resampling = Resampling };

    public EffectNeeds Needs => Transform.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Transform.Pass(input, context);
}

public sealed record ShutterMotion(float Position = 0.5f) {
    public Shake Shake { get; init; } = Shake.Default;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.Zero;

    public static ShutterMotion Default { get; } = new();

    internal Fin<Func<double, WarpSample>> Path(Pose motion, Matrix3x2 placed, Resampling resampling, EffectContext context)
        => (Shake.Still switch {
            true => Fin.Succ(CoordinateMap (float share) => new CoordinateMap.Planar(motion.Partial(share).Inverse * placed, resampling.Sampling, resampling.Edges)),
            false => from shake in PoseShake.Validated(
                         Shake.Rate, Shake.Amplitude, (float)Shake.Rotation.Radians, Shake.Zoom, Shake.Octaves, HashSeed.Of(NoiseStream.CameraShake, Shake.Seed))
                     let start = (float)Shake.Hold.Held(Shake.Clock.At(context)).TotalSeconds
                     let shutter = (float)Shutter.TotalSeconds
                     select CoordinateMap (float share) => new CoordinateMap.Shaken(
                         shake, start + shutter * share, motion.Partial(share).Inverse, placed, resampling.Sampling, resampling.Edges),
        })
            .Map(map => (double time) => new WarpSample(map((float)time - Position), Vector4.One));
}

public sealed record Shake([property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f, float Rate = 5f, int Seed = 0) {
    public Vector2 Amplitude { get; init; } = Vector2.Zero;
    public Angle Rotation { get; init; } = Angle.Zero;
    public Octaves Octaves { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    public static Shake Default { get; } = new();

    public bool Still => (Amplitude, Rotation, Zoom) == (Default.Amplitude, Default.Rotation, Default.Zoom);
}
