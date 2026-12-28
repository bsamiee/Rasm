#if !WINDOWS
using System.Drawing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Modes;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class LightingTests(Fixtures fixtures) {
    [Fact]
    public async Task DisablingLightingAffectsOnlyTheMeshInsideTheDrawingScope() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(LightingTests), DefinedViewportProjection.Top, new Size(480, 240))
            from first in use(static () => Mesh.CreateFromSphere(new Sphere(new Point3d(-6, 0, 0), 2.5), 48, 32))
            from middle in use(static () => Mesh.CreateFromSphere(new Sphere(Point3d.Origin, 2.5), 48, 32))
            from last in use(static () => Mesh.CreateFromSphere(new Sphere(new Point3d(6, 0, 0), 2.5), 48, 32))
            from material in use(static () => new DisplayMaterial(Color.White))
            let port = view.ActiveViewport
            let bounds = new BoundingBox(new Point3d(-9, -4, -3), new Point3d(9, 4, 3))
            from zoomed in IO.lift(() => {
                using DisplayModeDescription mode = DisplayModeDescription.GetDisplayMode(DisplayModeDescription.ShadedId);
                port.DisplayMode = mode;
                Assert.True(port.ZoomBoundingBox(bounds));
            })
            let conduit = new ViewConduit {
                Binding = new ConduitBinding(doc, new ViewportSet.One(new ViewportTarget.Serial(view.RuntimeSerialNumber))),
                CalculateBoundingBox = [args => args.IncludeBoundingBox(bounds)],
                PostDrawObjects = [new(args => {
                    args.Display.DrawMeshShaded(first, material);
                    ignore(new DrawState { Lights = Seq<Light>() }.Around(unlit => {
                        unlit.DrawMeshShaded(middle, material);
                        return unit;
                    })(args.Display).ThrowIfFail());
                    args.Display.DrawMeshShaded(last, material);
                })],
            }
            from enabled in conduit.Enable(new Redraw.Silent())
            from rendered in IO.lift(() => {
                using Bitmap image = view.CaptureToBitmap(port.Size, grid: false, worldAxes: false, cplaneAxes: false);
                double[] contrast = [.. new[] { -6d, 0d, 6d }.Select(center => {
                    float[] light = [.. Enumerable.Range(-4, 9)
                        .Select(step => port.WorldToClient(new Point3d(center + step * 0.45, step * 0.2, 0)))
                        .Select(point => image.GetPixel((int)point.X, (int)point.Y).GetBrightness())];
                    return light.Max() - light.Min();
                })];
                Assert.True(contrast[0] > contrast[1] && contrast[2] > contrast[1], string.Join(", ", contrast));
            })
            select unit));
    }
}
#endif
