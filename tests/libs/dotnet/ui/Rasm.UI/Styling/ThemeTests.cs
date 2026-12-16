using System.Globalization;
using Rasm.Testing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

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

    // --- [SOLVING]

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
}
