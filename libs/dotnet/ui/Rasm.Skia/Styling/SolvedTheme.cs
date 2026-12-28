using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using MathNet.Numerics.RootFinding;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SolvedTheme {
    private static readonly Seq<Cvd> s_cvds = [.. Enum.GetValues<Cvd>()];
    private static readonly ConditionalWeakTable<SolvedTheme, Lazy<Seq<Unicolour>>> s_series = [];
    private static readonly ConditionalWeakTable<SolvedTheme, FastConcurrentLru<(Tier Tier, Option<LuminanceRange> Beneath), PaneColors>> s_panes = [];

    public Theme Theme { get; }
    public HostAppearance Host { get; }
    public float Control { get; }
    public float Stem { get; }
    public bool Dark => Theme.ColorScheme.Dark;
    public MotionLevel Motion { get; }
    public Timing Timing { get; }
    internal StyleSheet Sheet { get; }

    private (double Strong, double Soft, double Mark) Floors { get; }
    private (Unicolour Ground, HashMap<Ink, Unicolour> Inks) Surface { get; }
    private HashMap<(Tier Tier, bool Light), (Unicolour Ground, HashMap<Ink, Unicolour> Inks)> Surfaces { get; }
    private HashMap<TypeRole, SolvedType> Types { get; }

    internal SolvedTheme(Theme theme, HostAppearance host, (double Strong, double Soft, double Mark) floors, HashMap<TypeRole, SolvedType> types, float stem) {
        (Theme, Host, Floors, Types, Stem) = (theme, host, floors, types, stem);
        Surface = SurfaceOver(theme.ColorScheme.Ground, theme.ColorScheme.Ink);
        Surfaces = toHashMap(toSeq(Tier.Items).Bind(tier => {
            TierStyle style = Tiered(tier);
            return style.Surface.ToSeq().Map(color => ((Tier: tier, Light: false), SurfaceOver(color, theme.ColorScheme.Ink)))
                + style.LightSurface.ToSeq().Map(color => ((Tier: tier, Light: true), SurfaceOver(color, theme.ColorScheme.Ink)));
        }));
        Control = theme.Metrics.Control;
        Motion = theme.Motion.Lower(host.Choices.Contains(DisplayChoice.LessMotion) ? MotionLevel.Less : MotionLevel.Full);
        Timing = theme.Timing.At(Motion);
        Sheet = StyleSheet.For(theme.Icons)
            .Combine(new StyleSheet(toHashMap(toSeq(Tier.Items).Map(held => (held.Role, new ViewStyle { Lengths = [(LengthProperty.Inset, Tiered(held).Inset)] })))))
            .Combine(theme.Rules);

        (Unicolour, HashMap<Ink, Unicolour>) SurfaceOver(Unicolour color, Unicolour ink) {
            Unicolour mapped = color.ConvertToConfiguration(theme.ColorScheme.Gamut).MapToRgbGamut().WithAlpha(1d);
            double luminance = mapped.RelativeLuminance;
            return (mapped, theme.InksOver(ink, mapped, LuminanceRange.At(luminance), floors));
        }
    }

    public bool Equals([NotNullWhen(true)] SolvedTheme? other)
        => ReferenceEquals(this, other) || (other is not null && Stem.CompareTo(other.Stem) is 0 && Theme == other.Theme && Host == other.Host);

    public override int GetHashCode() => HashCode.Combine(Theme, Host, Stem);

    // --- [TOKENS]

    public float Points(StyleLength length)
        => Control * length.Controls + Control * (float)Theme.Metrics.Icon * length.Icons + Stem * length.Stems + length.Points
            + length.Gaps.AsIterable().Fold(0f, (sum, part) => sum + Theme.Metrics.Points(part.Key) * part.Value);

    public SolvedType Typed(TypeRole role) => Types[role];

    public TierStyle Tiered(Tier tier)
        => Theme.Tiers.Find(tier).IfNone(() => TierStyle.Standard[tier]) switch {
            var style when Host.Choices.Contains(DisplayChoice.LessTransparency) => style with { Backdrop = new Backdrop.Solid() },
            var style => style,
        };

    public Seq<Shadow> Shadows(Tier tier) => Theme.Elevation.Shadows(Tiered(tier).Elevation, Control);

    public Seq<Unicolour> Series(int count)
        => count <= 0 ? [] : Categories switch {
            { IsEmpty: true } => [],
            var palette when count <= palette.Count => palette.Take(count),
            var palette => toSeq(palette.AsEnumerable().Repeat().Take(count)).Strict(),
        };

    public Seq<Unicolour> Categories => s_series.GetValue(this, static held => new(held.Ordered)).Value;

    private Seq<Unicolour> Ordered() {
        ColorScheme scheme = Theme.ColorScheme;
        Unicolour ground = Surface.Ground;
        double luminance = ground.RelativeLuminance;
        Seq<(Unicolour Color, int Order, Seq<Unicolour> Views, double Distance)> candidates = scheme.Categorical
            .Filter(static color => double.IsFinite(color.RelativeLuminance)).Map((color, order) => {
                Unicolour shade = PaneColors.Adjusted(color, LuminanceRange.At(luminance), Floors.Mark, scheme.Gamut).Shade;
                Unicolour visible = shade.Blend(ground, BlendMode.Normal);
                return (Color: shade, Order: order, Views: visible.Cons(s_cvds.Map(cvd => visible.Simulate(cvd))).Strict(), Distance: double.PositiveInfinity);
            }).Strict();
        return candidates.Head.Map(first => toSeq(SuperEnumerable.Generate((Selected: first, Left: candidates.Tail), static picked => {
            Seq<(Unicolour Color, int Order, Seq<Unicolour> Views, double Distance)> ranked = picked.Left.Map(candidate => (candidate.Color, candidate.Order, candidate.Views, Distance: double.Min(candidate.Distance,
                picked.Selected.Views.Zip(candidate.Views).Min(static pair => pair.First.Difference(pair.Second, DeltaE.Ok))))).Strict();
            (Unicolour Color, int Order, Seq<Unicolour> Views, double Distance) next =
                ranked.AsEnumerable().MaxBy(static candidate => (candidate.Distance, -candidate.Order));
            return (Selected: next, Left: ranked.Filter(held => held.Order != next.Order));
        }).Take(candidates.Count).Select(static step => step.Selected.Color)).Strict()).IfNone([]);
    }

    // --- [PANES]

    public PaneColors Over(Tier tier, Option<LuminanceRange> beneath)
        => s_panes.GetValue(this, static _ => new(capacity: 64)).GetOrAdd((tier, beneath), static (key, theme) => theme.Colored(key.Tier, key.Beneath), this);

    private PaneColors Colored(Tier tier, Option<LuminanceRange> beneath) {
        TierStyle style = Tiered(tier);
        bool panel = tier == Tier.Panel;
        bool light = !panel && !Dark && style.LightSurface.IsSome && beneath.Exists(range => range.Darkest >= style.LightThreshold);
        Configuration gamut = Theme.ColorScheme.Gamut;
        (Unicolour ground, HashMap<Ink, Unicolour> inks) = Surfaces.Find((tier, light)).IfNone(Surface);
        double surface = ground.RelativeLuminance;
        LuminanceRange shown = beneath.IfNone(LuminanceRange.At(surface));
        double most = (float)style.Most;
        double least = light ? double.Clamp((float)style.LightOpacity.IfNone(style.Least), (float)style.Least, most) : (float)style.Least;
        double ink = inks[Ink.Strong].RelativeLuminance;
        double opacity = (panel, style.Backdrop, beneath.IsSome) switch {
            (_, Backdrop.Solid, _) or (true, Backdrop.Blur or Backdrop.Glass, _) => 1d,
            (false, Backdrop.Blur or Backdrop.Glass, false) => most,
            (false, Backdrop.Blur or Backdrop.Glass, true) => PaneColors.Passing(Margin, least, most).IfNone(most),
        };
        LuminanceRange grounds = shown.Toward(surface, opacity);
        HashMap<Ink, Unicolour> reached = grounds == LuminanceRange.At(surface) ? inks : Theme.InksOver(Theme.ColorScheme.Ink, ground, grounds, Floors);
        double accentFloor = style.AccentFloor.IfNone(Floors.Soft);
        double reference = style.MarkSurface.Map(color => color.ConvertToConfiguration(gamut).MapToRgbGamut())
            .IfNone(() => surface < reached[Ink.Strong].RelativeLuminance ? ground : reached[Ink.Strong]).RelativeLuminance;
        return new PaneColors(ground, Fraction.Clamped((float)opacity), reached,
            PaneColors.Adjusted(Theme.ColorScheme.Accent, grounds, accentFloor, gamut).Shade,
            PaneColors.Adjusted(Theme.ColorScheme.Accent, LuminanceRange.At(reference), style.MarkFloor.IfNone(Floors.Strong), gamut).Shade,
            Theme.FillsOver(reached[Ink.Strong], ground, grounds, Floors.Soft), gamut, grounds, Floors, accentFloor);

        double Margin(double alpha) => shown.Toward(surface, alpha).Contrast(ink) - Floors.Soft;
    }
}

public sealed record SolvedType(TextFace Face, float Size, Ink Ink, float Tracking, TextCase Case) {
    internal Fin<float> Stem(Shaping shaping)
        => Face.Family.ToFin(Fault.Of(SkiaReason.Missing, Face)).Bind(family => {
            TextStyle style = Typesetting.Face(shaping, Face, Size, Tracking);
            using SKFont font = new(shaping.Instance(shaping.Typeface(style), style), style.FontSize);
            using SKPath? outline = font.GetGlyph('l') is > 0 and var stem ? font.GetGlyphPath(stem) : null;
            return (Optional(outline).Map(static path => path.TightBounds.Width).Filter(Positive)
                    || Optional(font.Metrics.UnderlineThickness).Filter(Positive))
                .ToFin(Fault.Of(SkiaReason.Missing, family));

            static bool Positive(float width) => width is > 0f and < float.PositiveInfinity;
        });
}

public sealed record PaneColors {
    private const double Accuracy = 1e-6;
    private const int Iterations = 100;
    private const double FallbackChroma = 0.14d;

    private static readonly ConditionalWeakTable<PaneColors, FastConcurrentLru<Unicolour, PaneColors>> s_filled = [];

    private readonly int _hash;

    private LuminanceRange Grounds { get; }
    private (double Strong, double Soft, double Mark) Floors { get; }
    private double AccentFloor { get; }
    public Unicolour Ground { get; }
    public Fraction Opacity { get; }
    private HashMap<Ink, Unicolour> Inks { get; }
    public Unicolour Accent { get; }
    public Unicolour Mark { get; }
    private (double Resting, double Hover, double Press) Fills { get; }
    private Configuration Gamut { get; }

    internal PaneColors(Unicolour ground, Fraction opacity, HashMap<Ink, Unicolour> inks, Unicolour accent, Unicolour mark,
        (double Resting, double Hover, double Press) fills, Configuration gamut, LuminanceRange grounds,
        (double Strong, double Soft, double Mark) floors, double accentFloor) {
        (Ground, Opacity, Inks, Accent, Mark, Fills, Gamut, Grounds, Floors, AccentFloor) = (ground, opacity, inks, accent, mark, fills, gamut, grounds, floors, accentFloor);
        _hash = HashCode.Combine(ground, opacity, accent, mark, grounds, accentFloor, gamut);
    }

    internal bool Dark => Inks[Ink.Strong].RelativeLuminance > (Grounds.Darkest + Grounds.Lightest) / 2d;

    public bool Equals([NotNullWhen(true)] PaneColors? other)
        => ReferenceEquals(this, other) || (other is not null && _hash == other._hash && Opacity == other.Opacity
            && AccentFloor.CompareTo(other.AccentFloor) is 0 && Grounds == other.Grounds && Floors == other.Floors && Gamut == other.Gamut
            && Ground.Equals(other.Ground) && Accent.Equals(other.Accent) && Mark.Equals(other.Mark) && Inks == other.Inks && Fills == other.Fills);

    public override int GetHashCode() => _hash;

    public Unicolour Inked(Ink ink) => Inks[ink];

    public Unicolour Hued(Angle hue)
        => Adjusted(new Unicolour(Gamut, ColourSpace.Oklch, Accent.Oklch.L,
            Accent.Oklch.C is >= 1e-3d and < double.PositiveInfinity ? Accent.Oklch.C : FallbackChroma,
            hue.Degrees), Grounds, AccentFloor, Gamut).Shade;

    public Unicolour Fill(StyleState tone)
        => Inks[Ink.Strong].WithAlpha(tone == StyleState.Hovered ? Fills.Hover : tone == StyleState.Pressed || tone == StyleState.Dragged ? Fills.Press
            : tone == StyleState.Disabled ? 0d : Fills.Resting);

    public PaneColors On(Unicolour fill)
        => s_filled.GetValue(this, static _ => new(capacity: 16)).GetOrAdd(fill, static (added, under) => {
            Unicolour pigment = added.ConvertToConfiguration(under.Gamut).MapToRgbGamut();
            return LuminanceRange.Covering(Seq(Covered(under.Grounds.Darkest), Covered(under.Grounds.Lightest)))
                .Filter(grounds => grounds != under.Grounds).Map(Raised).IfNone(under);

            double Covered(double beneath) => pigment.Blend(new Unicolour(under.Gamut, ColourSpace.RgbLinear, beneath, beneath, beneath), BlendMode.Normal).RelativeLuminance;

            PaneColors Raised(LuminanceRange grounds) {
                Unicolour strong = Reaching(under.Inks[Ink.Strong], under.Floors.Strong);
                return new(under.Ground, under.Opacity, [(Ink.Strong, strong), (Ink.Soft, Reaching(under.Inks[Ink.Soft], under.Floors.Soft)),
                        (Ink.Mark, Reaching(under.Inks[Ink.Mark], under.Floors.Mark)), (Ink.Faint, strong.WithAlpha(under.Inks[Ink.Faint].Alpha.A))],
                    Reaching(under.Accent, under.AccentFloor), under.Mark, under.Fills, under.Gamut, grounds, under.Floors, under.AccentFloor);

                Unicolour Reaching(Unicolour color, double floor) => Adjusted(color, grounds, floor, under.Gamut).Shade;
            }
        }, this);

    public double Contrast(Unicolour foreground) {
        Unicolour mapped = foreground.ConvertToConfiguration(Gamut).MapToRgbGamut();
        return Grounds.Contrast(mapped.RelativeLuminance, mapped.Alpha.Clipped.A);
    }

    public (Unicolour Shade, double Reached) AtContrast(Unicolour color, double ratio) => Adjusted(color, Grounds, ratio, Gamut);

    internal static (Unicolour Shade, double Reached) Adjusted(Unicolour color, LuminanceRange grounds, double ratio, Configuration gamut) {
        Unicolour held = color.ConvertToConfiguration(gamut).MapToRgbGamut();
        double alpha = held.Alpha.Clipped.A;
        double reached = grounds.Contrast(held.RelativeLuminance, alpha);
        return double.IsFinite(reached) && reached < ratio && alpha > 0d ? Shifted() : (held, reached);

        (Unicolour, double) Shifted() {
            double black = grounds.Contrast(0d, alpha);
            double white = grounds.Contrast(1d, alpha);
            Unicolour shade = (black >= ratio, white >= ratio) switch {
                (true, false) => Toward(0d),
                (false, true) => Toward(1d),
                (true, true) => Nearer(Toward(0d), Toward(1d)),
                (false, false) => black.CompareTo(white) switch {
                    > 0 => Neutral(0d),
                    < 0 => Neutral(1d),
                    _ => Nearer(Neutral(0d), Neutral(1d)),
                },
            };
            return (shade, grounds.Contrast(shade.RelativeLuminance, alpha));
        }

        Unicolour Toward(double end)
            => Passing(lightness => grounds.Contrast(Lit(lightness).RelativeLuminance, alpha) - ratio, held.Oklch.L, end)
                .Map(Lit).IfNone(() => Neutral(end));

        Unicolour Lit(double lightness) => lightness is 0d or 1d ? Neutral(lightness)
            : new Unicolour(gamut, ColourSpace.Oklch, lightness, held.Oklch.C, held.Oklch.H, held.Alpha.A).MapToRgbGamut();

        Unicolour Neutral(double tone) => new(gamut, ColourSpace.Rgb, tone, tone, tone, held.Alpha.A);
        Unicolour Nearer(Unicolour dark, Unicolour light) => held.Difference(dark, DeltaE.Ok) <= held.Difference(light, DeltaE.Ok) ? dark : light;
    }

    internal static Option<double> Passing(Func<double, double> margin, double failing, double passing)
        => (margin(failing), margin(passing)) switch {
            ( >= 0d, _) => Some(failing),
            ( < 0d, >= 0d) => Some(Brent.TryFindRoot(margin, double.Min(failing, passing), double.Max(failing, passing), Accuracy, Iterations, out double root)
                && double.Clamp(root + double.CopySign(Accuracy, passing - failing), double.Min(failing, passing), double.Max(failing, passing)) is var near
                && margin(near) >= 0d ? near : passing),
            _ => None,
        };
}
