#if !WINDOWS
using System.Drawing;
using System.Globalization;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Drawing;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class MetalTests(Fixtures fixtures) {

    [Fact]
    public async Task TheNearMeshOccludesTheFarMeshInColorAndDepth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size initial = new(240, 180);
        BoundingBox bounds = new(-5, -5, -1, 5, 5, 3);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(MetalTests), DefinedViewportProjection.Top, initial)
            from near in use(static () => Colored(new Interval(0, 4), 2, Color.Red))
            from far in use(static () => Colored(new Interval(-4, 4), 0, Color.Blue))
            from zoomed in Calls.Accepted(() => view.MainViewport.ZoomBoundingBox(bounds))
            from included in HostEvent.Of<CalculateBoundingBoxEventArgs>(h => DisplayPipeline.CalculateBoundingBox += h, h => DisplayPipeline.CalculateBoundingBox -= h, mainThread: true)
                .Choose(args => Conversions.Present(args.RhinoDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, args))
                .Subscribe(args => args.IncludeBoundingBox(bounds))
            from first in Capture(view, near, far, initial, 1)
            from lowered in Calls.Accepted(() => near.Transform(Transform.Translation(0, -4, 1)))
            from receded in Calls.Accepted(() => far.Transform(Transform.Translation(0, 0, -1)))
            from second in Capture(view, near, far, new Size(260, 200), -1)
            select unit));

        static Mesh Colored(Interval extent, double depth, Color color) {
            Mesh mesh = Mesh.CreateFromPlane(new Plane(new Point3d(0, 0, depth), Vector3d.ZAxis), extent, extent, 1, 1);
            mesh.VertexColors.CreateMonotoneMesh(color);
            return mesh;
        }

        IO<Unit> Capture(RhinoView view, Mesh near, Mesh far, Size pixels, int nearY) {
            Rectangle region = new(70, 25, 120, 110);
            DepthSource.Drawn source = new(new ViewportTarget.Serial(view.RuntimeSerialNumber), Some(pixels), Some(region));
            Func<DisplayPipeline, Fin<Unit>> draw = new DrawState { DepthTesting = false, DepthWriting = false }.Around(
                new DrawState { DepthTesting = true, DepthWriting = true }.Around(pipeline => {
                    pipeline.DrawMeshFalseColors(near);
                    pipeline.DrawMeshFalseColors(far);
                    return unit;
                }));
            return (
                from samples in atomIO(Seq<(Point2d Pixel, bool Front)>())
                from drawing in HostEvent.Of<DrawEventArgs>(h => DisplayPipeline.PostDrawObjects += h, h => DisplayPipeline.PostDrawObjects -= h, mainThread: true)
                    .Choose(args => Conversions.Present(args.RhinoDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && args.Display.FrameSize == pixels, args))
                    .Subscribe(args => {
                        _ = draw(args.Display).ThrowIfFail();
                        using RhinoViewport port = args.Viewport;
                        samples.Swap(_ => Seq((port.WorldToClient(new Point3d(0.25, nearY, 0)), true),
                            (port.WorldToClient(new Point3d(-2, 1, 0)), false), (port.WorldToClient(new Point3d(0.25, -nearY, 0)), false)));
                    })
                from captured in DepthReading.Read(doc, source, reading =>
                    from color in reading.Picture
                    from depths in reading.Depths
                    from range in reading.Range
                    from compared in IO.lift(() => {
                        Bitmap bitmap = Assert.Single(color.ToSeq());
                        (int _, double minimum, double maximum) = Assert.Single(range.ToSeq());
                        Assert.Equal(pixels, bitmap.Size);
                        Assert.Equal((region.Width, region.Height), (depths.Width, depths.Height));
                        Assert.InRange(minimum, 0d, 1d);
                        Assert.InRange(maximum, 0d, 1d);
                        Assert.True(minimum < maximum);
                        Assert.NotEmpty(samples.Value);
                        Assert.All(samples.Value, sample => {
                            int x = (int)sample.Pixel.X;
                            int y = (int)sample.Pixel.Y;
                            Assert.True(region.Contains(x, y), string.Create(CultureInfo.InvariantCulture, $"Sample {sample.Pixel} outside {region}"));
                            Color pixel = bitmap.GetPixel(x, y);
                            Assert.Equal(sample.Front ? 1 : -1, Math.Sign(pixel.R - pixel.B));
                            Assert.Equal(sample.Front ? minimum : maximum, depths.Span[y - region.Top, x - region.Left], precision: 5);
                        });
                    })
                    select unit)
                select unit).Bracket();
        }
    }
}

#endif
