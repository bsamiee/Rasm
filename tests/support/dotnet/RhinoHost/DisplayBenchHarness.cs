using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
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
        => Scopes.Acquired(
                (from scope in IO.env
                 from resource in opened
                 from prepared in Scopes.Owned(prepare(resource))
                 select (scope.Resources, Prepared: prepared)).BracketFail(),
                static held => Calls.Each(Seq(held.Prepared.Release, IO.lift(held.Resources.Dispose))).Map(unit).OnMainThread)
            .Map(static held => held.Prepared.Value);

    private static IO<Unit> Configured(RhinoView view, string title, Guid? mode, Option<BoundingBox> bounds)
        => (from viewport in use(() => view.MainViewport)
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

    internal static IO<Unit> Redrawn(RhinoView view, Func<RhinoViewport, Func<RhinoViewport, bool>> prepare, TimeSpan timeout)
        => (from signal in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
            from requested in (from request in IO.lift(() => {
                                   using RhinoViewport viewport = view.MainViewport;
                                   return (viewport.Id, Matches: prepare(viewport));
                               })
                               let document = view.Document?.RuntimeSerialNumber
                                   ?? throw new InvalidOperationException("The viewport has no owning document.")
                               from observed in Scopes.Acquired(IO.lift(() => {
                                   bool Matches(DrawEventArgs args) {
                                       using RhinoViewport candidate = args.Viewport;
                                       return candidate.Id == request.Id && request.Matches(candidate);
                                   }

                                   EventHandler<DrawEventArgs> handler = (_, args) => ignore(args.RhinoDoc?.RuntimeSerialNumber == document
                                       && args.Display is { IsPrinting: false, IsInViewCapture: false }
                                       && Matches(args) && signal.TrySetResult(unit));
                                   DisplayPipeline.DrawForeground += handler;
                                   return handler;
                               }), static handler => IO.lift(() => DisplayPipeline.DrawForeground -= handler).OnMainThread)
                               from redrawn in IO.lift(view.Redraw)
                               select unit).OnMainThread
            from drawn in Session.Waited(cancellation => signal.Task.WaitAsync(timeout, cancellation))
            select drawn).Bracket();

    internal static IO<Unit> Audited(RhinoDoc doc, string phase, IO<Unit> verify)
        => Calls.Each(Seq(verify,
                IO.lift(() => RhinoProcess.Audit(doc)).OnMainThread.Map(audit => audit.Valid
                    ? unit
                    : throw new InvalidOperationException($"RhinoDoc.Audit failed {phase}:{Environment.NewLine}{audit.Log}")),
                RhinoFaults.Current.Checked(phase, Console.Error.WriteLine)))
            .Map(unit);

    internal static void Verify(ref EnvIO? scope, IO<Unit>? verify)
        => Optional(Interlocked.Exchange(ref scope, value: null))
            .Iter(held => RhinoBenchHost.Run(Calls.Each(Seq(
                IO.lift(() => verify ?? throw new InvalidOperationException("The display benchmark has no validation.")).Flatten(),
                IO.lift(held.Dispose).OnMainThread)).Map(unit)));
}
