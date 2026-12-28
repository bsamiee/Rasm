using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameDrawing {
    extension(DisplayPipeline pipeline) {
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
