using System.Drawing;
using CsCheck;
using NodaTime;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Render;
using UnitsNet;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

public sealed class RenderSunPathAndFramingTests {
    [Theory]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NaN)]
    [InlineData(0d)]
    [InlineData(-1d)]
    public Task APlaybackRateMustBeFiniteAndAdvanceTime(double rate)
        => RhinoHost.RunAsync(IO.lift(() => {
            SunWindow study = SunWindow.Season(new LocalDate(2024, 2, 28), new LocalDate(2024, 3, 1),
                new LocalTime(12, 0), Period.FromDays(1)).ThrowIfFail();
            Expect.FailedReason(RenderMoment.Of(study, rate), RhinoReason.OutOfRange);
        }).OnMainThread);

    [Fact]
    public Task AStudySteppingAcrossLeapDayKeepsFrameNumbersAndPlaybackTimeIndependentOfCalendarTime()
        => RhinoHost.RunAsync(IO.lift(static () => {
            LocalDate start = new(2024, 2, 27);
            LocalTime noon = new(12, 0);
            SunWindow window = SunWindow.Season(start, new LocalDate(2024, 3, 3), noon, Period.FromDays(2)).ThrowIfFail();
            Seq<RenderMoment> shots = RenderMoment.Of(window, 2d).ThrowIfFail();

            Assert.Equal(Seq(start.At(noon), new LocalDate(2024, 2, 29).At(noon), new LocalDate(2024, 3, 2).At(noon)), window.Frames);
            Assert.Equal(Seq(0, 1, 2).Map(static index => Some(SequenceNumber.From(index).ThrowIfFail())), shots.Map(static shot => shot.Number));
            Assert.Equal(Seq(0, 500, 1000).Map(static ms => Some(NodaTime.Duration.FromMilliseconds(ms))), shots.Map(static shot => shot.Time));
        }).OnMainThread);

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
    [InlineData(true, false)]
    [InlineData(false, false)]
    [InlineData(true, true)]
    [InlineData(false, true)]
    public Task ARegionRequiresBothTheMasterSwitchAndItsOwnGuide(bool title, bool enabled)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() { Enabled = enabled, ActionFrameOn = !enabled || title, TitleFrameOn = !enabled || !title };
            RenderRegion guide = title ? new RenderRegion.Title() : new RenderRegion.Action();
            Expect.FailedReason(guide.Of(new System.Drawing.Size(800, 400), frame), RhinoReason.Missing);
        }).OnMainThread);

    [Fact]
    public Task LinkedGuidesKeepEqualFractionsAcrossAxesAndUnlinkedGuidesKeepIndependentInsets()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Gen.Int[1, 512].Select(Gen.Int[1, 512], Gen.Bool).Sample(static (width, height, linked) => {
                using SafeFrame frame = new() {
                    Enabled = true, ActionFrameOn = true, TitleFrameOn = true,
                    ActionFrameLinked = false, ActionFrameXScale = 0.5d, ActionFrameYScale = 0.25d,
                    TitleFrameLinked = false, TitleFrameXScale = 0.75d, TitleFrameYScale = 0.125d,
                };
                System.Drawing.Size size = new(16 * width, 16 * height);
                frame.ActionFrameLinked = linked;
                frame.TitleFrameLinked = linked;
                Rectangle action = new RenderRegion.Action().Of(size, frame).ThrowIfFail();
                Rectangle title = new RenderRegion.Title().Of(size, frame).ThrowIfFail();

                Assert.All(Seq(action, title), area => {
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
            Expect.FailedReason(region.Of(new System.Drawing.Size(800, 400), frame), RhinoReason.OutOfRange);
        }).OnMainThread);
}
