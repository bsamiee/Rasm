using System.Numerics;
using System.Numerics.Tensors;
using System.Text.Json;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class Sampling {
    public static readonly Sampling Nearest = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Nearest)), 0, metal_sampling_code.nearest);
    public static readonly Sampling Linear = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Linear)), 1, metal_sampling_code.linear);
    public static readonly Sampling Cubic = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Cubic)), 2, metal_sampling_code.cubic);
    public static readonly Sampling Lanczos = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Lanczos)), 4, metal_sampling_code.lanczos);

    public int Reach { get; }
    public metal_sampling_code Code { get; }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Pose {
    public Vector2 Offset { get; }
    public float Rotation { get; }
    public Vector2 Scale { get; }
    public Vector2 Skew { get; }
    public Vector2 Pivot { get; }

    public Matrix3x2 Inverse
        => Matrix3x2.CreateTranslation(-Offset) * Matrix3x2.CreateRotation(Rotation, Pivot)
            * Matrix3x2.CreateSkew(0f, -Skew.Y, Pivot) * Matrix3x2.CreateSkew(-Skew.X, 0f, Pivot)
            * Matrix3x2.CreateScale(Vector2.One / Scale, Pivot);

    public Pose Partial(float share) => new(Offset * share, Rotation * share, new Vector2(float.Pow(Scale.X, share), float.Pow(Scale.Y, share)), Skew * share, Pivot);

    [MethodShape]
    public static Fin<Pose> Validated(Vector2 offset, float rotation, Vector2 scale, Vector2 skew, Vector2 pivot)
        => Fault.Unless(
                float.IsFinite(rotation) && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(offset) & Vector2.IsFinite(pivot) & Vector2.IsFinite(scale)
                     & Vector2.GreaterThan(scale, Vector2.Zero) & Vector2.IsFinite(Vector2.One / scale) & Vector2.LessThan(Vector2.Abs(skew), new Vector2(float.Pi / 2f))),
                ImagingReason.Range, (offset, rotation, scale, skew, pivot))
            .Map(_ => new Pose(offset, rotation, scale, skew, pivot));
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class PoseShake {
    public float Rate { get; }
    public float Sway { get; }
    public float Tremor { get; }
    public float Coupling { get; }
    public Vector2 Amplitude { get; }
    public float Rotation { get; }
    public float Zoom { get; }
    public Octaves Octaves { get; }
    public HashSeed Seed { get; }

    [MethodShape]
    public static Fin<PoseShake> Validated(
        float rate, Vector2 amplitude, float rotation, float zoom, Octaves octaves, HashSeed seed, float sway = 0f, float tremor = 1f, float coupling = 0f)
        => Fault.Unless(
                TensorPrimitives.IsFiniteAll([rate, sway, rotation, amplitude.X, amplitude.Y]) && tremor is >= 0f and <= 1f && coupling is >= 0f and <= 1f
                && zoom > 0f && float.IsNormal(zoom),
                ImagingReason.Range, (rate, sway, tremor, coupling, amplitude, rotation, zoom))
            .Map(_ => new PoseShake(rate, sway, tremor, coupling, amplitude, rotation, zoom, octaves, seed));
}

public closed record Displacement {
    public sealed record Twirl(float Angle, ShortSideLength Radius, float Falloff, int Arms, float ArmOffset) : Displacement;

    public sealed record Bulge(float Amount, Vector2 Axes, ShortSideLength Radius) : Displacement;

    public sealed record Brush(Vector2 Center, Vector2 Travel, ShortSideLength Radius, float Pressure, float Turn, float Falloff) : Displacement;

    public sealed record EdgeCurl(ShortSideLength HalfHeight, float Band, float Curl, float Pinch) : Displacement;

    public sealed record Wave : Displacement {
        public WaveProfile Profile { get; }
        public int Count { get; }
        public (ShortSideLength Low, ShortSideLength High) Wavelength { get; }
        public (float Low, float High) Amplitude { get; }
        public Vector2 Amount { get; }
        public float Direction { get; }
        public float Spread { get; }
        public float Shift { get; }
        public float Decay { get; }
        public Option<(Angle Turn, ShortSideLength Radius)> Rings { get; }
        public HashSeed Seed { get; }

        private Wave(
            WaveProfile profile, int count, (ShortSideLength Low, ShortSideLength High) wavelength, (float Low, float High) amplitude,
            Vector2 amount, float direction, float spread, float shift, Option<(Angle Turn, ShortSideLength Radius)> rings, HashSeed seed, float decay)
            => (Profile, Count, Wavelength, Amplitude, Amount, Direction, Spread, Shift, Rings, Seed, Decay)
                = (profile, count, wavelength, amplitude, amount, direction, spread, shift, rings, seed, decay);

        [MethodShape]
        public static Fin<Wave> Validated(
            WaveProfile profile, int count, (ShortSideLength Low, ShortSideLength High) wavelength, (float Low, float High) amplitude,
            Vector2 amount, float direction, float spread, float shift, Option<(Angle Turn, ShortSideLength Radius)> rings, HashSeed seed, float decay)
            => from _ in Fault.Unless(count >= 1, ImagingReason.Range, count)
               from valid in Fault.Unless(
                   float.IsNormal(wavelength.Low) && float.IsNormal(wavelength.High) && decay is >= 0f and < float.PositiveInfinity
                   && TensorPrimitives.IsFiniteAll([amplitude.Low, amplitude.High, amount.X, amount.Y, direction, spread, shift])
                   && rings.ForAll(static ring => float.IsNormal(ring.Radius) && float.IsFinite((float)ring.Turn.Radians)),
                   ImagingReason.Range, (wavelength, amplitude, amount, direction, spread, shift, rings, decay))
               select new Wave(profile, count, wavelength, amplitude, amount, direction, spread, shift, rings, seed, decay);
    }

    public sealed record Turbulence(NoiseSource Source, Vector2 Amount, double Time, HashSeed Seed) : Displacement;

    public sealed record Kaleidoscope : Displacement {
        public int Count { get; }
        public float Rotation { get; }
        public float Zoom { get; }

        private Kaleidoscope(int count, float rotation, float zoom) => (Count, Rotation, Zoom) = (count, rotation, zoom);

        [MethodShape]
        public static Fin<Kaleidoscope> Validated(int count, float rotation, float zoom)
            => Fault.Unless(count >= 1 && float.IsFinite(rotation) && zoom is > 0f and < float.PositiveInfinity, ImagingReason.Range, (count, rotation, zoom))
                .Map(_ => new Kaleidoscope(count, rotation, zoom));
    }
}

public closed record CoordinateMap {
    public sealed record STMap(PixelPass Coordinates, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap)
        : CoordinateMap(Sampling, Wrap);

    public sealed record Offsets(PixelPass Plane, Matrix4x4 Gain, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap)
        : CoordinateMap(Sampling, Wrap);

    public sealed record Gradient(
        PixelPass Height, Matrix3x2 Gain, Option<PixelPass> Plane, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap,
        Option<PixelPass> Light = default, float Refraction = 1f, float Dispersion = 0f) : CoordinateMap(Sampling, Wrap);

    public sealed record Composed(CoordinateMap First, CoordinateMap Second) : CoordinateMap(First.Sampling, First.Wrap) {
        public CoordinateMap First { get; } = First;
    }

    public sealed record Planar(Matrix4x4 Homography, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap)
        : CoordinateMap(Sampling, Wrap) {
        public Planar(Matrix3x2 transform, Sampling sampling, (WrapMode Across, WrapMode Down) wrap) : this(new Matrix4x4(transform), sampling, wrap) { }

        public static Planar Pinned(FrameQuad quad, PixelExtent source, Sampling sampling, (WrapMode Across, WrapMode Down) wrap)
            => new(quad.Inverse * Matrix4x4.CreateScale(source.Width, source.Height, 1f), sampling, wrap);

        public static Planar Unpinned(FrameQuad quad, PixelExtent frame, Sampling sampling, (WrapMode Across, WrapMode Down) wrap)
            => new(Matrix4x4.CreateScale(1f / frame.Width, 1f / frame.Height, 1f) * quad.Homography, sampling, wrap);
    }

    public sealed record Reprojection(Projection Output, Projection Input, Quaternion Turn, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap)
        : CoordinateMap(Sampling, Wrap) {
        public static Reprojection Panorama(Camera camera, Projection output, PanoramaView view, Sampling sampling, (WrapMode Across, WrapMode Down) wrap) {
            Vector3 up = Vector3.Transform(Vector3.UnitZ, Quaternion.Conjugate(camera.Orientation));
            return new Reprojection(
                output, camera.Lens,
                Quaternion.Conjugate(output.Upright
                    ? view.Rotation * Quaternion.CreateFromYawPitchRoll(0f, float.Atan2(-up.Z, float.Hypot(up.X, up.Y)), float.Atan2(up.X, up.Y))
                    : view.Rotation),
                sampling, wrap);
        }
    }

    public sealed record Displacement(Warping.Displacement Field, Vector2 Center, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap)
        : CoordinateMap(Sampling, Wrap);

    public sealed record Polar(bool Inverse, Vector2 Center, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap, Angle Feather = default)
        : CoordinateMap(Sampling, Wrap);

    public sealed record Shaken(PoseShake Shake, float Time, Matrix3x2 Motion, Matrix3x2 Placed, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap)
        : CoordinateMap(Sampling, Wrap);

    public Sampling Sampling { get; }
    public (WrapMode Across, WrapMode Down) Wrap { get; }

    private CoordinateMap(Sampling sampling, (WrapMode Across, WrapMode Down) wrap) => (Sampling, Wrap) = (sampling, wrap);

    public static Seq<WarpSample> Integrated(GaussLegendreRule rule, Func<double, WarpSample> path)
        => rule.Project((position, weight) => {
            WarpSample sample = path(position);
            return sample with { Gains = sample.Gains * weight };
        });

    public static Fin<Seq<WarpSample>> Dispersed(GaussLegendreRule rule, LensDistortion lens, double dispersion, int order, Func<LensDistortion, CoordinateMap> map)
        => from valid in Fault.Unless(order is 2 or 4 or 6, ImagingReason.Range, order)
           let panel = rule.On(0d, 1d)
           let nodes = Seq(-1d, 0d).Bind(start => panel.Project((position, weight) => (Shift: position + start, Weight: weight)))
           from samples in nodes.Traverse(node => {
               double delta = node.Shift * dispersion / 4d;
               Vector4 gains = new((float)-node.Shift, (float)(1d - double.Abs(node.Shift)), (float)node.Shift, 1f);
               return LensDistortion.Validated(
                       order is 2 ? lens.K1 + delta : lens.K1, order is 4 ? lens.K2 + delta : lens.K2, lens.P1, lens.P2, order is 6 ? lens.K3 + delta : lens.K3)
                   .Map(shifted => new WarpSample(map(shifted), Vector4.Max(Vector4.Zero, gains) * node.Weight));
           }).As()
           select samples;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Quadrature {
    extension(GaussLegendreRule rule) {
        internal GaussLegendreRule On(double begin, double end)
            => rule.IntervalBegin == begin && rule.IntervalEnd == end ? rule : new GaussLegendreRule(begin, end, rule.Order);

        internal Seq<T> Project<T>(Func<double, float, T> sample)
            => toSeq(Range(0, rule.Order)).Map(index => sample(rule.GetAbscissa(index), (float)rule.GetWeight(index)));

        internal Seq<Vector2> Samples => rule.Project(static (position, weight) => new Vector2((float)position, weight));
    }
}
