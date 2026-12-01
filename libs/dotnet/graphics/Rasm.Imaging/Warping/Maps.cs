using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class Sampling {
    public static readonly Sampling Nearest = new("nearest", 0);
    public static readonly Sampling Linear = new("linear", 1);
    public static readonly Sampling Cubic = new("cubic", 2);
    public static readonly Sampling Lanczos = new("lanczos", 4);

    public int Reach { get; }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Pose {
    public Vector2 Offset { get; }
    public float Rotation { get; }
    public Vector2 Scale { get; }
    public Vector2 Skew { get; }
    public Vector2 Pivot { get; }

    public Matrix3x2 Inverse =>
        Matrix3x2.CreateTranslation(-Offset) * Matrix3x2.CreateRotation(Rotation, Pivot) * Matrix3x2.CreateSkew(0f, -Skew.Y, Pivot) * Matrix3x2.CreateSkew(-Skew.X, 0f, Pivot) * Matrix3x2.CreateScale(Vector2.One / Scale, Pivot);

    public Pose Partial(float share) => new(Offset * share, Rotation * share, new Vector2(float.Pow(Scale.X, share), float.Pow(Scale.Y, share)), Skew * share, Pivot);

    public static Fin<Pose> Validated(Vector2 offset, float rotation, Vector2 scale, Vector2 skew, Vector2 pivot) =>
        Fault.Unless(Vector2.AllWhereAllBitsSet(Vector2.GreaterThan(scale, Vector2.Zero) & Vector2.LessThan(Vector2.Abs(skew), new Vector2(float.Pi / 2f))), ImagingReason.Range, (scale, skew)).Map(_ => new Pose(offset, rotation, scale, skew, pivot));
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class PoseShake {
    public float Rate { get; }
    public Vector2 Amplitude { get; }
    public float Rotation { get; }
    public float Zoom { get; }
    public Octaves Octaves { get; }
    public HashSeed Seed { get; }

    public static Fin<PoseShake> Validated(float rate, Vector2 amplitude, float rotation, float zoom, Octaves octaves, HashSeed seed) =>
        Fault.Unless(
                Seq(rate, rotation, octaves.Detail, octaves.Roughness, octaves.Lacunarity).ForAll(float.IsFinite) && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(amplitude))
                && zoom > 0f && float.IsNormal(zoom),
                ImagingReason.Range, (rate, amplitude, rotation, zoom, octaves))
            .Map(_ => new PoseShake(rate, amplitude, rotation, zoom, octaves, seed));
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Displacement {
    public sealed record Twirl(float Angle, ShortSideLength Radius, float Falloff, int Arms, float ArmOffset) : Displacement;

    public sealed record Bulge(float Amount, Vector2 Axes, ShortSideLength Radius) : Displacement;

    public sealed record Wave : Displacement {
        private Wave(
            WaveProfile profile, int count, (ShortSideLength Low, ShortSideLength High) wavelength, (float Low, float High) amplitude, Vector2 amount, float direction, float spread, float shift,
            Option<(Angle Turn, ShortSideLength Radius)> rings, HashSeed seed) =>
            (Profile, Count, Wavelength, Amplitude, Amount, Direction, Spread, Shift, Rings, Seed) = (profile, count, wavelength, amplitude, amount, direction, spread, shift, rings, seed);

        public WaveProfile Profile { get; }
        public int Count { get; }
        public (ShortSideLength Low, ShortSideLength High) Wavelength { get; }
        public (float Low, float High) Amplitude { get; }
        public Vector2 Amount { get; }
        public float Direction { get; }
        public float Spread { get; }
        public float Shift { get; }
        public Option<(Angle Turn, ShortSideLength Radius)> Rings { get; }
        public HashSeed Seed { get; }

        public static Fin<Wave> Validated(
            WaveProfile profile, int count, (ShortSideLength Low, ShortSideLength High) wavelength, (float Low, float High) amplitude, Vector2 amount, float direction, float spread, float shift,
            Option<(Angle Turn, ShortSideLength Radius)> rings, HashSeed seed) =>
            Fault.Unless(count >= 1, ImagingReason.Range, count).Map(_ => new Wave(profile, count, wavelength, amplitude, amount, direction, spread, shift, rings, seed));
    }

    public sealed record Turbulence(NoiseSource Source, Vector2 Amount, float Time, HashSeed Seed) : Displacement;

    public sealed record Kaleidoscope : Displacement {
        private Kaleidoscope(int count, float rotation, float zoom) => (Count, Rotation, Zoom) = (count, rotation, zoom);

        public int Count { get; }
        public float Rotation { get; }
        public float Zoom { get; }

        public static Fin<Kaleidoscope> Validated(int count, float rotation, float zoom) =>
            Fault.Unless(count >= 1 && float.IsFinite(rotation) && zoom > 0f && float.IsFinite(zoom), ImagingReason.Range, (count, rotation, zoom)).Map(_ => new Kaleidoscope(count, rotation, zoom));
    }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record CoordinateMap {

    // --- [SAMPLING]

    private CoordinateMap(Sampling sampling, (WrapMode Across, WrapMode Down) wrap) => (Sampling, Wrap) = (sampling, wrap);

    public Sampling Sampling { get; }
    public (WrapMode Across, WrapMode Down) Wrap { get; }

    // --- [INTEGRATION]

    public static Seq<WarpSample> Integrated(GaussLegendreRule rule, Func<double, WarpSample> path) =>
        toSeq(Range(0, rule.Order)).Map(step => path(rule.GetAbscissa(step)) switch { var sample => sample with { Gains = sample.Gains * (float)rule.GetWeight(step) } });

    public static Fin<Seq<WarpSample>> Dispersed(GaussLegendreRule rule, LensDistortion lens, double dispersion, Func<LensDistortion, CoordinateMap> map) =>
        Seq(new GaussLegendreRule(-1d, 0d, rule.Order), new GaussLegendreRule(0d, 1d, rule.Order))
            .Bind(static panel => toSeq(Range(0, panel.Order)).Map(step => (Shift: panel.GetAbscissa(step), Weight: panel.GetWeight(step))))
            .Traverse(node => LensDistortion.Validated(lens.K1 + (node.Shift * dispersion / 4d), lens.K2, lens.P1, lens.P2, lens.K3).Map(shifted => new WarpSample(
                map(shifted), Vector4.Max(Vector4.Zero, new Vector4((float)-node.Shift, (float)(1d - double.Abs(node.Shift)), (float)node.Shift, 1f)) * (float)node.Weight)))
            .As();

    // --- [CASES]

    public sealed record STMap(PixelPass Coordinates, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap);

    public sealed record Offsets(PixelPass Plane, Matrix4x4 Gain, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap);

    public sealed record Gradient(PixelPass Height, Matrix3x2 Gain, Option<PixelPass> Plane, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap);

    public sealed record Composed(CoordinateMap First, CoordinateMap Second) : CoordinateMap(First.Sampling, First.Wrap);

    public sealed record Planar(Matrix4x4 Homography, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap) {
        public Planar(Matrix3x2 transform, Sampling sampling, (WrapMode Across, WrapMode Down) wrap) : this(new Matrix4x4(transform), sampling, wrap) { }

        public static Planar Pinned(FrameQuad quad, PixelExtent source, Sampling sampling, (WrapMode Across, WrapMode Down) wrap) =>
            new(quad.Inverse * Matrix4x4.CreateScale(source.Width, source.Height, 1f), sampling, wrap);
    }

    public sealed record Reprojection(Projection Output, Projection Input, Quaternion Turn, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap) {
        public static Reprojection Panorama(Camera camera, Projection output, PanoramaView view, Sampling sampling, (WrapMode Across, WrapMode Down) wrap) =>
            Vector3.Transform(Vector3.UnitZ, Quaternion.Conjugate(camera.Orientation)) switch {
                var up => new Reprojection(
                    output, camera.Lens,
                    Quaternion.Conjugate(output.Upright ? view.Rotation * Quaternion.CreateFromYawPitchRoll(0f, float.Atan2(-up.Z, float.Hypot(up.X, up.Y)), float.Atan2(up.X, up.Y)) : view.Rotation),
                    sampling, wrap),
            };
    }

    public sealed record Displacement(Warping.Displacement Field, Vector2 Center, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap);

    public sealed record Polar(bool Inverse, Vector2 Center, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap);

    public sealed record Shaken(PoseShake Shake, float Time, Matrix3x2 Motion, Matrix3x2 Placed, Sampling Sampling, (WrapMode Across, WrapMode Down) Wrap) : CoordinateMap(Sampling, Wrap);
}
