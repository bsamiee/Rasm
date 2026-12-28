using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Xunit;
using static CsCheck.Gen;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderSettingsTests(Fixtures fixtures) {

    // --- [IMAGE_AREAS]

    [Fact]
    public async Task AFailedNestedRenderRestoresEachCallersImageSizeAndPrintUnits() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<(bool UseViewportSize, Size ImageSize, double ImageDpi, UnitSystem ImageUnitSystem)> live = IO.lift(() => {
            using RenderSettings settings = doc.RenderSettings;
            return (settings.UseViewportSize, settings.ImageSize, settings.ImageDpi, settings.ImageUnitSystem);
        });
        (bool UseViewportSize, Size ImageSize, double ImageDpi, UnitSystem ImageUnitSystem) prior = await RhinoHost.RunAsync(live.OnMainThread);
        RenderSize.Fixed proof = new(new Size(864, 576)) { Print = Some((144d, UnitSystem.Inches)) };
        RenderSize.Fixed detail = new(new Size(901, 601)) { Print = Some((300d, UnitSystem.Millimeters)) };
        Error stopped = Fault.Of(RhinoReason.Declined, detail);
        IO<Unit> failed = RenderSettingsSource.Within(doc, [detail.Chosen],
            live.Bind(actual => {
                Assert.Equal((false, detail.Pixels, 300d, UnitSystem.Millimeters), actual);
                return IO.fail<Unit>(stopped);
            }));
        IO<Unit> nested = RenderSettingsSource.Within(doc, [proof.Chosen],
            failed.Ensuring(live.Map(actual => {
                Assert.Equal((false, proof.Pixels, 144d, UnitSystem.Inches), actual);
                return unit;
            })));

        Assert.Equal(stopped, await nested.OnMainThread.RequireFailureAsync());
        Assert.Equal(prior, await RhinoHost.RunAsync(live.OnMainThread));
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, false)]
    [InlineData(true, true)]
    [InlineData(false, true)]
    public Task ARegionRequiresBothTheMasterSwitchAndItsOwnGuide(bool title, bool enabled)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() { Enabled = enabled, ActionFrameOn = !enabled || title, TitleFrameOn = !enabled || !title };
            RenderRegion guide = title ? new RenderRegion.Title() : new RenderRegion.Action();
            Expect.FailedReason(guide.Of(new Size(800, 400), frame), RhinoReason.Missing);
        }).OnMainThread);

    [Theory]
    [InlineData(false, false, 6, 7)]
    [InlineData(false, true, 6, 2)]
    [InlineData(true, false, 4, 7)]
    [InlineData(true, true, 4, 2)]
    public Task EachGuideLinksItsOwnAxesIndependently(bool action, bool title, int actionInset, int titleInset)
        => RhinoHost.RunAsync(IO.lift(() => {
            CsCheck.Check.Sample(Int[1, 512].Select(Int[1, 512]), (width, height) => {
                using SafeFrame frame = new() {
                    Enabled = true, ActionFrameOn = true, TitleFrameOn = true,
                    ActionFrameLinked = false, ActionFrameXScale = 0.5d, ActionFrameYScale = 0.25d,
                    TitleFrameLinked = false, TitleFrameXScale = 0.75d, TitleFrameYScale = 0.125d,
                };
                frame.ActionFrameLinked = action;
                frame.TitleFrameLinked = title;
                Size size = new(16 * width, 16 * height);
                Assert.Equal(Rectangle.FromLTRB(4 * width, actionInset * height, 12 * width, (16 - actionInset) * height),
                    new RenderRegion.Action().Of(size, frame).ThrowIfFail());
                Assert.Equal(Rectangle.FromLTRB(2 * width, titleInset * height, 14 * width, (16 - titleInset) * height),
                    new RenderRegion.Title().Of(size, frame).ThrowIfFail());
            }, threads: 1);
        }).OnMainThread);

    [Theory]
    [InlineData(int.MaxValue - 1, 0)]
    [InlineData(0, int.MaxValue - 1)]
    public Task ARegionWhoseFarEdgeOverflowsIsOutsideTheImage(int x, int y)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new();
            RenderRegion region = new RenderRegion.Pixels(new Rectangle(x, y, 4, 4));
            Expect.FailedReason(region.Of(new Size(800, 400), frame), RhinoReason.OutOfRange);
        }).OnMainThread);

    // --- [SUN_PATHS]

    [Fact]
    public async Task AnnualPathsCloseWhenAlwaysLitAndClipAtBothSeasonalHorizonCrossings() {
        SunSite site = SunSite.Validated(GeoCoordinate.From(50d, 0d).ThrowIfFail(), UnitsNet.Angle.FromDegrees(Quantities.Exact(90d)), Offset.Zero, None).ThrowIfFail();
        Sphere dome = new(new Point3d(11d, -7d, 3d), 12d);
        SunPaths paths = await RhinoHost.RunAsync(SunPaths.Of(site, 2024, dome).OnMainThread);

        Assert.Equal(24, paths.Analemmas.Count);
        Assert.Empty(paths.Analemmas[LocalTime.Midnight]);
        Seq<Point3d> noon = Assert.Single(paths.Analemmas[new LocalTime(12, 0)]);
        Assert.Equal(CalendarSystem.Iso.GetDaysInYear(2024) + 1, noon.Count);
        Assert.Equal(noon[0], noon[^1]);
        Assert.All(noon, point => Assert.InRange(point.DistanceTo(dome.Center), dome.Radius - RhinoMath.SqrtEpsilon, dome.Radius + RhinoMath.SqrtEpsilon));

        Seq<Seq<Point3d>> dawn = paths.Analemmas[new LocalTime(6, 0)];
        Assert.NotEmpty(dawn);
        Assert.All(dawn, arc => {
            Assert.True(arc.Count > 2);
            Assert.Equal(dome.Center.Z, arc[0].Z, RhinoMath.ZeroTolerance);
            Assert.Equal(dome.Center.Z, arc[^1].Z, RhinoMath.ZeroTolerance);
            Assert.All(arc.Skip(1).Take(arc.Count - 2), point => Assert.True(point.Z > dome.Center.Z));
        });

        Assert.NotEmpty(paths.Faces);
        Assert.All(paths.Vertices, point => Assert.True(point.Z >= dome.Center.Z - RhinoMath.ZeroTolerance));
        Assert.Contains(paths.Vertices, point => Math.Abs(point.Z - dome.Center.Z) <= RhinoMath.ZeroTolerance);
        using Mesh covered = await RhinoHost.RunAsync(paths.ToMesh());
        Assert.True(covered.IsValidWithLog(out string log), log);
        Assert.Equal(paths.Faces.Count, covered.Faces.Count);
    }

    [Fact]
    public async Task InvalidDomeIsRefusedBeforeSamplingTheYear() {
        SunSite site = SunSite.Validated(GeoCoordinate.From(0d, 0d).ThrowIfFail(), UnitsNet.Angle.FromDegrees(Quantities.Exact(0d)), Offset.Zero, None).ThrowIfFail();
        await Expect.FailReasonAsync(SunPaths.Of(site, 2024, new Sphere(Point3d.Origin, 0d)).OnMainThread, RhinoReason.Invalid);
    }
}
