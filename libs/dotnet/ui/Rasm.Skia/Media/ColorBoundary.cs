using System.Numerics;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

internal sealed class ColorBoundary {
    private readonly Matrix4x4 _fromSrgb;
    private readonly SKColorSpaceTransferFn _encode;
    private readonly bool _identity;

    private ColorBoundary(SKColorSpace destination, SKColorType precision, float headroom, SKColorSpaceXyz primaries, SKColorSpaceTransferFn transfer) {
        Destination = destination;
        Headroom = float.Max(1f, headroom);
        _identity = SKColorSpace.Equal(destination, SkiaColors.Srgb);
        _encode = transfer.Invert();
        IsLinear = destination.GammaIsLinear;
        NeedsExtendedLayer = Headroom > 1f || precision is SKColorType.RgbaF16 or SKColorType.RgbaF32 || !_identity;
        Configuration = SkiaColors.Gamut(primaries);
        _fromSrgb = Matrix(SKColorSpaceXyz.Concat(primaries.Invert(), SKColorSpaceXyz.Srgb).Values);
        float[] xyz = primaries.Values;
        Primaries = [xyz[0], xyz[3], xyz[6], xyz[1], xyz[4], xyz[7], xyz[2], xyz[5], xyz[8]];
        Vector3 light = new(xyz[3], xyz[4], xyz[5]);
        float white = Vector3.Dot(light, Vector3.One);
        Luma = white > 1e-5f ? light / white : FilterFunction.s_luma;
    }

    internal static ColorBoundary Srgb { get; } = Of(SkiaColors.Srgb, SKColorType.Rgba8888, 1f);

    internal SKColorSpace Destination { get; }
    internal float Headroom { get; }
    internal bool IsLinear { get; }
    internal bool NeedsExtendedLayer { get; }
    internal Vector3 Luma { get; }
    internal float[] Primaries { get; }
    internal Configuration Configuration { get; }

    internal static ColorBoundary Of(SKColorSpace space, SKColorType precision, float headroom)
        => new(space, precision, headroom,
            space.ToColorSpaceXyz(out SKColorSpaceXyz matrix) ? matrix : SKColorSpaceXyz.Srgb,
            space.GetNumericalTransferFunction(out SKColorSpaceTransferFn fn) ? fn : SKColorSpaceTransferFn.Srgb);

    internal SKColorF ToWorking(SKColorF color) => _identity ? color : Converted(color);

    private SKColorF Converted(SKColorF color) {
        SKColorSpaceTransferFn srgb = SKColorSpaceTransferFn.Srgb;
        Vector3 linear = Vector3.Transform(new Vector3(Signed(srgb, color.Red), Signed(srgb, color.Green), Signed(srgb, color.Blue)), _fromSrgb);
        return new(Signed(_encode, linear.X), Signed(_encode, linear.Y), Signed(_encode, linear.Z), color.Alpha);
    }

    private static Matrix4x4 Matrix(ReadOnlySpan<float> rows)
        => new(rows[0], rows[3], rows[6], 0f, rows[1], rows[4], rows[7], 0f, rows[2], rows[5], rows[8], 0f, 0f, 0f, 0f, 1f);

    private static float Signed(SKColorSpaceTransferFn fn, float value) => float.CopySign(fn.Transform(float.Abs(value)), value);

}
