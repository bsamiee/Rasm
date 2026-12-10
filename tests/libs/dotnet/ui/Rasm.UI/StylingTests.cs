using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StylingTests {

    // --- [MONOID_LAWS]

    [Fact]
    public void ViewStyleAndStyleSheetObeyMonoidLaws() {
        Gen<ViewStyle> styleGen = Gen.Float[1f, 20f].Select(Gen.Float[0f, 10f], Gen.Bool, static (gap, radius, hasBold) =>
            new ViewStyle {
                Face = hasBold ? new TextFace { Weight = SKFontStyleWeight.Bold } : TextFace.Empty,
                Metrics = HashMap((Metric.Gap, gap), (Metric.Radius, radius)),
                States = hasBold ? HashMap((StyleState.Selected, new ViewStyle { Metrics = HashMap((Metric.Inset, gap)) })) : HashMap<StyleState, ViewStyle>(),
            });

        styleGen.Select(styleGen, styleGen).Sample(static (a, b, c) => {
            Assert.Equal(a, ViewStyle.Empty.Combine(a));
            Assert.Equal(a, a.Combine(ViewStyle.Empty));
            Assert.Equal(a.Combine(b).Combine(c), a.Combine(b.Combine(c)));
        });

        Gen<StyleSheet> sheetGen = styleGen.Select(styleGen, static (panel, button) =>
            new StyleSheet(HashMap((StyleRole.Panel, panel), (StyleRole.Button, button))));

        sheetGen.Select(sheetGen, sheetGen).Sample(static (a, b, c) => {
            Assert.Equal(a, StyleSheet.Empty.Combine(a));
            Assert.Equal(a, a.Combine(StyleSheet.Empty));
            Assert.Equal(a.Combine(b).Combine(c), a.Combine(b.Combine(c)));
        });
    }

    [Fact]
    public void StyleSheetBaseCompilesAllBuiltInShadersAndIcons() {
        StyleSheet sheet = StyleSheet.Base;
        Assert.True(sheet.Styles.ContainsKey(StyleRole.Panel));
        Assert.True(sheet.Styles.ContainsKey(StyleRole.Spinner));
        Assert.True(sheet.Styles.ContainsKey(StyleRole.Chevron));
        Assert.True(sheet.Styles.ContainsKey(StyleRole.Well));
    }

    // --- [THEMES]

    [Fact]
    public void ThemeValidatedRejectsMissingFamilyAndInvalidSizes() {
        Seeds validSeeds = new(new Unicolour("#FFFFFF"), new Unicolour("#111111"), Css.RoyalBlue);
        Expect.FailedReason(Theme.Validated(validSeeds, TextFace.Empty, 13f), UIReason.Missing);
        Expect.FailedReason(Theme.Validated(validSeeds, new TextFace { Family = "Helvetica" }, 0f), UIReason.Range);
        Expect.FailedReason(Theme.Validated(validSeeds with { Control = -1f }, new TextFace { Family = "Helvetica" }, 13f), UIReason.Range);
        Expect.FailedReason(Theme.Validated(validSeeds with { Corner = -2f }, new TextFace { Family = "Helvetica" }, 13f), UIReason.Range);
    }

    [Theory]
    [InlineData("#F4F4F4", "#666666", "#7799BB", false, 4.5d, 3.0d)]
    [InlineData("#1E1E1E", "#777777", "#335577", false, 4.5d, 3.0d)]
    [InlineData("#F4F4F4", "#666666", "#7799BB", true, 7.0d, 4.5d)]
    [InlineData("#1E1E1E", "#777777", "#335577", true, 7.0d, 4.5d)]
    public void ThemeValidatedLiftsContrastToWcagFloorsAcrossLightDarkAndHighContrast(
        string bgHex, string fgHex, string accentHex, bool highContrast, double textFloor, double graphicFloor) {
        Seeds seeds = new(new Unicolour(bgHex), new Unicolour(fgHex), new Unicolour(accentHex));
        HashSet<StyleState> states = highContrast ? [StyleState.IncreaseContrast] : [];
        Theme theme = Theme.Validated(seeds, new TextFace { Family = "Helvetica" }, 13f, states: states).ThrowIfFail();

        SKColorF ground = theme.Background;
        Assert.True(theme.Chrome[Token.CanvasText].Contrast(ground) >= textFloor - 1e-3d);
        Assert.True(theme.Chrome[Token.AccentColor].Contrast(ground) >= graphicFloor - 1e-3d);
        Assert.True(theme.Chrome[new Token(StyleRole.Window, Channel.Text) { State = StyleState.Faulted }].Contrast(ground) >= textFloor - 1e-3d);
        Assert.Equal(seeds.Dark, theme.States.Contains(StyleState.Dark));
    }

    [Fact]
    public void SchemeNeutralAndGlassComposeOverHostTheme() {
        Theme light = CoreStateTests.DefaultTheme();
        Theme neutral = Scheme.Neutral.Over(light).ThrowIfFail();
        Assert.True(neutral.States.Contains(StyleState.Neutral));
        Assert.Equal(Some(SKFontStyleWeight.Light), neutral.Face.Weight);

        Theme glass = Scheme.Glass.Over(light).ThrowIfFail();
        Assert.True(glass.States.Contains(StyleState.Glass));
    }

    // --- [COLOR_RESOLUTION]

    [Fact]
    public void ThemeColorResolvesAllSevenVariantsAndFallbackChain() {
        Theme theme = CoreStateTests.DefaultTheme();
        Cascade root = Cascade.Root(theme, StyleSheet.Base, StyleRole.Window);
        RoleStyle buttonStyle = root.Resolve(StyleRole.Button, []);

        SKColorF fixedColor = theme.Color(new ColorValue.Fixed(Css.Red), buttonStyle).IfNone(SKColorF.Empty);
        Assert.True(fixedColor.Red > 0.9f && fixedColor.Green < 0.1f);

        SKColorF hostColor = theme.Color(new ColorValue.Host(Token.AccentColor), buttonStyle).IfNone(SKColorF.Empty);
        Assert.Equal(theme.Chrome[Token.AccentColor], hostColor);

        SKColorF currentFill = theme.Color(new ColorValue.Current(Channel.Fill), buttonStyle).IfNone(SKColorF.Empty);
        Assert.Equal(theme.Chrome[Token.ButtonFace], currentFill);

        RoleStyle unknownRole = root.Resolve(StyleRole.Stack, []);
        SKColorF inheritedText = theme.Color(new ColorValue.Current(Channel.Text), unknownRole).IfNone(SKColorF.Empty);
        Assert.Equal(theme.Chrome[Token.CanvasText], inheritedText);

        SKColorF dataColor = theme.Color(new ColorValue.Data(), buttonStyle, new DataSeries(0)).IfNone(SKColorF.Empty);
        Assert.True(dataColor.Alpha > 0.9f);

        SKColorF mixedColor = theme.Color(new ColorValue.Mixed(new ColorValue.Fixed(Css.Black), new ColorValue.Fixed(Css.White), Fraction.Half), buttonStyle).IfNone(SKColorF.Empty);
        Assert.InRange(mixedColor.Red, 0.2f, 0.8f);

        SKColorF contrasting = theme.Color(new ColorValue.Contrasting(new ColorValue.Fixed(Css.Black), [new ColorValue.Fixed(Css.Navy), new ColorValue.Fixed(Css.White)]), buttonStyle).IfNone(SKColorF.Empty);
        Assert.True(contrasting.Red > 0.9f && contrasting.Green > 0.9f && contrasting.Blue > 0.9f);

        SKColorF relative = theme.Color(new ColorValue.Relative(new ColorValue.Fixed(Css.Red), ColourSpace.Oklch) { Scale = new Vector4(1f, 0f, 1f, 1f) }, buttonStyle).IfNone(SKColorF.Empty);
        Assert.Equal(relative.Red, relative.Green, precision: 2);
        Assert.Equal(relative.Green, relative.Blue, precision: 2);

        ColorValue missingWithFallback = new ColorValue.Host(new Token(StyleRole.Stack, Channel.Fill)) {
            Fallback = new ColorValue.Fixed(Css.Lime),
            Alpha = Fraction.Half,
        };
        SKColorF fellBack = theme.Color(missingWithFallback, buttonStyle).IfNone(SKColorF.Empty);
        Assert.Equal(0.5f, fellBack.Alpha, precision: 3);
        Assert.True(fellBack.Green > 0.9f);
    }

    [Theory]
    [InlineData(-0.25f)]
    [InlineData(1.25f)]
    [InlineData(float.NaN)]
    public void ThemeWithStateLayersClampsOutOfRangeOrNonFiniteWeights(float weight) {
        Theme theme = CoreStateTests.DefaultTheme();
        Cascade root = Cascade.Root(theme, StyleSheet.Base, StyleRole.Window);
        RoleStyle buttonStyle = root.Resolve(StyleRole.Button, []);

        Option<SKColorF> resolved = theme.WithStateLayers(
            new ColorValue.Current(Channel.Fill),
            buttonStyle,
            HashMap((Interaction.Hover, weight)),
            static palette => palette.Samples);

        SKColorF color = resolved.IfNone(SKColorF.Empty);
        Assert.True(float.IsFinite(color.Red) && float.IsFinite(color.Green) && float.IsFinite(color.Blue));
    }

    // --- [CASCADE]

    [Fact]
    public void CascadeAppliesCompactScalingReduceTransparencyAndUnderGlassSuppression() {
        Theme normalTheme = CoreStateTests.DefaultTheme();
        Cascade normalRoot = Cascade.Root(normalTheme, StyleSheet.Base, StyleRole.Window);
        RoleStyle normalButton = normalRoot.Resolve(StyleRole.Button, []);
        RoleStyle compactButton = normalRoot.Resolve(StyleRole.Button, [StyleState.Compact]);

        Assert.Equal(normalButton.Metrics[Metric.Extent] * 0.8f, compactButton.Metrics[Metric.Extent], precision: 3);
        Assert.Equal(normalButton.Metrics[Metric.Stroke], compactButton.Metrics[Metric.Stroke], precision: 3);

        RoleStyle glassPanel = normalRoot.Resolve(StyleRole.Panel, [StyleState.Glass]);
        Assert.True(glassPanel.Glass.IsSome);

        RoleStyle reducedPanel = normalRoot.Resolve(StyleRole.Panel, [StyleState.Glass, StyleState.ReduceTransparency]);
        Assert.True(reducedPanel.Glass.IsNone);

        Cascade underGlass = normalRoot with { Enclosing = glassPanel };
        RoleStyle nestedGlass = underGlass.Resolve(StyleRole.Popover, [StyleState.Glass]);
        Assert.True(nestedGlass.Glass.IsNone);

        RoleStyle disabledButton = normalRoot.Resolve(StyleRole.Button, [StyleState.Disabled]);
        Assert.True(disabledButton.Dimmed);
        Assert.False(disabledButton.Shown.Contains(StyleState.Disabled));
    }
}
