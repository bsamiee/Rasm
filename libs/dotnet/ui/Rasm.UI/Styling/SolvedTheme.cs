using MathNet.Numerics.RootFinding;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Motion;
using Rasm.UI.Typography;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolvedTheme {

    // --- [SERIES]

    private static readonly Seq<Unicolour> s_categorical = Seq("#0072B2", "#E69F00", "#009E73", "#CC79A7", "#56B4E9", "#D55E00", "#F0E442").Map(static hex => new Unicolour(hex)).Strict();

    // --- [SOLVED]

    internal SolvedTheme(Theme theme, HostAppearance host, (double Strong, double Soft, double Mark) floors, Unicolour ground, HashMap<Ink, Unicolour> inks, Unicolour accent,
        (double Rest, double Hover, double Press) fills, HashMap<TypeRole, SolvedType> types, float stem) {
        (Theme, Host, Floors, Ground, Inks, Accent, Fills, Types, Stem) = (theme, host, floors, ground, inks, accent, fills, types, stem);
        Control = theme.Metrics.Control;
        Dark = theme.Palette.Ground.Oklch.L < theme.Palette.Ink.Oklch.L;
        Motion = host.Choices.Contains(DisplayChoice.LessMotion) && theme.Motion == MotionLevel.Full ? MotionLevel.Less : theme.Motion;
        Timing = theme.Timing.At(Motion);
        Ordered = Arranged(s_categorical.Map(colour => new Unicolour(theme.Palette.Gamut, ColourSpace.Oklch, accent.Oklch.L, accent.Oklch.C, colour.Oklch.H).MapToRgbGamut()).Strict());
    }

    public Theme Theme { get; }
    public HostAppearance Host { get; }
    public float Control { get; }
    public float Stem { get; }
    public bool Dark { get; }
    public MotionLevel Motion { get; }
    public Timing Timing { get; }

    private (double Strong, double Soft, double Mark) Floors { get; }
    private Unicolour Ground { get; }
    private HashMap<Ink, Unicolour> Inks { get; }
    private Unicolour Accent { get; }
    private (double Rest, double Hover, double Press) Fills { get; }
    private HashMap<TypeRole, SolvedType> Types { get; }
    private Seq<Unicolour> Ordered { get; }

    // --- [VALUES]

    public float this[Gap gap] => Theme.Metrics[gap];

    public float this[Length length]
        => length switch {
            Length.Gaps { Measure: var measure } => this[measure.Gap] * measure.Times,
            Length.Controls { Times: var times } => Control * times,
            Length.Stems { Times: var times } => Stem * times,
            Length.Points { Value: var value } => value,
        };

    public SolvedType this[TypeRole role] => Types[role];

    public TierStyle this[Tier tier]
        => Theme.Tiers.Find(tier).IfNone(() => TierStyle.Standard[tier]) switch {
            var style when Host.Choices.Contains(DisplayChoice.LessTransparency) => style with { Backdrop = new Backdrop.Solid() },
            var style => style,
        };

    public Seq<Unicolour> Series(int count) => toSeq(Ordered.AsEnumerable().Repeat().Take(count)).Strict();

    // --- [PANES]

    public PaneColors Over(Tier tier, Option<(Unicolour Darkest, Unicolour Lightest)> beneath) {
        TierStyle style = this[tier];
        Unicolour ground = tier == Tier.Panel ? Host.Palette.Ground.ConvertToConfiguration(Theme.Palette.Gamut).MapToRgbGamut() : Ground;
        double opacity = (Panel: tier == Tier.Panel, style.Backdrop, beneath) switch {
            (true, _, _) or (_, Backdrop.Solid, _) or (_, _, { IsSome: false }) => 1d,
            (false, Backdrop.Blur or Backdrop.Glass, { IsSome: true }) => double.Max((float)style.Least, Least(ground, beneath)),
        };
        Seq<Unicolour> grounds = Composited(ground, opacity, beneath);
        return new PaneColors(
            ground,
            Fraction.Clamped((float)opacity),
            Inks.Map((ink, shade) => ink == Ink.Faint ? shade : PaneColors.Raised(shade, grounds, opacity switch {
                < 1d => Floors.Soft,
                _ => ink.Map(strong: Floors.Strong, soft: Floors.Soft, mark: Floors.Mark, faint: 1d),
            }, Theme.Palette.Gamut).Shade),
            PaneColors.Raised(Accent, grounds, Floors.Mark, Theme.Palette.Gamut).Shade,
            Fills,
            Theme.Palette.Gamut);
    }

    private double Least(Unicolour ground, Option<(Unicolour Darkest, Unicolour Lightest)> beneath)
        => (Kept(ground, 0d, beneath), Kept(ground, 1d, beneath)) switch {
            ( >= 0d, _) => 0d,
            (_, < 0d) => 1d,
            _ => Brent.TryFindRoot(alpha => Kept(ground, alpha, beneath), 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double opacity) ? opacity : 1d,
        };

    private double Kept(Unicolour ground, double opacity, Option<(Unicolour Darkest, Unicolour Lightest)> beneath)
        => Enumerable.Min(Composited(ground, opacity, beneath), under => Inks[Ink.Strong].Contrast(under)) - Floors.Soft;

    private Seq<Unicolour> Composited(Unicolour ground, double opacity, Option<(Unicolour Darkest, Unicolour Lightest)> beneath)
        => beneath.Match(
            Some: under => Seq(under.Darkest, under.Lightest).Map(region => new Unicolour(Theme.Palette.Gamut, ColourSpace.Rgb, ground.Rgb.Tuple, opacity).Over(region)),
            None: () => Seq(ground));

    private static Seq<Unicolour> Arranged(Seq<Unicolour> hues)
        => SuperEnumerable.Generate((Chosen: hues.Take(1), Left: hues.Skip(1)), static step => (
                from last in step.Chosen.Last
                from next in toSeq(step.Left.OrderByDescending(candidate => Apart(last, candidate))).Head
                select (Chosen: step.Chosen.Add(next), Left: step.Left.Filter(held => !ReferenceEquals(held, next)))).IfNone(step))
            .First(static step => step.Left.IsEmpty).Chosen;

    private static double Apart(Unicolour from, Unicolour to)
        => from.Difference(to, DeltaE.Ok) + Enum.GetValues<Cvd>().Sum(cvd => from.Simulate(cvd, 1d).Difference(to.Simulate(cvd, 1d), DeltaE.Ok));
}

public sealed record SolvedType(TextFace Face, float Size, Ink Ink, float Tracking, TextCase Case, bool Tabular);

public sealed record PaneColors {

    // --- [SEARCH]

    internal const double Accuracy = 1e-6;
    internal const int Iterations = 100;

    // --- [SOLVED]

    internal PaneColors(Unicolour ground, Fraction opacity, HashMap<Ink, Unicolour> inks, Unicolour accent, (double Rest, double Hover, double Press) fills, Configuration gamut)
        => (Ground, Opacity, Inks, Accent, Fills, Gamut) = (ground, opacity, inks, accent, fills, gamut);

    public Unicolour Ground { get; }
    public Fraction Opacity { get; }

    private HashMap<Ink, Unicolour> Inks { get; }
    private Unicolour Accent { get; }
    private (double Rest, double Hover, double Press) Fills { get; }
    private Configuration Gamut { get; }

    // --- [COLORS]

    public Unicolour this[Ink ink] => Inks[ink];

    public Unicolour this[Hue hue] => new Unicolour(Gamut, ColourSpace.Oklch, Accent.Oklch.L, Accent.Oklch.C, hue.Degrees).MapToRgbGamut();

    public Unicolour Fill(StyleState tone)
        => new(Gamut, ColourSpace.Rgb, Inks[Ink.Strong].Rgb.Tuple, Seq((Tone: StyleState.Hovered, Opacity: Fills.Hover), (Tone: StyleState.Pressed, Opacity: Fills.Press), (Tone: StyleState.Dragged, Opacity: Fills.Press), (Tone: StyleState.Disabled, Opacity: 0d))
            .Find(row => row.Tone == tone).Map(static row => row.Opacity).IfNone(Fills.Rest));

    public Unicolour On(Unicolour fill)
        => (Inks[Ink.Strong].Contrast(fill) - Ground.Contrast(fill)) switch {
            >= 0d => Inks[Ink.Strong],
            _ => Ground,
        };

    internal static (Unicolour Shade, double Reached) Raised(Unicolour color, Seq<Unicolour> grounds, double ratio, Configuration gamut) {
        Unicolour held = color.ConvertToConfiguration(gamut).MapToRgbGamut();
        Func<Unicolour, double> reached = shade => Enumerable.Min(grounds, ground => shade.Contrast(ground));
        Func<double, Unicolour> lit = lightness => new Unicolour(gamut, ColourSpace.Oklch, lightness, held.Oklch.C, held.Oklch.H, held.Alpha.A).MapToRgbGamut();
        Seq<(double From, double To)> spans = (held.Oklch.L - Enumerable.Average(grounds, static ground => ground.Oklch.L)) switch {
            >= 0d => [(held.Oklch.L, 1d), (held.Oklch.L, 0d)],
            _ => [(held.Oklch.L, 0d), (held.Oklch.L, 1d)],
        };
        Unicolour shade = (reached(held) - ratio) switch {
            >= 0d => held,
            _ => spans.Find(span => reached(lit(span.To)) - ratio - Accuracy >= 0d)
                .Bind(span => Brent.TryFindRoot(lightness => reached(lit(lightness)) - ratio - Accuracy, span.From, span.To, Accuracy, Iterations, out double root) ? Some(lit(root)) : None)
                .IfNone(() => spans.Map(span => lit(span.To)).OrderByDescending(reached).First()),
        };
        return (shade, reached(shade));
    }
}
