using CsCheck;
using Rasm.Testing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Tests.Rendering;
using Rasm.Presentation.Typography;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Presentation.Tests.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ThemeTests(RasterFixture raster) {

    // --- [VALIDATION]

    private static SolvedTheme Solved(HostAppearance host) => Theme.Of(host).Solved(host).ThrowIfFail();

    public static TheoryData<Func<HostAppearance, HostAppearance>, PresentationReason> InvalidThemes
        => new() {
            { static appearance => appearance with { Face = TextFace.Empty }, PresentationReason.Missing },
            { static appearance => appearance with { Face = appearance.Face with { Size = float.NaN } }, PresentationReason.Range },
            { static appearance => appearance with { TextSize = 0f }, PresentationReason.Range },
            { static appearance => appearance with { ControlHeight = -1f }, PresentationReason.Range },
            { static appearance => appearance with { CornerShare = -2f }, PresentationReason.Range },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidThemes))]
    public void AThemeRefusesMissingTypefacesAndInvalidMetrics(Func<HostAppearance, HostAppearance> change, PresentationReason reason) {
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
        Palette palette = new(new Unicolour(ground), new Unicolour(ink), new Unicolour(accent));
        HostAppearance host = raster.Host with { Palette = palette, Choices = moreContrast ? [DisplayChoice.MoreContrast] : [] };
        SolvedTheme solved = Solved(host);
        PaneColors colors = solved.Over(Tier.Panel, None);
        RoleStyle caption = Cascade.Root(solved, colors, Tier.Panel).Entered(new View.Text("Caption") { Role = TypeRole.Note }).Enclosing;

        Assert.All(Seq((Ink.Strong, strong), (Ink.Soft, soft), (Ink.Mark, mark)), row =>
            Assert.InRange(colors.Inked(row.Item1).Contrast(palette.Ground), row.Item2 - 0.002d, 21d));
        Assert.Equal(Some(colors.Inked(Ink.Soft).ToSKColorF()), caption.Color(caption.Text));
        Assert.InRange(colors.Hued(Angle.FromDegrees(palette.Accent.Oklch.H)).Contrast(palette.Ground), mark - 0.002d, 21d);
    }

    [Theory]
    [InlineData(0, 0.02d)]
    [InlineData(-1, 0.02d)]
    [InlineData(2, 0d)]
    [InlineData(2, -0.01d)]
    public void AFillWithNoPositiveContrastRequestLeavesItsGroundVisible(int steps, double distinction) {
        Palette palette = raster.Host.Palette with { Fills = (steps, 4, 6), Distinction = distinction };
        PaneColors colors = Solved(raster.Host with { Palette = palette }).Over(Tier.Panel, None);

        Assert.Equal(0d, colors.Fill(StyleState.Rest).Alpha.A);
    }

    [Fact]
    public void ADockedPanelUsesTheDeclaredGroundOverTheHostsGround() {
        Theme declared = Theme.Of(raster.Host) with { Palette = raster.Host.Palette with { Ground = Css.LightBlue } };
        PaneColors colors = declared.Solved(raster.Host).ThrowIfFail().Over(Tier.Panel, None);

        Assert.InRange(colors.Ground.Difference(Css.LightBlue, DeltaE.Ok), 0d, 1e-4d);
    }

    // --- [BACKDROPS]

    [Theory]
    [InlineData(12f, 21f, 3f, 4f, 0.2f, 0.4f)]
    [InlineData(19f, 24f, 3f, 5f, 0.2f, 0.8f)]
    [InlineData(9f, 24f, 13f, 8f, 0.1f, 0.8f)]
    public void ABackdropRegionUsesTheExtremaOfIntersectingCellsAndItsUncoveredArea(
        float x, float y, float width, float height, float darkest, float lightest) {
        ToneField.Grid field = new(SKRect.Create(10f, 20f, 20f, 10f), 2, 2,
            new (float, float)[] { (0.2f, 0.4f), (0.5f, 0.6f), (0.3f, 0.7f), (0.7f, 0.8f) }, Some((0.1f, 0.15f)));

        Assert.Equal(Some((darkest, lightest)), field.Over(SKRect.Create(x, y, width, height)));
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

        PaneColors mixed = solved.Over(Tier.Card, Some((0f, 1f)));

        Assert.InRange(mixed.Ground.RelativeLuminance, 0d, 1e-4d);
        Assert.InRange((float)mixed.Opacity, 0f, 0.65f);
    }

    [Fact]
    public void ReducedTransparencyMakesAnExplicitlyTranslucentFillOpaque() {
        HostAppearance host = raster.Host with { Choices = [DisplayChoice.LessTransparency] };
        ViewStyle translucent = ViewStyle.Unpainted with {
            Fills = Seq<Material>(new Material.Solid(new ColorValue.Fixed(Css.Red) { Alpha = Fraction.Half })),
        };
        View view = new View.Layers { Style = RasterFixture.Styled(translucent) }.Grown();
        using SKImage captured = raster.Composed(view, SKRect.Create(24f, 24f), Solved(host)).Image(raster.Format, 1f).Run();
        using SKPixmap pixels = captured.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(12, 12));
    }

    // --- [EASING]

    [Theory]
    [InlineData(-0.1d, 0d, 1d, 1d)]
    [InlineData(0d, 0d, 1.1d, 1d)]
    [InlineData(0.5d, double.NaN, 0.5d, 1d)]
    [InlineData(0.5d, 0d, 0.5d, double.PositiveInfinity)]
    public void AnEasingRefusesNonfiniteOrUnreachableControlPoints(double x1, double y1, double x2, double y2) => Expect.FailedReason(Easing.Validated(x1, y1, x2, y2), PresentationReason.Range);

    [Theory]
    [InlineData(1f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    public void ASpringRefusesABounceWithNoPositiveFiniteDamping(float bounce) => Expect.FailedReason(Bounce.Validated(bounce), PresentationReason.Range);

    [Fact]
    public void AnEasingInvertsHorizontalTimeBeforeSamplingTheVerticalCurve()
        => Gen.Int[1, 255].Sample(static step => {
            Easing asymmetric = Easing.Validated(0d, 1d / 3d, 0d, 2d / 3d).ThrowIfFail();
            float elapsed = step / 256f;
            double root = double.Cbrt(elapsed);
            (double progress, double slope) = asymmetric.At(Fraction.Validated(elapsed).ThrowIfFail()).IfNone(static () => throw new InvalidOperationException());

            Assert.Equal(root, progress, tolerance: 1e-6d);
            Assert.Equal(1d / (3d * root * root), slope, tolerance: 1e-4d);
        });

    [Fact]
    public void AFiniteOvershootingEasingRetainsItsPeakBeyondOne() {
        Easing easing = Easing.Validated(1d / 3d, 2d, 2d / 3d, 1d).ThrowIfFail();

        (double progress, _) = easing.At(Fraction.Half).IfNone(static () => throw new InvalidOperationException());

        Assert.Equal(1.25d, progress, tolerance: 1e-6d);
    }
}
