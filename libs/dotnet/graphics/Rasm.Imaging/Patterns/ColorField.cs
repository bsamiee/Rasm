using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorPoint(UnitPoint Position, Unicolour Color) {
    public Vector2 Drift { get; init; }

    internal Vector4 At(double seconds) => new(Reflect(Position.Vector.X + Drift.X * seconds), Reflect(Position.Vector.Y + Drift.Y * seconds), 0f, 0f);

    private static float Reflect(double phase) => (float)double.Abs(double.Ieee754Remainder(phase, 2d));
}

public sealed record ColorField(Seq<ColorPoint> Points,
    [property: Description("Strength of the Gaussian falloff per squared short side")][property: Usual(0d, 20d)] float Falloff = 5f,
    [property: Description("Dither amplitude in 8-bit code steps")] float Grain = 0.8f,
    int Seed = 0) : IEffect<ColorField> {
    public static ColorField Default { get; } = new([
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.2f), Fraction.Clamped(0.2f)), new Unicolour(ColourSpace.Rgb, 0.96d, 0.62d, 0.34d, 0.32d)),
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.8f), Fraction.Clamped(0.75f)), new Unicolour(ColourSpace.Rgb, 0.36d, 0.55d, 0.8d, 0.2d)),
    ]);

    public static ColorField AmbientWash { get; } = Default with {
        Points = Default.Points.Map(static (point, index) => point with { Drift = new Vector2(0.04f, -0.025f) * (index is 0 ? 1f : -1f) }),
    };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Points.Exists(static point => point.Drift != Vector2.Zero) ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from values in Fault.Unless(!Points.IsEmpty && Falloff >= 0f && float.IsFinite(Falloff) && float.IsFinite(Grain) && Grain >= 0f
                && Points.ForAll(static point => float.IsFinite(point.Drift.X) && float.IsFinite(point.Drift.Y)), ImagingReason.Range, (Points.Count, Falloff, Grain))
           let time = Clock.At(context).Held.TotalSeconds
           let hue = Points.OrderByDescending(static point => point.Color.Oklch.C * point.Color.Alpha.A).First().Color.Oklch.H is var lead && double.IsFinite(lead) ? lead : 0d
           from points in Picture.Table([.. Points.Bind(point => {
               Oklch color = point.Color.Oklch;
               double angle = double.IsFinite(color.H) ? color.H : hue;
               float turn = (float)double.DegreesToRadians(double.Ieee754Remainder(angle - hue, 360d));
               return Seq(point.At(time), new Vector4((float)color.L, (float)color.C, turn, (float)point.Color.Alpha.A));
           })])
           let encoding = new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()).To(context.Encoding)
           select Some(context.Layer(
               new ProceduralField.ColorFieldLayer(points, Falloff, Grain, (float)double.DegreesToRadians(hue), context.Seeded(Seed)),
               layer => new Picture.Point(layer, encoding)));
}
