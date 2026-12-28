using System.Drawing;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderedView(IRenderedFrame Frame, RhinoDoc Document, CameraView Camera) {
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<Rectangle> Window { get; init; }

    internal static IO<RenderedView> Of(RhinoDoc doc, RenderJob job, RenderSession session)
        => from camera in session.Camera
           from previous in IO.lift(job.PreviousCamera.Traverse(view => session.Reframe(view, camera)).As())
           select new RenderedView(session.Frame, doc, camera) { Time = job.Time, PreviousCamera = previous, Window = Some(session.DataWindow) };
}
