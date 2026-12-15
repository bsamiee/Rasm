using System.Drawing;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RenderSunPathAndFramingTests {

    // --- [SUN_PATHS]

    [Fact]
    public async Task AnnualPathsCloseWhenAlwaysLitAndClipAtBothSeasonalHorizonCrossings() {
        SunSite site = SunSite.Validated(GeoCoordinate.From(50d, 0d).ThrowIfFail(), Angle.FromDegrees(Quantities.Exact(90d)), Offset.Zero, None).ThrowIfFail();
        Sphere dome = new(new Point3d(11d, -7d, 3d), 12d);
        SunPaths paths = await RhinoHost.RunAsync(SunPaths.Of(site, 2024, dome).OnMainThread);

        Assert.Equal(24, paths.Analemmas.Count);
        Assert.Empty(paths.Analemmas[LocalTime.Midnight]);
        Seq<Point3d> noon = Assert.Single(paths.Analemmas[new LocalTime(12, 0)]);
        Assert.Equal(367, noon.Count);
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

    // --- [FRAMING]

    [Theory]
    [InlineData(false, true, true, false, false)]
    [InlineData(true, false, true, false, true)]
    [InlineData(true, true, false, true, false)]
    [InlineData(true, true, true, true, true)]
    public async Task BothMasterAndIndividualGuideVisibilityAreRequired(bool enabled, bool actionOn, bool titleOn, bool expectedAction, bool expectedTitle) {
        (bool action, bool title) = await RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() { Enabled = enabled, ActionFrameOn = actionOn, TitleFrameOn = titleOn };
            Size size = new(800, 400);
            return (new RenderRegion.Action().Of(size, frame).IsSucc, new RenderRegion.Title().Of(size, frame).IsSucc);
        }).OnMainThread);
        Assert.Equal((expectedAction, expectedTitle), (action, title));
    }

    [Theory]
    [InlineData(false, 200, 150, 400, 100, 100, 175, 600, 50)]
    [InlineData(true, 200, 100, 400, 200, 100, 50, 600, 300)]
    public async Task SafeFrameInsetsAreCenteredAndLinkedScalesUseTheHorizontalFraction(
        bool linked, int ax, int ay, int aw, int ah, int tx, int ty, int tw, int th) {
        (Option<Rectangle> action, Option<Rectangle> title) = await RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() {
                Enabled = true, ActionFrameOn = true, TitleFrameOn = true,
                ActionFrameLinked = false, ActionFrameXScale = 0.5d, ActionFrameYScale = 0.25d,
                TitleFrameLinked = false, TitleFrameXScale = 0.75d, TitleFrameYScale = 0.125d,
            };
            Size size = new(800, 400);
            frame.ActionFrameLinked = linked;
            frame.TitleFrameLinked = linked;
            return (new RenderRegion.Action().Of(size, frame).ToOption(), new RenderRegion.Title().Of(size, frame).ToOption());
        }).OnMainThread);

        Assert.Equal(Some(new Rectangle(ax, ay, aw, ah)), action);
        Assert.Equal(Some(new Rectangle(tx, ty, tw, th)), title);
    }
}
