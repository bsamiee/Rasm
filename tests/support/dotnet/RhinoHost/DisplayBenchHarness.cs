using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Host;

internal static class DisplayBenchHarness {
    internal static IO<T> InDocument<T>(Func<RhinoDoc, IO<T>> prepare)
        => Prepared(RhinoBenchHost.Native, _ => Prepared(
            Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), RhinoProcess.Closed), prepare)).OnMainThread;

    internal static IO<T> InViewport<T>(
        RhinoDoc doc, string title, Size size, Func<RhinoView, IO<T>> prepare,
        Guid? mode = null, Option<BoundingBox> bounds = default, DefinedViewportProjection projection = DefinedViewportProjection.Perspective)
        => Prepared(RhinoProcess.Floating(doc, title, projection, size),
            view => Configured(view, title, mode, bounds) >> prepare(view)).OnMainThread;

    private static IO<T> Prepared<A, T>(IO<A> opened, Func<A, IO<T>> prepare)
        => from parent in IO.env
           from scopes in Scopes.Acquired(IO.lift(() => (Resource: parent.LocalResources, Payload: parent.LocalResources)),
               static scopes => IO.lift(scopes.Payload.DisposeResources)
                   .Ensuring(IO.lift(scopes.Resource.DisposeResources)).OnMainThread)
           from resource in opened.Scoped(Some(scopes.Resource))
           from prepared in prepare(resource).Scoped(Some(scopes.Payload))
           select prepared;

    private static IO<Unit> Configured(RhinoView view, string title, Guid? mode, Option<BoundingBox> bounds)
        => (from viewport in IO.lift(() => view.MainViewport)
            from changed in (mode is Guid id
                ? use(IO.lift(() => DisplayModeDescription.GetDisplayMode(id)
                    ?? throw new InvalidOperationException($"Rhino display mode '{id}' could not be resolved.")))
                    .Bind(description => IO.lift(() => ignore(viewport.DisplayMode = description))).Bracket()
                : unitIO)
            from zoomed in bounds.Traverse(box => IO.lift(() => box.IsValid && viewport.ZoomBoundingBox(box)
                ? unit
                : throw new InvalidOperationException($"Viewport '{title}' could not zoom to bounds {box}."))).As()
            from drawn in IO.lift(view.Redraw)
            select unit).Bracket().OnMainThread;

    internal static IO<double> WarmUp(RhinoView view, int frames = 24, double angleRadians = 0.03)
        => IO.lift(() => view.SpeedTest(
            frames > 0 ? frames : throw new ArgumentOutOfRangeException(nameof(frames)),
            freezeDrawList: false, direction: 0,
            angleRadians is > 0d and < double.PositiveInfinity ? angleRadians : throw new ArgumentOutOfRangeException(nameof(angleRadians)))).OnMainThread;

    internal sealed class OverlayFrames {
        private sealed record Request(TaskCompletionSource<Unit> Completed, Point3d Camera);

        private readonly RhinoView _view;
        private readonly uint _document;
        private readonly Guid _viewport;
        private Request? _pending;

        private OverlayFrames(RhinoView view) {
            _view = view;
            _document = view.Document?.RuntimeSerialNumber ?? throw new InvalidOperationException("The viewport has no owning document.");
            _viewport = view.MainViewport.Id;
        }

        internal static IO<OverlayFrames> Observe(RhinoView view)
            => Scopes.Acquired(IO.lift(() => {
                OverlayFrames frames = new(view);
                DisplayPipeline.DrawOverlay += frames.Painted;
                return frames;
            }), static frames => IO.lift(() => DisplayPipeline.DrawOverlay -= frames.Painted).OnMainThread).OnMainThread;

        internal IO<Unit> Redrawn(Point3d target, Func<Point3d, Point3d> locate, TimeSpan timeout)
            => IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
                .Bind(completed =>
                    (IO.lift(() => {
                        RhinoViewport viewport = _view.MainViewport;
                        Request request = new(completed, locate(viewport.CameraLocation));
                        _ = Interlocked.CompareExchange(ref _pending, request, null) is null
                            ? unit
                            : throw new InvalidOperationException($"Viewport '{_viewport}' already has a pending overlay redraw.");
                        viewport.SetCameraLocations(target, request.Camera);
                        _view.Redraw();
                    }).OnMainThread >>
                     Session.Waited(cancellation => completed.Task.WaitAsync(timeout, cancellation), nameof(DisplayPipeline.DrawOverlay)))
                    .Ensuring(IO.lift(() => {
                        if (Volatile.Read(ref _pending) is { } pending && ReferenceEquals(pending.Completed, completed))
                            _ = Interlocked.CompareExchange(ref _pending, null, pending);
                    }).OnMainThread));

        private void Painted(object? sender, DrawEventArgs args)
            => ignore(Volatile.Read(ref _pending) is { } request
                && args.RhinoDoc?.RuntimeSerialNumber == _document
                && args.Display is { IsPrinting: false, IsInViewCapture: false }
                && args.Viewport is { } viewport
                && viewport.Id == _viewport
                && viewport.ParentView?.RuntimeSerialNumber == _view.RuntimeSerialNumber
                && viewport.CameraLocation.EpsilonEquals(request.Camera, RhinoMath.ZeroTolerance)
                && request.Completed.TrySetResult(unit));
    }

    internal static IO<Unit> Audited(RhinoDoc doc, string phase, IO<Unit> verify)
        => Calls.Each(Seq(verify,
                IO.lift(() => RhinoProcess.Audit(doc)).OnMainThread.Map(audit => audit.Valid
                    ? unit
                    : throw new InvalidOperationException($"RhinoDoc.Audit failed {phase}:{Environment.NewLine}{audit.Log}")),
                RhinoFaults.Current.Checked(phase, Console.Error.WriteLine)))
            .Map(unit);
}
