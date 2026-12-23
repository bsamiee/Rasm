using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CameraLoop { Once, Repeat, PingPong }

public sealed record CameraPlaybackOptions(double FramesPerSecond) {
    public required TimeProvider Clock { get; init; }

    public CameraLoop Loop { get; init; }

    public int StartFrame { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CameraPlayer {
    private const double MaximumFrameRate = (double)TimeSpan.TicksPerSecond / TimeSpan.TicksPerMillisecond;

    public static IO<Unit> Show(RhinoDoc doc, ViewportTarget target, CameraView camera, bool record = true)
        => Viewports.With(doc, target, row =>
            from shown in IO.lift(() => Fitted(doc, row, camera).Bind(view => Apply(doc, row, view, record)))
            from redraw in IO.lift(row.View.Redraw)
            select unit).OnMainThread;

    public static IO<Unit> Preview(RhinoDoc doc, ViewportTarget target, CameraTrack track, CameraPlaybackOptions playback,
        Func<int, IO<Unit>>? presented = null)
        => from valid in IO.lift(Fault.Unless(playback.FramesPerSecond is >= 1d and <= MaximumFrameRate
               && playback.StartFrame >= 0 && playback.StartFrame < track.Count, RhinoReason.OutOfRange, playback))
           from previewed in Viewports.With(doc, target, row => Preview(doc, row, track, playback, presented)).OnMainThread
           select unit;

    private static IO<Unit> Preview(RhinoDoc doc, ViewportRef row, CameraTrack track, CameraPlaybackOptions playback,
        Func<int, IO<Unit>>? presented)
        => (from valid in IO.lift(Available(row))
            let id = row.Viewport.Id
            let serial = row.View.RuntimeSerialNumber
            from info in use(() => new ViewInfo(row.Viewport))
            from opening in use(() => new ViewportInfo(row.Viewport) { TargetPoint = row.Viewport.CameraTarget })
            let focus = FocalBlur.Of(info)
            from dynamicView in use(() => new RhinoViewDynamicChange(row.View))
            from current in IO.lift(() => Atom((Index: -1, Counter: row.Viewport.ChangeCounter)))
            from started in IO.lift(playback.Clock.GetTimestamp)
            let elapsed = IO.lift(() => playback.Clock.GetElapsedTime(started).TotalSeconds * playback.FramesPerSecond)
            let tick = from previous in current.ValueIO
                       from now in elapsed
                       let step = double.Floor(now) + playback.StartFrame
                       let index = Index(step, track.Count, playback.Loop)
                       let active = Owns(doc, row, serial, id, previous.Counter)
                           && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && doc.Views.ActiveView?.ActiveViewportID == id
                       from shown in active && index != previous.Index
                           ? IO.lift(() => track.Frame(index).Bind(view => Fitted(doc, row, view))
                               .Bind(view => Apply(doc, row, view with { Blur = view.Blur || Some(focus) }, record: false))
                               .Map(_ => {
                                   uint counter = row.Viewport.ChangeCounter;
                                   return ignore(current.Swap(_ => (index, counter)));
                               })).Bind(_ => presented?.Invoke(index) ?? unitIO) >> IO.lift(row.View.Redraw)
                           : unitIO
                       select active && (playback.Loop is not CameraLoop.Once || step < track.Count)
            let wait = elapsed.Bind(now => Session.Waited(token =>
                Task.Delay(TimeSpan.FromSeconds((double.Floor(now) + 1d - now) / playback.FramesPerSecond), playback.Clock, token).ToUnit()))
            let restore = from previous in current.ValueIO
                          from restored in when(previous.Index >= 0 && Owns(doc, row, serial, id, previous.Counter),
                              IO.lift(() => Applied(doc, row, opening, record: false))
                                  >> IO.lift(() => CameraView.Focus(row.Viewport, focus))
                                  >> IO.lift(row.View.Redraw)).As()
                          select unit
            from ended in tick.OnMainThread.Bind(next => when(next,
                (wait >> tick.OnMainThread).RepeatUntil(static live => !live).Map(unit)).As())
                .Ensuring(restore.OnMainThread)
            select unit).Bracket();

    private static int Index(double step, int count, CameraLoop loop)
        => (count, loop) switch {
            (1, _) => 0,
            (_, CameraLoop.Repeat) => int.CreateTruncating(step % count),
            (_, CameraLoop.PingPong) => count - 1 - int.CreateTruncating(double.Abs(step % (2d * (count - 1)) - (count - 1))),
            (_, CameraLoop.Once) => int.Min(int.CreateSaturating(step), count - 1),
        };

    private static bool Owns(RhinoDoc doc, ViewportRef row, uint serial, Guid id, uint counter)
        => !doc.IsClosing && RhinoView.FromRuntimeSerialNumber(serial) is not null && row.Viewport.Id == id
           && row.Viewport.ChangeCounter == counter && !row.ProjectionLocked;

    private static Fin<Unit> Available(ViewportRef row)
        => Fault.Unless(row.View is not RhinoPageView && !row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Id);

    private static Fin<CameraView> Fitted(RhinoDoc doc, ViewportRef row, CameraView camera)
        => camera.In(Viewports.Units(doc, row.Viewport)).Sized(row.Viewport.Size);

    internal static Fin<Unit> Apply(RhinoDoc doc, ViewportRef row, CameraView view, bool record)
        => Available(row).Bind(_ => {
            using ViewportInfo projection = new(row.Viewport);
            return view.Projected(projection).Bind(_ => Applied(doc, row, projection, record))
                .Map(_ => view.Blur.Iter(blur => CameraView.Focus(row.Viewport, blur)));
        });

    private static unsafe Fin<Unit> Applied(RhinoDoc doc, ViewportRef row, ViewportInfo projection, bool record)
        => Native.Available
            ? HostNative.rhino_viewport_camera_set(doc.RuntimeSerialNumber, row.Viewport.Id, (void*)Interop.NativeNonConstPointer(projection), record)
                .ToFin(row.Viewport.Id, unit)
            : CameraPose.Applied(row.Viewport, projection, record);
}
