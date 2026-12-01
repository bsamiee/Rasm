using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [CONSTANTS] -----------------------------------------------------------------------

internal static class ReferenceFrame {
    public const float Height = 1080f;
    public const float GreaterSide = 1920f / Height;
}

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<DarkroomReason>>]
internal sealed partial class Hold {
    private static readonly Duration Shortest = Duration.FromMilliseconds(1);
    private static readonly Duration Longest = Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(Shortest);

    public uint Period(Duration clock) => uint.CreateTruncating(Periods(clock));

    public Duration Held(Duration clock) => Duration.FromNanoseconds(_value.ToInt128Nanoseconds() * Periods(clock));

    private Int128 Periods(Duration clock) =>
        Int128.DivRem(clock.ToInt128Nanoseconds(), _value.ToInt128Nanoseconds()) switch {
            var (period, remainder) => remainder < 0 ? period - 1 : period,
        };

    static partial void ValidateFactoryArguments(ref Fault<DarkroomReason>? validationError, ref Duration value) =>
        validationError = value >= Shortest && value <= Longest ? null
            : Fault.Of(DarkroomReason.Invalid, value);
}

internal sealed record Timing(Duration Clock, float Pace) {
    private const long Wrap = (1 << 14) * NodaConstants.NanosecondsPerSecond;

    public static Timing Default { get; } = new(Duration.Zero, 1f);

    public Duration At(PassContext context) =>
        Duration.FromNanoseconds((Clock + context.Time.Map(time => time * Pace).IfNone(Duration.Zero)).ToInt128Nanoseconds() % Wrap);
}

internal sealed record FieldPlacement(Vector2 Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(new Vector2(0.5f), Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center), Rotation);
}

internal sealed record GeneratedLayer(BlendingMode Mode, float Exposure) {
    public static GeneratedLayer Default { get; } = new(BlendingMode.Normal, 0f);
    public static GeneratedLayer Added { get; } = Default with { Mode = BlendingMode.Add };

    public PixelPass Over(PixelPass input, PixelPass layer, float opacity = 1f) =>
        Mode.Composite(input, Exposure is 0f ? layer : new PixelPass.Point(layer, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(float.Exp2(Exposure))))), opacity, []);
}

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct NoiseTerms(Vector4 Source, Vector4 Octaves, Vector4 Shape, uint Basis, int Dimensions, uint Variant, uint Profile) {
    public static NoiseTerms Of(NoiseSource source, float time) =>
        Of(source.Basis, new Vector4(source.ScaleX, source.ScaleY, source.DriftX * time, source.DriftY * time), source.Evolution * time);

    public static NoiseTerms Of(NoiseBasis basis) => Of(basis, new Vector4(1f, 1f, 0f, 0f), 0f);

    private static NoiseTerms Of(NoiseBasis basis, Vector4 source, float lift) =>
        basis.Switch(
            new NoiseTerms(source, Vector4.Zero, new Vector4(0f, 0f, 0f, lift), KernelCodes.Code(basis), 0, 0u, 0u),
            perlin: static (terms, perlin) => terms with {
                Octaves = Spread(perlin.Octaves, perlin.Distortion),
                Shape = new Vector4(perlin.Offset, perlin.Gain, 0f, terms.Shape.W),
                Dimensions = perlin.Dimensions.Key,
                Variant = KernelCodes.Ordinal(Fractal.Items, perlin.Fractal),
            },
            voronoi: static (terms, voronoi) => terms with {
                Octaves = Spread(voronoi.Noise.Octaves, 0f),
                Shape = new Vector4(voronoi.Noise.Exponent, voronoi.Noise.Randomness, voronoi.Noise.Smoothness, terms.Shape.W),
                Dimensions = voronoi.Noise.Dimensions.Key,
                Variant = KernelCodes.Ordinal(VoronoiFeature.Items, voronoi.Noise.Feature),
            },
            gabor: static (terms, gabor) => terms with {
                Shape = new Vector4(gabor.Frequency, gabor.Anisotropy, (float)gabor.Orientation.Radians, terms.Shape.W),
                Dimensions = gabor.Dimensions.Key,
            },
            magic: static (terms, magic) => terms with {
                Shape = new Vector4(magic.Noise.Distortion, 0f, 0f, terms.Shape.W),
                Dimensions = NoiseDimensions.Three.Key,
                Variant = (uint)magic.Noise.Depth,
            },
            wave: static (terms, wave) => terms with {
                Octaves = Spread(wave.Octaves, wave.Distortion),
                Shape = new Vector4((float)wave.Phase.Radians, wave.DetailScale, 0f, terms.Shape.W),
                Dimensions = wave.Dimensions.Key,
                Variant = KernelCodes.Ordinal(WaveForm.Items, wave.Form),
                Profile = KernelCodes.Ordinal(WaveProfile.Items, wave.Profile),
            },
            white: static (terms, white) => terms with { Dimensions = white.Dimensions.Key });

    private static Vector4 Spread(Octaves octaves, float distortion) => new(octaves.Detail, octaves.Roughness, octaves.Lacunarity, distortion);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LayerPasses {
    extension(PixelPass pass) {
        public PixelPass Times(PixelPass light) =>
            new PixelPass.Positional(BlendingMode.Multiply.Composite(pass.Opaque, light.Opaque, 1f, []),
                new PositionalOperation.Channels(Some(pass), ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));
    }
}

internal static class OptionalLengths {
    extension(Option<ShortSideLength> length) {
        public float Share => length.Map(static held => (float)held).IfNone(0f);

        public double Pixels(PixelExtent extent) => length.Map(held => held.Pixels(extent)).IfNone(0d);
    }
}

internal static class CameraWindows {
    extension(Camera camera) {
        public Option<(Vector4 Window, uint Parallel)> Window =>
            camera.Lens.Switch(
                rectilinear: static lens => Some((Placed(lens.Window), 0u)),
                fitted: static _ => Option<(Vector4, uint)>.None,
                orthographic: static lens => Some((Placed(lens.Window), 1u)),
                equirectangular: static _ => Option<(Vector4, uint)>.None,
                cylindrical: static _ => Option<(Vector4, uint)>.None,
                equidistant: static _ => Option<(Vector4, uint)>.None,
                equisolid: static _ => Option<(Vector4, uint)>.None,
                stereographic: static _ => Option<(Vector4, uint)>.None,
                panini: static _ => Option<(Vector4, uint)>.None);
    }

    private static Vector4 Placed(ViewWindow window) => new(window.Center, window.Size.X, window.Size.Y);
}

internal static class KernelTables {
    public static Fin<PixelPass> Data(Seq<Vector4> texels) =>
        PixelExtent.Validated(texels.Count, 1).Map(PixelPass (extent) => new PixelPass.Data(new ImageSource.Frame(new PixelFrame(default, extent, extent,
            block => texels.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))))));
}
