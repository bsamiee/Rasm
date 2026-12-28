using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CameraViewImaging {
    extension(CameraView view) {
        public Fin<Camera> Imaging {
            get {
                CameraView metric = view.In(LengthUnit.Meters);
                Rectangle3d sheet = metric.SheetAt(1d);
                Vector2 center = new((float)sheet.X.Mid, (float)sheet.Y.Mid);
                Vector2 size = new((float)sheet.X.Length, (float)sheet.Y.Length);
                return from toWorld in metric.Map(CoordinateSystem.Camera, CoordinateSystem.World)
                       from extent in PixelExtent.Validated(metric.Pixels.Width, metric.Pixels.Height)
                       let signs = Vector2.CopySign(Vector2.One, size)
                       from window in ViewWindow.Validated(center * signs, size * signs)
                       let lens = metric.Pose.Lens is CameraLens.Parallel ? (Projection)new Projection.Orthographic(extent, window) : new Projection.Rectilinear(extent, window)
                       from focus in metric.Blur.Filter(static blur => blur.Mode is ViewInfoFocalBlurModes.Manual)
                           .Traverse(blur => metric.Pose.Lens.Focal(metric.Window.Aspect)
                               .Bind(focal => focal.Traverse(length => new LensFocus { FocalLength = length, Distance = UnitsNet.Length.FromMeters(blur.Distance), FNumber = (float)blur.Aperture }.On(lens).Focusing).As()))
                           .As().Map(static found => found.Bind(static value => value))
                       let basis = MemoryMarshal.Cast<float, Matrix4x4>(toWorld.ToFloatArray(rowDominant: false))[0]
                       select new Camera(Matrix4x4.CreateScale(signs.X, signs.Y, 1f) * basis, lens, focus);
            }
        }
    }
}
