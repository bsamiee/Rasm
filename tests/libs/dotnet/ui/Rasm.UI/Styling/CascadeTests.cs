using System.Numerics;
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

public sealed class CascadeTests {

    // --- [COLORS]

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
}
