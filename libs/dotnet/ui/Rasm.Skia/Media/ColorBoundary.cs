using System.Numerics;
using System.Runtime.InteropServices;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ColorBoundary {
    internal static ColorBoundary Srgb { get; } = Of(SkiaColors.Srgb, SKColorType.Rgba8888, 1f);

    internal SKColorSpace Destination { get; }
    internal float Headroom { get; }
    internal bool IsLinear { get; }
    internal bool PreservesExtendedRange { get; }
    internal bool NeedsExtendedLayer { get; }
    internal Vector3 Luma { get; }
    internal ReadOnlyMemory<float> Primaries { get; }
    internal Configuration Configuration { get; }
    internal Option<ColourSpace> Encoding { get; }

    private ColorBoundary(SKColorSpace destination, SKColorType precision, float headroom, SKColorSpaceXyz primaries) {
        Destination = destination;
        Headroom = headroom is > 1f and < float.PositiveInfinity ? headroom : 1f;
        IsLinear = destination.GammaIsLinear;
        PreservesExtendedRange = Headroom > 1f || precision is SKColorType.Bgr101010xXR or SKColorType.Bgra10101010XR
            or SKColorType.RgbaF16 or SKColorType.RgbF16F16F16x or SKColorType.RgbaF32;
        NeedsExtendedLayer = PreservesExtendedRange || !destination.IsSrgb
            || precision is SKColorType.Rgba1010102 or SKColorType.Bgra1010102 or SKColorType.Rgb101010x or SKColorType.Bgr101010x;
        Configuration = SkiaColors.GamutOf(destination, primaries);
        Encoding = SkiaColors.Matches(destination, primaries, SkiaColors.SpaceOf(Configuration)) ? Some(IsLinear ? ColourSpace.RgbLinear : ColourSpace.Rgb) : None;
        float[] xyz = primaries.Values;
        Primaries = (float[])[xyz[0], xyz[3], xyz[6], xyz[1], xyz[4], xyz[7], xyz[2], xyz[5], xyz[8]];
        Luma = new(Luminance(1d, 0d, 0d), Luminance(0d, 1d, 0d), Luminance(0d, 0d, 1d));

        float Luminance(double red, double green, double blue) => (float)new Unicolour(Configuration, ColourSpace.RgbLinear, red, green, blue).RelativeLuminance;
    }

    internal static ColorBoundary Of(SKColorSpace space, SKColorType precision, float headroom)
        => new(space, precision, headroom, space.ToColorSpaceXyz(out SKColorSpaceXyz matrix) ? matrix : SKColorSpaceXyz.Srgb);

    internal SKColorF ToWorking(Unicolour color)
        => Encoding.Filter(_ => color.Configuration == Configuration).Match(
            Some: encoding => {
                (double red, double green, double blue) = color.GetRepresentation(encoding);
                return new((float)red, (float)green, (float)blue, (float)color.Alpha.A);
            },
            None: () => ToWorking(color.ToSKColorF()));

    internal SKColorF ToWorking(SKColorF color) {
        return Destination.IsSrgb ? color : Converted();

        SKColorF Converted() {
            SKImageInfo source = new(1, 1, SKColorType.RgbaF32, SKAlphaType.Unpremul, SkiaColors.Srgb);
            using SKData buffer = SKData.Create(2 * source.RowBytes);
            Span<SKColorF> pixels = MemoryMarshal.Cast<byte, SKColorF>(buffer.Span);
            pixels[0] = color;
            using SKPixmap pixel = new(source, buffer.Data, source.RowBytes);
            return pixel.ReadPixels(source.WithColorSpace(Destination), buffer.Data + source.RowBytes, source.RowBytes) ? pixels[1] : color;
        }
    }
}
