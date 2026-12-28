using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameDrawing {
    extension(DisplayPipeline pipeline) {
        public unsafe bool IsCapturing {
            get {
                if (Native.Available) {
                    rhino_frame frame = default;
                    rhino_status status = HostNative.rhino_frame_read((void*)Interop.NativeNonConstPointer(pipeline), RhinoMath.ZeroTolerance, &frame, pass: null);
                    GC.KeepAlive(pipeline);
                    if (status is rhino_status.done)
                        return (frame.flags & (rhino_frame_flags.requires_complete_draw | rhino_frame_flags.printing | rhino_frame_flags.view_capture)) is not rhino_frame_flags.none;
                }

                return pipeline.IsPrinting || pipeline.IsInViewCapture;
            }
        }

        public Fin<Unit> DrawPattern(Seq<Mesh> meshes, GrasshopperDisplayMaterial material, Option<Color> fill = default) {
            Color diffuse = fill.IfNone(material.Diffuse);
            GrasshopperDisplayMaterial shaded = diffuse.ToArgb() == material.Diffuse.ToArgb() ? material : new GrasshopperDisplayMaterial(diffuse) {
                Striping = material.Striping,
                StripeWidth = material.StripeWidth,
                StripeContrast = material.StripeContrast,
                Stippling = material.Stippling,
                StipplingAmount = material.StipplingAmount,
                Desaturation = material.Desaturation,
                ShadeFalseColor = material.ShadeFalseColor,
            };
            return diffuse.A is 0 ? unit
                : new DrawState { DepthWriting = Conversions.Present(diffuse.A < byte.MaxValue, value: false) }.Around(active => {
                    active.DrawMeshesShaded(meshes, shaded);
                    return unit;
                })(pipeline);
        }

        public unsafe Fin<Unit> DrawNestedFrame(DrawFrameStages stages, Option<Guid> mode = default, int level = 1, bool active = false)
            => Try.lift(pipeline.Flush).Run().Bind(_ => Native.Sent(mode, id => Native.Value<Unit>(stages, _ => {
                rhino_frame_nested nested = new() { mode = id, channels = (uint)stages, level = level, active = active };
                return HostNative.rhino_frame_draw_nested((void*)Interop.NativeNonConstPointer(pipeline), &nested);
            }, pipeline)));

        public unsafe Fin<Unit> DrawCapturedFrame(ViewportInfo destination, bool refresh = true)
            => Try.lift(pipeline.Flush).Run().Bind(_ => Native.Value<Unit>(destination, _ => HostNative.rhino_frame_draw_captured(
                (void*)Interop.NativeNonConstPointer(pipeline), (void*)Interop.NativeNonConstPointer(destination), refresh), pipeline, destination));
    }
}
