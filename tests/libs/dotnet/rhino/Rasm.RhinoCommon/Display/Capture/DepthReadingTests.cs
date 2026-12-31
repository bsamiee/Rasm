using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Documents.Views;
using Rhino;
using Xunit;
#if !WINDOWS
using Rasm.RhinoCommon.Display.Cameras;
using Rhino.Display;
#endif

namespace Rasm.RhinoCommon.Tests.Display.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DepthReadingTests(Fixtures fixtures) {
#if !WINDOWS
    private static readonly Rectangle s_crop = new(5, 10, 130, 90);
#endif

    [Theory]
    [InlineData(false, Traits = [nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX)])]
#if !WINDOWS
    [InlineData(true)]
#endif
    public async Task PixelsOffCenterLocateTheVisibleSurfaceThoughTheSlabBehindWasAddedLast(bool cropped) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in SteppedScene.Shown(doc, new Size(460, 320))
            let port = view.ActiveViewport
            let points = Seq(SteppedScene.OnBlock, SteppedScene.OnSlab)
            let pixels = points.Map(port.WorldToClient).Map(static at => new System.Drawing.Point((int)at.X, (int)at.Y)).Strict()
            let crop = Rectangle.FromLTRB(pixels[1].X - 2, pixels[0].Y - 2, pixels[0].X + 3, pixels[1].Y + 3)
            let target = ViewportTarget.Of(view)
            from read in DepthReading.Read(doc, cropped ? new DepthSource.View(target, Some(port.Size), Some(crop)) { IncludeColor = true } : new DepthSource.View(target), reading =>
                IO.lift(() => reading.Samples(pixels)).Map(hits => (Hits: hits.Somes().Strict(), Picture: reading.Picture.Map(static drawn => drawn.Size))))
            from located in IO.lift(() => {
                Assert.Equal(cropped ? Some(port.Size) : None, read.Picture);
                Assert.Equal(points.Count, read.Hits.Count);
                Assert.All(read.Hits, (hit, index) => {
                    Point2d screen = port.WorldToClient(hit.World);
                    Assert.Equal(points[index].Z, hit.World.Z, doc.ModelAbsoluteTolerance);
                    Assert.Equal(pixels[index].X, screen.X, 1d);
                    Assert.Equal(pixels[index].Y, screen.Y, 1d);
                });
            }).OnMainThread
            select unit));
    }

#if !WINDOWS
    [Fact]
    public Task AComputedSceneGivesEachPixelItsPlaceItsObjectAndAShadeFromWhiteNearestToBlack() {
        Seq<System.Drawing.Point> pixels = [new(130, 55), new(70, 95), new(10, 55)];
        return RhinoHost.RunAsync(Computed(reading =>
            from hits in IO.lift(() => reading.Samples(pixels))
            from gray in use(IO.lift(reading.Grayscale))
            from compared in IO.lift(() => {
                Assert.All([(At: new Point3d(3.05d, 1.95d, 4d), Depth: 16d), (At: new Point3d(-2.95d, -2.05d, 1d), Depth: 19d)], (seen, index) => {
                    (double depth, Point3d world) = Assert.Single(hits[index].ToSeq());
                    Assert.Equal(seen.Depth, depth, ModelGrid.Model.Absolute);
                    RhinoHost.PointsClose(seen.At, world, ModelGrid.Model.Absolute);
                });
                Assert.True(hits[2].IsNone);
                Assert.Equal(Some(Seq(73u, 19u)), reading.Ids.Map(grid => pixels.Take(2).Map(pixel => grid.Span[pixel.Y - s_crop.Y, pixel.X - s_crop.X]).Strict()));
                Assert.Equal([Color.White.ToArgb(), Color.Black.ToArgb(), Color.Black.ToArgb()], pixels.Map(pixel => gray.GetPixel(pixel.X - s_crop.X, pixel.Y - s_crop.Y).ToArgb()));
            })
            select unit));
    }

    [Fact]
    public async Task ACroppedReadRejectsTheFirstPixelOutsideTheCropEvenInsideTheFrame() {
        System.Drawing.Point outside = new(s_crop.Right, s_crop.Top);

        Fault<RhinoReason> refusal = await Expect.FailReasonAsync(
            Computed(reading => IO.lift(() => reading.Samples(s_crop.Location, outside, System.Drawing.Point.Empty))), RhinoReason.OutOfRange);

        Assert.Equal(Some(1), refusal.Index);
        Assert.Equal(outside, refusal.Subject);
    }

    private static IO<T> Computed<T>(Func<DepthReading, IO<T>> read) {
        CameraView plan = new(new Plane(new Point3d(0, 0, 20), Vector3d.XAxis, Vector3d.YAxis), Point3d.Origin, new CameraLens.Parallel(7.5d),
            new FrustumWindow(-10d, 10d, -7.5d, 7.5d, 1d, 30d), new Size(200, 150), default);
        return RhinoHost.Native(
            from solids in SteppedScene.Solids
            from projection in use(IO.lift(() => plan.Projection()))
            from value in DepthReading.Read(new DepthSource.Computed(projection, [(73u, solids.Block, None), (19u, solids.Slab, None)], plan.Pixels) {
                Region = Some(s_crop), Facing = CullFaceMode.DrawFrontFaces, Workers = Some(2),
            }, read)
            select value);
    }
#endif
}
