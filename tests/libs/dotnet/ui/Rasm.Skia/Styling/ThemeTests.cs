using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using Rasm.Typography;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Skia.Tests.Styling;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ThemeTests(RasterFixture raster) {
    private static SolvedTheme Solved(HostAppearance host) => Theme.Of(host).Solved(host).ThrowIfFail();

    // --- [VALIDATION]

    public static TheoryData<Func<HostAppearance, HostAppearance>, SkiaReason> InvalidThemes
        => new() {
            { static appearance => appearance with { Face = TextFace.Empty }, SkiaReason.Missing },
            { static appearance => appearance with { Face = appearance.Face with { Size = float.NaN } }, SkiaReason.Range },
            { static appearance => appearance with { TextSize = 0f }, SkiaReason.Range },
            { static appearance => appearance with { ControlHeight = -1f }, SkiaReason.Range },
            { static appearance => appearance with { CornerShare = -2f }, SkiaReason.Range },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidThemes))]
    public void AThemeRefusesMissingTypefacesAndInvalidMetrics(Func<HostAppearance, HostAppearance> change, SkiaReason reason) {
        HostAppearance invalid = change(raster.Host);

        Expect.FailedReason(Theme.Of(invalid).Solved(invalid), reason);
    }

    // --- [CONTRAST]

    [Theory]
    [InlineData("#F4F4F4", "#797979", "#A9CEE9", false, 7d, 4.5d, 3d)]
    [InlineData("#1E1E1E", "#777777", "#335577", false, 7d, 4.5d, 3d)]
    [InlineData("#F4F4F4", "#797979", "#A9CEE9", true, 10d, 7d, 4.5d)]
    [InlineData("#1E1E1E", "#777777", "#335577", true, 10d, 7d, 4.5d)]
    public void AThemeMeetsEachInkFloorWhenTheHostColorsFailIt(
        string ground, string ink, string accent, bool moreContrast, double strong, double soft, double mark) {
        ColorScheme scheme = new(new Unicolour(ground), new Unicolour(ink), new Unicolour(accent));
        HostAppearance host = raster.Host with { ColorScheme = scheme, Choices = moreContrast ? [DisplayChoice.MoreContrast] : [] };
        SolvedTheme solved = Solved(host);
        PaneColors colors = solved.Over(Tier.Panel, None);
        RoleStyle caption = Cascade.Root(solved, colors, Tier.Panel).Entered(new View.Text("Caption") { Role = TypeRole.Note }).Enclosing;

        Assert.All(Seq((Ink.Strong, strong), (Ink.Soft, soft), (Ink.Mark, mark)), row =>
            Assert.InRange(colors.Inked(row.Item1).Contrast(scheme.Ground), row.Item2 - 0.002d, 21d));
        Assert.Equal(Some(colors.Inked(Ink.Soft).ToSKColorF()), caption.Color(caption.Text));
        Assert.InRange(colors.Hued(Angle.FromDegrees(scheme.Accent.Oklch.H)).Contrast(scheme.Ground), mark - 0.002d, 21d);
    }

    [Theory]
    [InlineData(0, 0.02d)]
    [InlineData(-1, 0.02d)]
    [InlineData(2, 0d)]
    [InlineData(2, -0.01d)]
    public void AFillWithNoPositiveContrastRequestLeavesItsGroundVisible(int steps, double distinction) {
        ColorScheme scheme = raster.Host.ColorScheme with { Fills = (steps, 4, 6), Distinction = distinction };
        PaneColors colors = Solved(raster.Host with { ColorScheme = scheme }).Over(Tier.Panel, None);

        Assert.Equal(0d, colors.Fill(StyleState.Rest).Alpha.A);
    }

    [Fact]
    public void ADockedPanelUsesTheDeclaredGroundOverTheHostsGround() {
        Theme declared = Theme.Of(raster.Host) with { ColorScheme = raster.Host.ColorScheme with { Ground = Css.LightBlue } };
        PaneColors colors = declared.Solved(raster.Host).ThrowIfFail().Over(Tier.Panel, None);

        Assert.InRange(colors.Ground.Difference(Css.LightBlue, DeltaE.Ok), 0d, 1e-4d);
    }

    // --- [BACKDROPS]

    [Theory]
    [InlineData(12f, 21f, 3f, 4f, 0.2d, 0.4d)]
    [InlineData(19f, 24f, 3f, 5f, 0.2d, 0.8d)]
    [InlineData(9f, 24f, 13f, 8f, 0.1d, 0.8d)]
    public void ABackdropRegionUsesTheExtremaOfIntersectingCellsAndItsUncoveredArea(
        float x, float y, float width, float height, double darkest, double lightest) {
        ToneField.Grid field = new(SKRect.Create(10f, 20f, 20f, 10f), 2, 2,
            new[] { LuminanceRange.Of(0.2d, 0.4d), LuminanceRange.Of(0.5d, 0.6d), LuminanceRange.Of(0.3d, 0.7d), LuminanceRange.Of(0.7d, 0.8d) }, LuminanceRange.Of(0.1d, 0.15d));

        Assert.Equal(LuminanceRange.Of(darkest, lightest), field.Over(SKRect.Create(x, y, width, height)));
    }

    [Fact]
    public void AGlareSpotDoesNotChooseLightGlassAcrossAMixedBackdrop() {
        Theme theme = Theme.Of(raster.Host);
        TierStyle style = theme.Tiers[Tier.Card] with {
            Surface = Some(Css.Black),
            LightSurface = Some(Css.White),
            LightOpacity = Some(Fraction.Clamped(0.01f)),
            Most = Fraction.Clamped(0.65f),
        };
        SolvedTheme solved = (theme with { Tiers = theme.Tiers.AddOrUpdate(Tier.Card, style) }).Solved(raster.Host).ThrowIfFail();

        PaneColors mixed = solved.Over(Tier.Card, Some(LuminanceRange.Full));

        Assert.InRange(mixed.Ground.RelativeLuminance, 0d, 1e-4d);
        Assert.InRange((float)mixed.Opacity, 0f, 0.65f);
    }

    [Fact]
    public void ReducedTransparencyMakesAnExplicitlyTranslucentFillOpaque() {
        HostAppearance host = raster.Host with { Choices = [DisplayChoice.LessTransparency] };
        ViewStyle translucent = ViewStyle.Unpainted with {
            Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(Css.Red) { Alpha = Fraction.Half })),
        };
        View view = new View.Layers { Style = RasterFixture.Styled(translucent) }.Grown();
        using SKImage captured = raster.Composed(view, SKRect.Create(24f, 24f), Solved(host)).Image(raster.Format, 1f).Run();
        using SKPixmap pixels = captured.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(12, 12));
    }

    // --- [TIMING]

    [Theory]
    [InlineData(1f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    public void ASpringRefusesABounceWithNoPositiveFiniteDamping(float bounce) => Expect.FailedReason(Bounce.Validated(bounce), SkiaReason.Range);
}
