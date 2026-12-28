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
public sealed class DrawStateTests(Fixtures fixtures) {
    [Fact]
    public async Task TheNearMeshOccludesTheFarMeshInColorAndDepth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size initial = new(240, 180);
        BoundingBox bounds = new(-5, -5, -1, 5, 5, 3);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(DrawStateTests), DefinedViewportProjection.Top, initial)
            from near in use(static () => Colored(new Interval(0, 4), 2, Color.Red))
            from far in use(static () => Colored(new Interval(-4, 4), 0, Color.Blue))
            from zoomed in Calls.Accepted(() => view.MainViewport.ZoomBoundingBox(bounds))
            from included in HostEvent.Of<CalculateBoundingBoxEventArgs>(h => DisplayPipeline.CalculateBoundingBox += h, h => DisplayPipeline.CalculateBoundingBox -= h)
                .Choose(args => Conversions.Present(args.RhinoDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, args))
                .Subscribe(args => args.IncludeBoundingBox(bounds))
            from first in Captured(view, near, far, initial, nearY: 1, gap: 2d)
            from lowered in Calls.Accepted(() => near.Transform(Transform.Translation(0, -4, 1)))
            from receded in Calls.Accepted(() => far.Transform(Transform.Translation(0, 0, -1)))
            from second in Captured(view, near, far, new Size(260, 200), nearY: -1, gap: 4d)
            select unit));

        static Mesh Colored(Interval extent, double height, Color color) {
            Mesh mesh = Mesh.CreateFromPlane(new Plane(new Point3d(0, 0, height), Vector3d.ZAxis), extent, extent, 1, 1);
            mesh.VertexColors.CreateMonotoneMesh(color);
            return mesh;
        }

        IO<Unit> Captured(RhinoView view, Mesh near, Mesh far, Size pixels, int nearY, double gap) {
            Rectangle region = new(70, 25, 120, 110);
            DepthSource.Drawn source = new(ViewportTarget.Of(view), Some(pixels), Some(region)) { IncludeColor = true };
            Func<DisplayPipeline, Fin<Unit>> draw = new DrawState { DepthTesting = false, DepthWriting = false }.Around(
                new DrawState { DepthTesting = true, DepthWriting = true }.Around(pipeline => {
                    pipeline.DrawMeshFalseColors(near);
                    pipeline.DrawMeshFalseColors(far);
                    return unit;
                }));
            return (
                from samples in atomIO(Seq<(Point2d Pixel, bool Front)>())
                from drawing in HostEvent.Of<DrawEventArgs>(h => DisplayPipeline.PostDrawObjects += h, h => DisplayPipeline.PostDrawObjects -= h)
                    .Choose(args => Conversions.Present(args.RhinoDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && args.Display.FrameSize == pixels, args))
                    .Subscribe(args => {
                        _ = draw(args.Display).ThrowIfFail();
                        using RhinoViewport port = args.Viewport;
                        samples.Swap(_ => Seq((port.WorldToClient(new Point3d(0.25, nearY, 0)), true),
                            (port.WorldToClient(new Point3d(-2, 1, 0)), false), (port.WorldToClient(new Point3d(0.25, -nearY, 0)), false)));
                    })
                from compared in DepthReading.Read(doc, source, reading => IO.lift(() => {
                    Bitmap bitmap = Assert.Single(reading.Picture.ToSeq());
                    (double nearest, double farthest) = Assert.Single(reading.Range.ToSeq());
                    Assert.Equal(pixels, bitmap.Size);
                    Assert.Equal((region.Width, region.Height), (reading.Depths.Width, reading.Depths.Height));
                    Assert.Equal(gap, farthest - nearest, doc.ModelAbsoluteTolerance);
                    Assert.NotEmpty(samples.Value);
                    Assert.All(samples.Value, sample => {
                        int x = (int)sample.Pixel.X;
                        int y = (int)sample.Pixel.Y;
                        Assert.True(region.Contains(x, y), string.Create(CultureInfo.InvariantCulture, $"Sample {sample.Pixel} outside {region}"));
                        Color pixel = bitmap.GetPixel(x, y);
                        Assert.Equal(sample.Front ? 1 : -1, Math.Sign(pixel.R - pixel.B));
                        Assert.Equal(sample.Front ? nearest : farthest, reading.Depths.Span[y - region.Top, x - region.Left], doc.ModelAbsoluteTolerance);
                    });
                }))
                select unit).Bracket();
        }
    }
}
#endif
