using System.Numerics;
using Darkroom.Chain;
using NodaTime;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum NoiseStream : uint {
    FilmGrain = 0u,
    SensorNoise = 1u,
    VideoSync = 2u,
    Glitch = 3u,
    Mosaic = 4u,
    GlyphCells = 5u,
    FilmMarks = 6u,
    FilmFlicker = 7u,
    WaveWarp = 8u,
    Turbulence = 9u,
    Glass = 10u,
    CameraShake = 11u,
    NoiseTexture = 12u,
    Fog = 13u,
    Starfield = 14u,
    ParticleField = 15u,
    Shapes = 16u,
    Lightning = 17u,
    Grid = 18u,
    LensFlare = 19u,
    LightRays = 20u,
    StarGlare = 21u,
    FilmWeave = 22u,
    VideoNoise = 23u,
    VideoSnow = 24u,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

internal static class ReferenceFrame {
    public const float Height = 1080f;
    public const float GreaterSide = 1920f / Height;
}

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<NodaTime.Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<DarkroomReason>>]
internal sealed partial class Hold {
    private static readonly NodaTime.Duration s_shortest = NodaTime.Duration.FromMilliseconds(1);
    private static readonly NodaTime.Duration s_longest = NodaTime.Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(s_shortest);

    public uint Period(NodaTime.Duration clock) => uint.CreateTruncating(Periods(clock));

    public NodaTime.Duration Held(NodaTime.Duration clock) => NodaTime.Duration.FromNanoseconds(_value.ToInt128Nanoseconds() * Periods(clock));

    private Int128 Periods(NodaTime.Duration clock)
        => Int128.DivRem(clock.ToInt128Nanoseconds(), _value.ToInt128Nanoseconds()) switch {
            var (period, remainder) => remainder < 0 ? period - 1 : period,
        };

    static partial void ValidateFactoryArguments(ref Fault<DarkroomReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null
            : Fault.Of(DarkroomReason.HoldRange, value);
}

internal sealed record Timing(NodaTime.Duration Clock, float Pace) {
    private const long Wrap = (1 << 14) * NodaConstants.NanosecondsPerSecond;

    public static Timing Default { get; } = new(NodaTime.Duration.Zero, 1f);

    public NodaTime.Duration At(PassContext context)
        => NodaTime.Duration.FromNanoseconds((Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % Wrap);
}

internal sealed record FieldPlacement(Vector2 Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(new Vector2(0.5f), Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center), Rotation);
}

internal sealed record GeneratedLayer(BlendingMode Mode, float Exposure) {
    public static GeneratedLayer Default { get; } = new(BlendingMode.Normal, 0f);
    public static GeneratedLayer Added { get; } = Default with { Mode = BlendingMode.Add };

    public PixelPass Over(PixelPass input, PixelPass layer, float opacity = 1f)
        => (Exposure is 0f ? layer : new PixelPass.Point(layer, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(float.Exp2(Exposure)))))) switch {
            var gained when Mode == BlendingMode.Normal => Mode.Composite(input, gained, opacity, []),
            var gained => Mode.Mixed(input, gained, opacity, [new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(gained), Inverted: false)]).IfNone(input),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LayerPasses {
    extension(PixelPass pass) {
        public PixelPass Times(PixelPass light) => BlendingMode.Multiply.Composite(pass.Opaque, light.Opaque, 1f, []).WithAlpha(pass);
    }
}

internal static class OptionalLengths {
    extension(Option<ShortSideLength> length) {
        public float Share => length.Map(static held => (float)held).IfNone(0f);

        public double Pixels(PixelExtent extent) => length.Map(held => held.Pixels(extent)).IfNone(0d);
    }
}

internal static class NoiseStreams {
    extension(NoiseStream stream) {
        public HashSeed Seed(int seed, uint shot = 0u) => new(seed, shot, (uint)stream);
    }
}

internal static class KernelTables {
    public static Fin<PixelPass> Data(Seq<Vector4> texels) => PixelFrame.Row(texels.AsSpan()).Map(static PixelPass (row) => new PixelPass.Data(new ImageSource.Frame(row)));
}
