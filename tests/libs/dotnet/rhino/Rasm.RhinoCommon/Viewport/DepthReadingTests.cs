using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#if !WINDOWS
using Rasm.RhinoCommon.Documents;
#endif
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DepthReadingTests(Fixtures fixtures) {
    public enum Source { Captured, Drawn, Cropped, Computed }

    [Theory]
    [InlineData(Source.Captured, Traits = [nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX)])]
#if !WINDOWS
    [InlineData(Source.Drawn, Traits = [nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX)])]
    [InlineData(Source.Cropped)]
    [InlineData(Source.Computed)]
#endif
    public async Task OffCenterPixelsLocateTheVisibleSurfaceEvenWhenTheBackSlabWasAddedLast(Source source) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Point3d front = new(3, 2, 4);
        Point3d back = new(-3, -2, 1);
        BoundingBox extent = new(new Point3d(-8, -6, 0), new Point3d(8, 6, 4));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from block in use(static () => Brep.CreateFromBox(new BoundingBox(new Point3d(1, 1, 2), new Point3d(5, 3, 4))))
            from slab in use(static () => Brep.CreateFromBox(new BoundingBox(new Point3d(-8, -6, 0), new Point3d(8, 6, 1))))
            from view in RhinoHost.View(doc, nameof(DepthReadingTests), DefinedViewportProjection.Top, new Size(460, 320))
            let port = view.ActiveViewport
            from shaded in use(Calls.Of(static () => DisplayModeDescription.GetDisplayMode(DisplayModeDescription.ShadedId)))
            from drawn in IO.lift(() => {
                Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(block));
                Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(slab));
                port.DisplayMode = shaded;
                port.ConstructionGridVisible = false;
                port.ConstructionAxesVisible = false;
                port.WorldAxesVisible = false;
                Assert.True(port.ZoomBoundingBox(extent));
                view.Redraw();
            })
            from settled in MainLoop.Turn
            let size = source is Source.Drawn ? view.DisplayPipeline.FrameSize : port.Size
            let target = new ViewportTarget.Serial(view.RuntimeSerialNumber)
            from projection in use(() => new ViewportInfo(port) { ScreenPort = new Rectangle(System.Drawing.Point.Empty, size) })
            let points = Seq(front, back)
            let pixels = points.Map(port.WorldToClient).Map(at => new System.Drawing.Point(
                (int)Math.Round(at.X * size.Width / port.Size.Width, MidpointRounding.ToEven),
                (int)Math.Round(at.Y * size.Height / port.Size.Height, MidpointRounding.ToEven))).Strict()
            let crop = Rectangle.FromLTRB(pixels[1].X - 2, pixels[0].Y - 2, pixels[0].X + 3, pixels[1].Y + 3)
            let input = source switch {
                Source.Captured => (DepthSource)new DepthSource.Captured(target, []),
                Source.Drawn => new DepthSource.Drawn(target),
                Source.Cropped => new DepthSource.Drawn(target, Some(size), Some(crop)),
                Source.Computed => new DepthSource.Computed(projection, [new DepthObject(73, block), new DepthObject(19, slab)], size) { Workers = Some(2) },
            }
            from samples in DepthReading.Read(doc, input, reading =>
                from hits in reading.Samples(pixels)
                from ids in reading.Ids
                from visible in IO.lift(() => {
                    Assert.Equal(source is Source.Computed, ids.IsSome);
                    ids.Iter(grid => {
                        Assert.Equal(73u, grid.Span[pixels[0].Y, pixels[0].X]);
                        Assert.Equal(19u, grid.Span[pixels[1].Y, pixels[1].X]);
                    });
                })
                select hits)
            from located in IO.lift(() => {
                Assert.Equal(pixels, samples.Map(static hit => hit.Pixel));
                Assert.All(samples, (hit, index) => {
                    Assert.Equal(points[index].Z, hit.World.Z, doc.ModelAbsoluteTolerance);
                    Point2d screen = port.WorldToClient(hit.World);
                    Assert.Equal(hit.Pixel.X, screen.X * size.Width / port.Size.Width, 1d);
                    Assert.Equal(hit.Pixel.Y, screen.Y * size.Height / port.Size.Height, 1d);
                });
            }).OnMainThread
            select unit));
    }

#if !WINDOWS
    [Fact]
    public async Task DepthShadingMakesTheNearestSurfaceWhiteAndDistinguishesDistantHitsFromEmptySpace() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(DepthReadingTests), DefinedViewportProjection.Top, new Size(320, 240))
            let port = view.MainViewport
            from near in use(static () => Brep.CreateFromBox(new BoundingBox(-5, -2, 1, -1, 2, 4)))
            from far in use(static () => Brep.CreateFromBox(new BoundingBox(1, -2, 0, 5, 2, 1)))
            from zoomed in IO.lift(() => Assert.True(port.ZoomBoundingBox(new BoundingBox(-7, -4, 0, 7, 4, 4))))
            from projection in use(() => new ViewportInfo(port))
            let pixels = Seq(-3, 3, 0).Map(x => port.WorldToClient(new Point3d(x, 0, 0)))
                .Map(static at => new System.Drawing.Point((int)at.X, (int)at.Y)).Strict()
            let scene = new DepthSource.Computed(projection, [new DepthObject(1, near), new DepthObject(2, far)], port.Size) { Workers = Some(3) }
            from observed in DepthReading.Read(doc, scene, reading =>
                from samples in reading.Samples(pixels)
                from gray in use(reading.Grayscale)
                from shaded in IO.lift(() => {
                    Assert.Equal(Seq(a: true, b: true, c: false), samples.Map(static row => row.World.IsValid));
                    Assert.Equal(Seq(Color.White.ToArgb(), Color.Black.ToArgb(), Color.Black.ToArgb()),
                        pixels.Map(pixel => gray.GetPixel(pixel.X, pixel.Y).ToArgb()));
                })
                select unit)
            select unit));
    }

    [Fact]
    public async Task ACroppedReadRejectsTheFirstPixelOutsideTheCropEvenInsideTheFrame() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Rectangle crop = new(22, 41, 80, 37);
        System.Drawing.Point outside = new(crop.Right, crop.Top);
        Fault<RhinoReason> refusal = await Expect.FailReasonAsync(RhinoHost.Native(
            DepthReading.Read(doc, new DepthSource.Drawn(new ViewportTarget.Active(), Some(new Size(300, 200)), Some(crop)),
                reading => reading.Samples([crop.Location, outside, System.Drawing.Point.Empty]))), RhinoReason.OutOfRange);

        Assert.Equal(Some(1), refusal.Index);
        Assert.Equal(outside, refusal.Subject);
    }
#endif
}
