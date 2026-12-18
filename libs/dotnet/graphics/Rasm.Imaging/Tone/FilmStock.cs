using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FilmCharacteristic(Vector2 LogRange, Vector2 Toe, Vector2 Shoulder) {
    public static FilmCharacteristic Default { get; } = new(new(-10f, 22f), new(0.44f, 0.28f), new(0.591f, 0.779f));

    public Fin<FilmDensity> Developed(float density)
        => from latitude in Fault.Unless(
               LogRange.Y > LogRange.X && float.IsNormal(LogRange.Y - LogRange.X) && float.IsNormal(float.Exp2(LogRange.X)),
               ImagingReason.Degenerate, LogRange)
           from curve in Fault.Unless(
               Toe.X is >= 0f && Toe.X < Shoulder.X && Shoulder.X < 1f
               && Toe.Y is >= 0f && Toe.Y < Shoulder.Y && Shoulder.Y < 1f && (Toe.X > 0f || Toe.Y is 0f)
               && density is >= 0f and < float.PositiveInfinity,
               ImagingReason.Range, (Toe, Shoulder, density))
           let slope = (Shoulder.Y - Toe.Y) / (Shoulder.X - Toe.X)
           let toePower = Toe.Y > 0f ? slope * Toe.X / Toe.Y : 1f
           let shoulderPower = slope * (1f - Shoulder.X) / (1f - Shoulder.Y)
           from fit in Fault.Unless(TensorPrimitives.IsFiniteAll([slope, toePower, shoulderPower]), ImagingReason.Degenerate, (Toe, Shoulder))
           select new FilmDensity(float.Exp2(LogRange.X), LogRange.X, 1f / (LogRange.Y - LogRange.X), Toe, Shoulder, toePower, shoulderPower, slope, density);
}

public sealed record FilmDensity(
    float Fog, float LogFloor, float InverseLatitude, Vector2 Toe, Vector2 Shoulder, float ToePower, float ShoulderPower, float Slope, float Density) {
    public float Transmission(float light) {
        float exposure = float.Clamp((float.Log2(float.Max(light, 0f) + Fog) - LogFloor) * InverseLatitude, 0f, 1f);
        float response = exposure < Toe.X ? Toe.Y * float.Pow(exposure / Toe.X, ToePower)
            : exposure < Shoulder.X ? float.FusedMultiplyAdd(Slope, exposure - Toe.X, Toe.Y)
            : 1f - (1f - Shoulder.Y) * float.Pow((1f - exposure) / (1f - Shoulder.X), ShoulderPower);
        return float.Exp2(-Density * response);
    }

    public Vector3 Transmission(Vector3 light) => new(Transmission(light.X), Transmission(light.Y), Transmission(light.Z));
}

public sealed record FilmStock(
    float PreExposure, Vector3 PreFilter, Vector3 Scale, Vector3 Rotation, Vector3 Multiplier, Vector2 LogRange, Vector2 Toe, Vector2 Shoulder,
    float NegativeExposure, float NegativeDensity, Vector3 Backlight, float PrintExposure, float PrintDensity, Option<float> BlackPoint,
    Vector3 PostFilter, Vector3 Weights, float MidtoneSaturation, Vector2 MidtoneWindow) {
    private static readonly ConditionalWeakTable<FilmStock, Fin<ViewTransform>> s_developments = [];

    public static FilmStock Default { get; } = new(
        4.3f, Vector3.One, new(1.05f, 1.12f, 1.045f), Vector3.DegreesToRadians(new(0.5f, 2f, 0.1f)), Vector3.One,
        FilmCharacteristic.Default.LogRange, FilmCharacteristic.Default.Toe, FilmCharacteristic.Default.Shoulder,
        6f, 5f, Vector3.One, 6f, 27.5f, None, Vector3.One, new(0.3f, 0.5f, 0.2f), 1.02f, new(0.5f, 0.45f));
    public static FilmStock Nostalgia { get; } = Default with {
        PreExposure = 5.563035f,
        Multiplier = new(1.1f, 1f, 1.2f),
        LogRange = new(-10f, 23f),
        NegativeExposure = 5.8f,
        Backlight = new(0.99f, 1.1f, 1.035989f),
        PrintDensity = 40f,
        BlackPoint = -5f,
        MidtoneSaturation = 1.1f,
    };
    public static FilmStock Silver { get; } = Default with {
        PreExposure = 3.9f,
        PreFilter = new(0.95f, 0.975f, 1f),
        Multiplier = new(1f, 1f, 1.06f),
        NegativeExposure = 4.7f,
        NegativeDensity = 7f,
        Backlight = new(0.9992f, 0.99f, 1f),
        PrintExposure = 4.7f,
        PrintDensity = 30f,
        BlackPoint = 0.5f,
        PostFilter = new(1f, 1f, 0.96f),
        MidtoneSaturation = 1f,
    };

    [Description("Exposure latitude and curve of the print paper. Omit to use those of the negative")]
    public Option<FilmCharacteristic> PrintCharacteristic { get; init; }

    public Fin<ViewTransform> Developed()
        => s_developments.GetOrAdd(this, static stock =>
            from valid in Fault.Unless(TensorPrimitives.IsFiniteAll([
                    stock.PreExposure, stock.NegativeExposure, stock.PrintExposure, stock.MidtoneSaturation, stock.MidtoneWindow.X, stock.BlackPoint.IfNone(0f),
                    stock.PreFilter.X, stock.PreFilter.Y, stock.PreFilter.Z, stock.Rotation.X, stock.Rotation.Y, stock.Rotation.Z,
                    stock.Multiplier.X, stock.Multiplier.Y, stock.Multiplier.Z, stock.Backlight.X, stock.Backlight.Y, stock.Backlight.Z,
                    stock.PostFilter.X, stock.PostFilter.Y, stock.PostFilter.Z,
                ]) && stock.MidtoneSaturation >= 0f && stock.MidtoneWindow.Y is >= 0f and < float.PositiveInfinity
                && Vector3.GreaterThanAll(stock.Scale, Vector3.Zero) && Finite(Vector3.One / stock.Scale) && Finite(stock.Scale)
                && Vector3.GreaterThanOrEqualAll(stock.Weights, Vector3.Zero) && float.IsNormal(Vector3.Sum(stock.Weights)),
                ImagingReason.Range, stock)
            let negativeCurve = new FilmCharacteristic(stock.LogRange, stock.Toe, stock.Shoulder)
            from negative in negativeCurve.Developed(stock.NegativeDensity)
            from print in stock.PrintCharacteristic.IfNone(negativeCurve).Developed(stock.PrintDensity)
            let extension = Matrix4x4.Transpose(Gamut.Columns(stock.Primary))
            from back in ColorTransform.Affine.Inverted(extension).MapFail(_ => Fault.Of(ImagingReason.Degenerate, extension))
            let exposed = Matrix4x4.CreateScale(stock.PreFilter) * extension * Matrix4x4.CreateScale(float.Exp2(stock.PreExposure + stock.NegativeExposure))
            let returned = back * Matrix4x4.CreateScale(stock.PostFilter)
            let lamp = Vector3.Transform(stock.Backlight, extension) * float.Exp2(stock.PrintExposure)
            let scale = Vector3.One / print.Transmission(lamp * float.Exp2(-stock.NegativeDensity))
            let weights = stock.Weights / Vector3.Sum(stock.Weights)
            let black = float.Min(stock.BlackPoint.Map(static point => point / 1000f).IfNone(() => Vector3.Dot(print.Transmission(lamp) * scale, weights)), 0.999f)
            from calibrated in Fault.Unless(Finite(exposed) && Finite(returned) && Finite(lamp) && Vector3.GreaterThanAll(lamp, Vector3.Zero)
                && Finite(scale) && float.IsFinite(black), ImagingReason.Range, stock)
            let linear = new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear())
            let film = new ColorTransform.Film(negative, print, exposed, returned, lamp, scale, weights, black, stock.MidtoneSaturation, stock.MidtoneWindow)
            select new ViewTransform(linear, [film], Some(linear)));

    private Vector3 Primary(Vector3 primary) {
        double hue = new Unicolour(ColourSpace.Rgb, primary.X, primary.Y, primary.Z).Hsb.H + double.RadiansToDegrees(Vector3.Dot(primary, Rotation));
        (double red, double green, double blue) = new Unicolour(ColourSpace.Hsb, hue, 1d / Vector3.Dot(primary, Scale), 1d).Rgb.Tuple;
        return new Vector3((float)red, (float)green, (float)blue) * (float)(Vector3.Dot(primary, Multiplier) / (red + green + blue));
    }

    private static bool Finite(Matrix4x4 matrix) => TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in matrix)));

    private static bool Finite(Vector3 color) => Vector3.AllWhereAllBitsSet(Vector3.IsFinite(color));
}
