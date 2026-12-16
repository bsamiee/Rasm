using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ThemeTests {

    // --- [FIXTURES]

    internal static HostAppearance Appearance(Shaping shaping, HashSet<DisplayChoice> choices = default, float textSize = 13f)
        => new(
            new Palette(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = "Helvetica" },
            textSize,
            22f,
            Rounding.Standard.Share,
            NodaTime.Duration.FromMilliseconds(50),
            new QuantityFormat(CultureInfo.InvariantCulture),
            shaping) { Choices = choices };

    internal static SolvedTheme Solved(HostAppearance host) => Theme.Of(host).Solved(host).ThrowIfFail();

    [Fact]
    public void SignedReadoutsUseTheHostSignAndLeaveZeroUnsigned() {
        CultureInfo culture = new("de-DE") { NumberFormat = { PositiveSign = "↑" } };
        QuantityFormat format = new(culture);
        Dimension.Number signed = new(1) { Signed = true };

        Assert.Equal("↑1,5", format.Write(signed, 1.5d));
        Assert.Equal("0,0", format.Write(signed, 0d));
        Assert.Equal("-1,5", format.Write(signed, -1.5d));
    }


    [Fact]
    public void ThemeSolvedRejectsMissingFamilyAndInvalidSizes() {
        using Shaping shaping = new();
        HostAppearance valid = Appearance(shaping) with { Palette = new Palette(new Unicolour("#FFFFFF"), new Unicolour("#111111"), Css.RoyalBlue) };
        Func<HostAppearance, Fin<SolvedTheme>> solved = static host => Theme.Of(host).Solved(host);

        Expect.FailedReason(solved(valid with { Face = TextFace.Empty }), UIReason.Missing);
        Expect.FailedReason(solved(valid with { TextSize = 0f }), UIReason.Range);
        Expect.FailedReason(solved(valid with { ControlHeight = -1f }), UIReason.Range);
        Expect.FailedReason(solved(valid with { CornerShare = -2f }), UIReason.Range);
    }

    [Theory]
    [InlineData("#F4F4F4", "#666666", "#7799BB", false, 4.5d, 3.0d)]
    [InlineData("#1E1E1E", "#777777", "#335577", false, 4.5d, 3.0d)]
    [InlineData("#F4F4F4", "#666666", "#7799BB", true, 7.0d, 4.5d)]
    [InlineData("#1E1E1E", "#777777", "#335577", true, 7.0d, 4.5d)]
    public void ThemeSolvedLiftsContrastToWcagFloorsAcrossLightDarkAndMoreContrast(
        string groundHex, string inkHex, string accentHex, bool moreContrast, double textFloor, double graphicFloor) {
        using Shaping shaping = new();
        Palette palette = new(new Unicolour(groundHex), new Unicolour(inkHex), new Unicolour(accentHex));
        HashSet<DisplayChoice> choices = moreContrast ? [DisplayChoice.MoreContrast] : [];
        SolvedTheme theme = Solved(Appearance(shaping, choices) with { Palette = palette });
        PaneColors colors = theme.Over(Tier.Panel, None);

        Assert.True(colors.Inked(Ink.Strong).Contrast(colors.Ground) >= textFloor - 1e-3d);
        Assert.True(colors.Hued(new Rasm.UI.Styling.Hue(palette.Accent.Oklch.H)).Contrast(colors.Ground) >= graphicFloor - 1e-3d);
        Assert.Equal(palette.Dark, theme.Dark);
    }

    [Fact]
    public void AColoredPanelUsesTheDeclaredGroundEvenInAWhiteHost() {
        using Shaping shaping = new();
        HostAppearance host = Appearance(shaping);
        Theme declared = Theme.Of(host) with { Palette = host.Palette with { Ground = Css.LightBlue } };
        PaneColors colors = declared.Solved(host).ThrowIfFail().Over(Tier.Panel, None);

        Assert.Equal(1d, colors.Ground.Contrast(Css.LightBlue), 1e-3d);
        Assert.True(colors.Mark.Contrast(new Unicolour("#181718")) >= 9.5d - 1e-3d);
    }

    [Fact]
    public void AGlareSpotCannotSwitchTheWholePaneToLightGlass() {
        using Shaping shaping = new();
        HostAppearance host = Appearance(shaping);
        Theme theme = Theme.Of(host);
        TierStyle card = theme.Tiers[Tier.Card] with {
            Surface = Some(Css.Black),
            LightSurface = Some(Css.White),
            LightThreshold = 0.75d,
            LightOpacity = Some(Fraction.Half),
            Most = Fraction.Clamped(0.625f),
        };
        SolvedTheme solved = (theme with { Tiers = theme.Tiers.AddOrUpdate(Tier.Card, card) }).Solved(host).ThrowIfFail();
        PaneColors mixed = solved.Over(Tier.Card, Some((0f, 1f)));
        PaneColors bright = solved.Over(Tier.Card, Some((0.75f, 1f)));

        Assert.Equal(1d, mixed.Ground.Contrast(Css.Black), 1e-3d);
        Assert.InRange((float)mixed.Opacity, (float)card.Least, 0.625f);
        Assert.Equal(1d, bright.Ground.Contrast(Css.White), 1e-3d);
        Assert.Equal(Fraction.Half, bright.Opacity);
        Assert.True(bright.Inked(Ink.Strong).Contrast(Css.White) >= 4.5d);
    }


    [Fact]
    public void RoleStyleColorResolvesEveryVariantAndFallbackChain() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        PaneColors colors = theme.Over(Tier.Panel, None);
        Cascade root = Cascade.Root(theme, colors, Tier.Panel);
        RoleStyle buttonStyle = root.Resolve(StyleRole.Button, []);

        SKColorF fixedColor = RequireColor(buttonStyle.Color(new ColorValue.Fixed(Css.Red)));
        Assert.True(fixedColor.Red > 0.9f && fixedColor.Green < 0.1f);

        SKColorF accentColor = RequireColor(buttonStyle.Color(new ColorValue.Hue(PaletteHue.Accent)));
        Assert.Equal(colors.Hued(new Rasm.UI.Styling.Hue(theme.Theme.Palette.Accent.Oklch.H)).ToSKColorF(), accentColor);

        SKColorF currentFill = RequireColor(buttonStyle.Color(new ColorValue.Current(Channel.Fill)));
        Assert.Equal(colors.Fill(StyleState.Rest).ToSKColorF(), currentFill);

        RoleStyle unknownRole = root.Resolve(StyleRole.Flex, []);
        SKColorF inheritedText = RequireColor(unknownRole.Color(new ColorValue.Current(Channel.Text)));
        Assert.Equal(colors.Inked(Ink.Strong).ToSKColorF(), inheritedText);

        Assert.Equal(1d, theme.Series(1)[0].Alpha.A, precision: 3);

        SKColorF mixedColor = RequireColor(buttonStyle.Color(new ColorValue.Mixed(new ColorValue.Fixed(Css.Black), new ColorValue.Fixed(Css.White), Fraction.Half)));
        Assert.Equal(mixedColor.Red, mixedColor.Green, precision: 2);
        Assert.InRange(mixedColor.Red, 0.35f, 0.65f);

        ColorValue overBlack = new ColorValue.Contrasting(new ColorValue.Fixed(Css.Black), [new ColorValue.Fixed(Css.Navy), new ColorValue.Fixed(Css.White)]);
        SKColorF contrasting = RequireColor(buttonStyle.Color(overBlack));
        Assert.True(contrasting.Red > 0.9f && contrasting.Green > 0.9f && contrasting.Blue > 0.9f);

        SKColorF relative = RequireColor(buttonStyle.Color(new ColorValue.Relative(new ColorValue.Fixed(Css.Red), ColourSpace.Oklch) { Scale = new Vector4(1f, 0f, 1f, 1f) }));
        Assert.Equal(relative.Red, relative.Green, precision: 2);
        Assert.Equal(relative.Green, relative.Blue, precision: 2);

        ColorValue missingWithFallback = new ColorValue.Data {
            Fallback = new ColorValue.Fixed(Css.Lime),
            Alpha = Fraction.Half,
        };
        SKColorF fellBack = RequireColor(buttonStyle.Color(missingWithFallback));
        Assert.Equal(0.5f, fellBack.Alpha, precision: 3);
        Assert.True(fellBack.Green > 0.9f);
    }

    // --- [RESOLUTION]

    [Fact]
    public void CascadeAppliesCompactScalingLessTransparencyAndDisabledDimming() {
        using Shaping shaping = new();
        HostAppearance host = ThemeTests.Appearance(shaping);
        StyleSheet glassy = new(HashMap((StyleRole.Panel, new ViewStyle { Backdrop = Some<Backdrop>(new Backdrop.Glass(GlassStyle.Regular)) })));
        SolvedTheme theme = (Theme.Of(host) with { Rules = glassy }).Solved(host).ThrowIfFail();
        Cascade root = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
        RoleStyle normalButton = root.Resolve(StyleRole.Button, []);
        RoleStyle compactButton = root.Resolve(StyleRole.Button, [StyleState.Compact]);

        Assert.Equal(normalButton[StyleLength.Extent] * 0.8f, compactButton[StyleLength.Extent], precision: 3);
        Assert.Equal(normalButton[StyleLength.Stroke], compactButton[StyleLength.Stroke], precision: 3);

        RoleStyle glassPanel = root.Resolve(StyleRole.Panel, []);
        Assert.True(glassPanel.Backdrop.Exists(static backdrop => backdrop is Backdrop.Glass));

        RoleStyle reducedPanel = root.Resolve(StyleRole.Panel, [StyleState.LessTransparency]);
        Assert.False(reducedPanel.Backdrop.Exists(static backdrop => backdrop is Backdrop.Glass));

        RoleStyle disabledButton = root.Resolve(StyleRole.Button, [StyleState.Disabled]);
        Assert.True(disabledButton.Opacity < 1f);
        Assert.False(disabledButton.Phase.Has(StyleState.Disabled));
    }

    private static SKColorF RequireColor(Option<SKColorF> resolved) => resolved.IfNone(static () => throw FailException.ForFailure("expected resolved color"));

    // --- [EASINGS]

    [Fact]
    public void EasingValidatedRejectsOutOfRangeControlPoints() {
        Expect.FailedReason(Easing.Validated(-0.1d, 0d, 1d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0d, 0d, 1.1d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0.5d, double.NaN, 0.5d, 1d), UIReason.Range);
        Expect.FailedReason(Easing.Validated(0.5d, 0d, 0.5d, double.PositiveInfinity), UIReason.Range);

        Easing overshoot = Easing.Validated(0.34d, 1.56d, 0.64d, 1d).ThrowIfFail();
        (double progress, _) = overshoot.At(Fraction.Validated(0.4925f).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(1.085d, progress, precision: 5);
    }

    [Fact]
    public void EasingPresetsSatisfyEndpointsAndFiniteDifferenceDerivativeOracle() {
        Seq<Easing> presets = [Easing.Linear, Easing.Ease, Easing.EaseIn, Easing.EaseOut, Easing.EaseInOut];
        Assert.All(presets, static preset => {
            (double startProgress, double startSlope) = preset.At(Fraction.MinValue).IfNone(static () => throw new InvalidOperationException());
            (double endProgress, double endSlope) = preset.At(Fraction.MaxValue).IfNone(static () => throw new InvalidOperationException());
            Assert.Equal(0d, startProgress, precision: 5);
            Assert.Equal(1d, endProgress, precision: 5);
            Assert.True(double.IsFinite(startSlope));
            Assert.True(double.IsFinite(endSlope));
        });

        Gen.Int[0, 4].Select(Gen.Float[0.05f, 0.95f]).Sample((index, t) => {
            Easing curve = presets[index];
            const float Step = 1e-3f;
            (double pMinus, _) = curve.At(Fraction.Validated(t - Step).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
            (double pPlus, _) = curve.At(Fraction.Validated(t + Step).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
            (_, double slope) = curve.At(Fraction.Validated(t).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());
            double numeric = (pPlus - pMinus) / (2d * Step);
            Assert.InRange(double.Abs(slope - numeric), 0d, 1e-2d);
        });
    }

    // --- [TIMING_CURVES]

    [Theory]
    [InlineData(0.4f, 0.6f)]
    [InlineData(0f, 1.0f)]
    [InlineData(-0.375f, 1.6f)]
    public void SpringSatisfiesHarmonicOscillatorDifferentialEquationAndSettles(float bounce, float dampingRatio) {
        NodaTime.Duration response = NodaTime.Duration.FromMilliseconds(400);
        double omega = double.Tau / response.TotalSeconds;
        TimingCurve.Spring spring = new(response) { Bounce = bounce, Rest = Factor.Validated(1e-4f).ThrowIfFail(), Initial = 0.5d };

        const double Delta = 1e-3d;
        Assert.All(Seq(0.05d, 0.15d, 0.30d), t => {
            (double xPrev, double vPrev) = spring.At(NodaTime.Duration.FromSeconds(t - Delta)).IfNone(static () => throw new InvalidOperationException());
            (double xCurr, double vCurr) = spring.At(NodaTime.Duration.FromSeconds(t)).IfNone(static () => throw new InvalidOperationException());
            (double xNext, double vNext) = spring.At(NodaTime.Duration.FromSeconds(t + Delta)).IfNone(static () => throw new InvalidOperationException());

            double numericV = (xNext - xPrev) / (2d * Delta);
            double numericA = (vNext - vPrev) / (2d * Delta);
            double odeResidual = numericA + 2d * dampingRatio * omega * vCurr + omega * omega * (xCurr - 1d);

            Assert.InRange(double.Abs(vCurr - numericV), 0d, 1e-2d);
            Assert.InRange(double.Abs(odeResidual), 0d, 0.5d);
        });

        Assert.True(spring.At(NodaTime.Duration.FromSeconds(20d)).IsNone);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-100)]
    public void TimingCurvesWithNonPositiveDurationSettleImmediatelyWithoutNaNOrInfinity(int milliseconds) {
        NodaTime.Duration bad = NodaTime.Duration.FromMilliseconds(milliseconds);
        Factor rest = Factor.Validated(0.001f).ThrowIfFail();

        TimingCurve.Eased eased = new(bad, Easing.EaseOut);
        TimingCurve.Spring spring = new(bad) { Rest = rest };
        TimingCurve.Decay decay = new(bad) { Rest = rest };

        Assert.All(Seq(NodaTime.Duration.Zero, NodaTime.Duration.FromMilliseconds(10), NodaTime.Duration.FromMilliseconds(-5)), elapsed => {
            Assert.True(eased.At(elapsed).IsNone);
            Assert.True(spring.At(elapsed).IsNone);
            Assert.True(decay.At(elapsed).IsNone);
        });
    }
}
