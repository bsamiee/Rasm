using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using UnitsNet;

namespace Rasm.Imaging.Warping;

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
    public Shake Shake { get; init; } = Shake.Default;
    public ShutterCurve Shutter { get; init; } = new(NodaTime.Duration.Zero);
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static AffineTransform Default { get; } = new() { Rotation = Angle.FromDegrees(3), Stretch = new Vector2(1.08f) };
    public static AffineTransform CameraShake { get; } = new() { Shake = new Shake { Amplitude = new Vector2(0.003f), Rotation = Angle.FromDegrees(0.15) } };

    public static Seq<DomainRule<AffineTransform>> Domains { get; } = Seq<Expression<Func<AffineTransform, Angle>>>(static held => held.SkewX, static held => held.SkewY)
        .Map(static skew => DomainRule.Of(skew, static _ => Scale.Angle.Within(-double.Pi / 2d, double.Pi / 2d)))
        .Add(DomainRule.Of(static (AffineTransform state) => state.Zoom, static _ => Scale.Free.Above(float.Epsilon) with { Usual = Some((0.5d, 2d)) }))
        .Add(DomainRule.Of(static (AffineTransform state) => state.Shake.Rate, static _ => Scale.Free with { Usual = Some((0d, 20d)) }))
        .Strict();

    public EffectNeeds Needs => Shake is { Still: true } or { Rate: 0f, Sway: 0f } ? EffectNeeds.None : Shake.Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from path in (
                   Pose.Validated(Travel * context.Extent.ShortSide, (float)Turn.Radians, new Vector2(Zoom), Vector2.Zero, context.Extent.Point(Pivot.Vector)),
                   Pose.Validated(
                       Offset * context.Extent.ShortSide, (float)Rotation.Radians, Stretch, new Vector2((float)SkewX.Radians, (float)SkewY.Radians),
                       context.Extent.Point(Pivot.Vector)),
                   Shake.Validated())
               .Apply((motion, placed, shake) => Path(motion, placed.Inverse, shake, context))
               .As()
           let radius = (Vector2.Max(Pivot.Vector, Vector2.One - Pivot.Vector) * new Vector2(context.Extent.Width, context.Extent.Height)).Length()
           let sweep = Travel.Length() * context.Extent.ShortSide + radius * (double.Abs(Turn.Radians) + double.Abs(double.Log(Zoom)))
           let drift = Shake.Amplitude.Length() * context.Extent.ShortSide + radius * (double.Abs(Shake.Rotation.Radians) + double.Abs(double.Log(Shake.Zoom)))
           let rate = float.Lerp(Shake.Sway, Shake.Rate, Shake.Tremor)
           let distance = sweep + drift * double.Tau * double.Abs(rate * Shutter.Exposure.TotalSeconds)
           let samples = int.Max(1, int.Min(context.Samples, int.CreateSaturating(double.Ceiling(distance / 2d))))
           let exposure = (
                   (Travel, Turn, Zoom) != (Vector2.Zero, Angle.Zero, 1f),
                   (Offset, Rotation, Stretch, SkewX, SkewY) != (Vector2.Zero, Angle.Zero, Vector2.One, Angle.Zero, Angle.Zero),
                   Shake.Still,
                   Shutter.Exposure == NodaTime.Duration.Zero) switch {
                       (false, false, true, _) => Option<Seq<WarpSample>>.None,
                       (true, _, _, _) or (false, _, false, false) => Some(CoordinateMap.Integrated((context with { Samples = samples }).Integration, path)),
                       (false, true, true, _) or (false, _, false, true) => Some(Seq(path(0.5d))),
                   }
           select exposure.Map(EffectResult (held) => new EffectResult.Movement(held));

    private Func<double, WarpSample> Path(Pose motion, Matrix3x2 placed, Shake shake, EffectContext context) {
        float start = (float)shake.Clock.At(context).Held.TotalSeconds;
        float exposure = (float)Shutter.Exposure.TotalSeconds;
        HashSeed seed = context.Seeded(shake.Seed);
        return light => {
            float share = (float)light - 0.5f + Shutter.Phase;
            Matrix3x2 moved = motion.Partial(share).Inverse;
            CoordinateMap map = shake.Still
                ? new CoordinateMap.Planar(moved * placed, Sampler)
                : new CoordinateMap.Shaken(shake, seed, start + exposure * share, moved, placed, Sampler);
            return new WarpSample(map, new Vector4(Shutter.Opened((float)light)));
        };
    }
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

    internal Fin<Shake> Validated()
        => Fault.Unless(
                Still || (TensorPrimitives.IsFiniteAll([Rate, Sway, (float)Rotation.Radians, Amplitude.X, Amplitude.Y])
                    && Tremor is >= 0f and <= 1f && Coupling is >= 0f and <= 1f && Zoom > 0f && float.IsNormal(Zoom)),
                ImagingReason.Range, this)
            .Map(_ => this);
}

internal sealed record Pose(Vector2 Offset, float Rotation, Vector2 Scale, Vector2 Skew, Vector2 Pivot) {
    internal Matrix3x2 Inverse
        => Matrix3x2.CreateTranslation(-Offset) * Matrix3x2.CreateRotation(Rotation, Pivot)
            * Matrix3x2.CreateSkew(0f, -Skew.Y, Pivot) * Matrix3x2.CreateSkew(-Skew.X, 0f, Pivot)
            * Matrix3x2.CreateScale(Vector2.One / Scale, Pivot);

    internal Pose Partial(float share) => new(Offset * share, Rotation * share, new Vector2(float.Pow(Scale.X, share), float.Pow(Scale.Y, share)), Skew * share, Pivot);

    internal static Fin<Pose> Validated(Vector2 offset, float rotation, Vector2 scale, Vector2 skew, Vector2 pivot)
        => Fault.Unless(
                float.IsFinite(rotation) && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(offset) & Vector2.IsFinite(pivot) & Vector2.IsFinite(scale)
                     & Vector2.GreaterThan(scale, Vector2.Zero) & Vector2.IsFinite(Vector2.One / scale) & Vector2.LessThan(Vector2.Abs(skew), new Vector2(float.Pi / 2f))),
                ImagingReason.Range, (offset, rotation, scale, skew, pivot))
            .Map(_ => new Pose(offset, rotation, scale, skew, pivot));
}
