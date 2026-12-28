namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct LuminanceRange {
    private const double Flare = 0.05d;

    public static LuminanceRange Full { get; } = new(0d, 1d);

    public double Darkest { get; }
    public double Lightest { get; }

    private LuminanceRange(double darkest, double lightest) => (Darkest, Lightest) = (darkest, lightest);

    public static Option<LuminanceRange> Of(double darkest, double lightest)
        => double.IsFinite(darkest) && double.IsFinite(lightest) && darkest <= lightest
            ? Some(new LuminanceRange(double.Clamp(darkest, 0d, 1d), double.Clamp(lightest, 0d, 1d))) : None;

    public static Option<LuminanceRange> Covering(Seq<double> luminances) => Covering(luminances.Choose(static luminance => Of(luminance, luminance)));

    public static Option<LuminanceRange> Covering(Seq<LuminanceRange> ranges)
        => ranges.Head.Map(first => ranges.Tail.Fold(first, static (held, next)
            => new LuminanceRange(double.Min(held.Darkest, next.Darkest), double.Max(held.Lightest, next.Lightest))));

    internal static LuminanceRange At(double luminance) => new(luminance, luminance);

    internal LuminanceRange Toward(double luminance, double share) => new(double.Lerp(Darkest, luminance, share), double.Lerp(Lightest, luminance, share));

    public double Contrast(double luminance, double alpha = 1d) {
        double nearest = double.Clamp(luminance, Darkest, Lightest);
        double composite = double.Lerp(nearest, luminance, alpha);
        return (double.Max(nearest, composite) + Flare) / (double.Min(nearest, composite) + Flare);
    }
}
