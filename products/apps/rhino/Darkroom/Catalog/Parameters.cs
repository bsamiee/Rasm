using System.Numerics;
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
            : Fault.Of(DarkroomReason.HoldRange, value);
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
        (Exposure is 0f ? layer : new PixelPass.Point(layer, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(float.Exp2(Exposure)))))) switch {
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
    public static Fin<PixelPass> Data(Seq<Vector4> texels) => PixelFrame.Row(texels.AsSpan()).Map(static PixelPass (row) => new PixelPass.Data(new ImageSource.Frame(row)));
}
