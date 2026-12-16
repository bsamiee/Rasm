using System.Drawing;
using CsCheck;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Render;
using UnitsNet;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

public sealed class RenderSunPathAndFramingTests {

    [Fact]
    public async Task AnnualPathsCloseWhenAlwaysLitAndClipAtBothSeasonalHorizonCrossings() {
        SunSite site = SunSite.Validated(GeoCoordinate.From(50d, 0d).ThrowIfFail(), Angle.FromDegrees(Quantities.Exact(90d)), Offset.Zero, None).ThrowIfFail();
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
        SunSite site = SunSite.Validated(GeoCoordinate.From(0d, 0d).ThrowIfFail(), Angle.FromDegrees(Quantities.Exact(0d)), Offset.Zero, None).ThrowIfFail();
        await Expect.FailReasonAsync(SunPaths.Of(site, 2024, new Sphere(Point3d.Origin, 0d)).OnMainThread, RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(false, true, true)]
    [InlineData(true, false, true)]
    [InlineData(true, true, false)]
    public Task AHiddenSafeFrameCannotSilentlyRenderTheFullImage(bool enabled, bool action, bool title)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() { Enabled = enabled, ActionFrameOn = action, TitleFrameOn = title };
            Size extent = new(800, 400);
            Assert.All(new (RenderRegion Guide, bool Visible)[] { (new RenderRegion.Action(), action), (new RenderRegion.Title(), title) },
                row => Assert.Equal(enabled && row.Visible, row.Guide.Of(extent, frame).Match(
                    Succ: static _ => true,
                    Fail: static error => {
                        Assert.Equal(Some(RhinoReason.Missing), error.Single<Fault<RhinoReason>>().Reason);
                        return false;
                    })));
        }).OnMainThread);

    [Fact]
    public Task LinkedGuidesKeepEqualFractionsAcrossAxesAndUnlinkedGuidesKeepIndependentInsets()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using SafeFrame frame = new() {
                Enabled = true, ActionFrameOn = true, TitleFrameOn = true,
                ActionFrameLinked = false, ActionFrameXScale = 0.5d, ActionFrameYScale = 0.25d,
                TitleFrameLinked = false, TitleFrameXScale = 0.75d, TitleFrameYScale = 0.125d,
            };
            Gen.Int[1, 512].Select(Gen.Int[1, 512], Gen.Bool).Sample((width, height, linked) => {
                Size size = new(16 * width, 16 * height);
                frame.ActionFrameLinked = linked;
                frame.TitleFrameLinked = linked;
                Rectangle action = new RenderRegion.Action().Of(size, frame).ThrowIfFail();
                Rectangle title = new RenderRegion.Title().Of(size, frame).ThrowIfFail();

                Assert.All(new[] { action, title }, area => {
                    Assert.Equal(size.Width, area.Left + area.Right);
                    Assert.Equal(size.Height, area.Top + area.Bottom);
                });
                Assert.Equal(size.Width, action.Width * 2);
                Assert.Equal(size.Width * 3, title.Width * 4);
                Assert.Equal(size.Height, action.Height * (linked ? 2 : 4));
                Assert.Equal(size.Height * (linked ? 3 : 1), title.Height * (linked ? 4 : 8));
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
}
