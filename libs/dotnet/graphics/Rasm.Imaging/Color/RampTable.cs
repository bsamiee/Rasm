using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class RampTable {
    private RampTable(float offset, ImmutableArray<Vector4> samples) => (Offset, Samples) = (offset, samples);

    [Description("Share of a cell before the first sample: 0 for samples on both ends of the ramp, a half for one in the middle of each cell, as a mean over cells takes")]
    public float Offset { get; }
    public ImmutableArray<Vector4> Samples { get; }

    public static Fin<RampTable> From(ImmutableArray<Vector4> samples, float offset = 0f)
        => Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.NoSamples, samples.AsSpan().Length).Map(_ => new RampTable(offset, samples));

    public static Fin<RampTable> Of(ColorRamp ramp, Gamut gamut, float offset = 0f, int count = 257)
        => from positions in Positions(offset, count)
           from _ in Fault.Unless(!ramp.Stops.IsEmpty, ImagingReason.NoSamples, ramp)
           from colors in positions.Traverse(position => ramp.At(Fraction.Clamped(position))).As().ToFin(Fault.Of(ImagingReason.Unsupported, ramp))
           select new RampTable(offset, [.. colors.Map(gamut.Linear)]);

    internal static Fin<Seq<float>> Positions(float offset, int count)
        => from row in PixelExtent.Validated(count, 1)
           let span = row.Width - 1 + 2d * offset
           from _ in Fault.Unless(offset is >= 0f and <= 0.5f && span > 0d, ImagingReason.Range, (offset, count))
           select toSeq(Generate.LinearSpacedMap(row.Width, offset / span, 1d - offset / span, static position => (float)position));
}

public sealed record Blackbody(UnitsNet.Temperature Cool, UnitsNet.Temperature Hot) {
    private static readonly Func<(Blackbody Body, float Warm, float Radiance, Gamut Gamut), Fin<RampTable>> s_glow
        = memo(static ((Blackbody Body, float Warm, float Radiance, Gamut Gamut) key) => key.Body.Heated(key.Warm, key.Radiance, key.Gamut));

    public static Blackbody Default { get; } = new(UnitsNet.Temperature.FromKelvins(800d), UnitsNet.Temperature.FromKelvins(2000d));

    public Fin<RampTable> Glow(Gamut gamut, float warm = 0.5f, float radiance = 0f) => s_glow((this, warm, radiance, gamut));

    private Fin<RampTable> Heated(double warm, double radiance, Gamut gamut) {
        (double low, double high) = (Cool.Kelvins.ToDouble(), Hot.Kelvins.ToDouble());
        double power = double.Log(0.5d) / double.Log(double.Clamp(warm, 1d / 256d, 255d / 256d));
        return from _ in Fault.Unless(low > 0d && high > 0d && double.IsFinite(low) && double.IsFinite(high) && double.IsFinite(warm) && double.IsFinite(radiance),
                   ImagingReason.Range, (Cool, Hot, warm, radiance))
               from positions in RampTable.Positions(0f, 257)
               let samples = positions.Map(position => {
                   double kelvins = 1d / double.Lerp(1d / low, 1d / high, double.Pow(position, power));
                   Vector4 light = gamut.Linear(new Wacton.Unicolour.Temperature(kelvins).Emission(gamut));
                   return light * new Vector4(new Vector3((float)double.Pow(kelvins / high, radiance)), 1f);
               }).Strict()
               from finite in Fault.Unless(samples.ForAll(static value => Vector4.AllWhereAllBitsSet(Vector4.IsFinite(value))), ImagingReason.Range, (Cool, Hot, warm, radiance))
               from table in RampTable.From([.. samples])
               select table;
    }
}
