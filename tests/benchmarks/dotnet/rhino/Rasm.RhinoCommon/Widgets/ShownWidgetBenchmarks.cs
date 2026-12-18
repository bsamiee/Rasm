using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ControlBay(double Span);

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class ShownWidgetBenchmarks {
    private EnvIO? _documentScope;
    private EnvIO? _widgetsScope;
    private RhinoDoc? _document;
    private IO<Seq<BoundingBox>>? _bounds;
    private IO<Unit>? _redraw;
    private ulong _expectedBounds;

    [Params(4, 16, 64, 256)]
    public int Widgets { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (RhinoDoc document, _documentScope) = RhinoBenchHost.OpenSession(
            RhinoBenchHost.Native >> Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), RhinoProcess.Closed));
        _document = document;
        try {
            SceneSummary scene = RhinoBenchHost.OnMainThread(() =>
                DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 128, BrepCount: 16, MeshResolution: 32)));
            RhinoView view = DisplayBenchHarness.OpenViewport(
                document, new ViewportSpec(nameof(ShownWidgetBenchmarks), new Size(1_280, 720), ViewportDisplayMode.Shaded), scene.Bounds);
            uint serial = RhinoBenchHost.OnMainThread(() => view.RuntimeSerialNumber);
            _ = DisplayBenchHarness.WarmUp(view);
            ulong bare = Captured(view);
            int columns = (int)double.Ceiling(double.Sqrt(Widgets));
            double width = scene.Bounds.Max.X - scene.Bounds.Min.X;
            double depth = scene.Bounds.Max.Y - scene.Bounds.Min.Y;
            (Seq<ShownWidget> shown, _widgetsScope) = RhinoBenchHost.OpenSession(toSeq(Range(0, Widgets)).MapM(index => {
                Point3d origin = new(
                    scene.Bounds.Min.X + (index % columns + 0.5d) / columns * width,
                    scene.Bounds.Min.Y + (index / columns + 0.5d) / columns * depth,
                    scene.Bounds.Max.Z);
                return new WidgetDefinition<ControlBay>(state => ((Widget)Handles.Along(
                        state.Of(static bay => bay.Span).Within(0d, 10d),
                        new Ray3d(origin, Vector3d.ZAxis))) with { Output = true })
                    .Show(new WidgetSource<ControlBay>.State(
                        StateSource.Held(new ControlBay(1d + index % 5)),
                        new WidgetHost.Overlay {
                            Document = Some(document),
                            View = new ViewScope.One(new ViewportTarget.Serial(serial)),
                        }));
            }));
            DigestValidator.Require(nameof(Bounds), shown.Count == Widgets && shown.ForAll(static widget => widget.Unserved is WidgetNeeds.None));
            _bounds = shown.MapM(static widget => widget.Bounds).OnMainThread;
            _ = RhinoBenchHost.OnMainThread(view.RedrawOverlays);
            DigestValidator.Require(nameof(Bounds), Captured(view) != bare);
            _expectedBounds = BoundsDigest();
            _ = RhinoBenchHost.OnMainThread(view.Redraw);
            DigestValidator.RequireEqual(nameof(Bounds), _expectedBounds, BoundsDigest());
            _redraw = RhinoBenchHost.OnMainThread(() => ForegroundDraw(document, view));
        } catch {
            CloseScopes();
            throw;
        }
    }

    [Benchmark]
    public Seq<BoundingBox> Bounds() => RhinoBenchHost.Run(DigestValidator.Required(_bounds));

    [Benchmark]
    public Unit RedrawToForeground() => RhinoBenchHost.Run(DigestValidator.Required(_redraw));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Bounds), _expectedBounds, BoundsDigest());
            _ = DisplayBenchHarness.RequireCleanAudit(DigestValidator.Required(_document), nameof(Bounds));
        } finally {
            CloseScopes();
        }
    }

    private ulong BoundsDigest() {
        Seq<BoundingBox> boxes = Bounds();
        DigestValidator.Require(nameof(Bounds), boxes.ToImmutableHashSet().Count == Widgets && boxes.ForAll(static box => box.IsValid));
        return DigestValidator.RequireNonZeroDigest(nameof(Bounds), DigestValidator.HashSpan(boxes.AsSpan()));
    }

    private static IO<Unit> ForegroundDraw(RhinoDoc document, RhinoView view) {
        RhinoViewport viewport = view.MainViewport;
        Guid id = viewport.Id;
        uint serial = document.RuntimeSerialNumber;
        Point3d target = viewport.CameraTarget;
        Point3d opening = viewport.CameraLocation;
        Point3d shifted = Transform.Rotation(RhinoMath.ToRadians(1d), viewport.CameraUp, target) * opening;
        DigestValidator.Require(nameof(RedrawToForeground), !opening.EpsilonEquals(shifted, RhinoMath.ZeroTolerance));
        return (from drawn in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
                from requested in (from location in IO.lift(() => viewport.CameraLocation.EpsilonEquals(opening, RhinoMath.ZeroTolerance) ? shifted : opening)
                                   from observing in Scopes.Acquired(IO.lift(() => {
                                       EventHandler<DrawEventArgs> handler = (_, args) => ignore(
                                           args.RhinoDoc?.RuntimeSerialNumber == serial && args.Viewport.Id == id
                                           && !args.Display.IsPrinting && !args.Display.IsInViewCapture
                                           && args.Viewport.CameraLocation.EpsilonEquals(location, RhinoMath.ZeroTolerance)
                                           && drawn.TrySetResult(unit));
                                       DisplayPipeline.DrawForeground += handler;
                                       return handler;
                                   }), static handler => IO.lift(() => DisplayPipeline.DrawForeground -= handler).OnMainThread)
                                   from redrawn in IO.lift(() => {
                                       viewport.SetCameraLocations(target, location);
                                       view.Redraw();
                                   })
                                   select unit).OnMainThread
                from observed in Session.Waited(cancellation => drawn.Task.WaitAsync(TimeSpan.FromSeconds(2d), TimeProvider.System, cancellation))
                select observed).Bracket();
    }

    private static ulong Captured(RhinoView view)
        => RhinoBenchHost.OnMainThread(() => {
            using Bitmap capture = view.CaptureToBitmap() ?? throw new InvalidDataException("The viewport capture is empty.");
            return DigestValidator.HashSpan([.. from y in Enumerable.Range(0, capture.Height)
                                                      from x in Enumerable.Range(0, capture.Width)
                                                      select capture.GetPixel(x, y).ToArgb()]);
        });

    private void CloseScopes() {
        _ = Optional(Interlocked.Exchange(ref _widgetsScope, value: null)).Map(static widgets => RhinoBenchHost.OnMainThread(widgets.Dispose));
        _ = Optional(Interlocked.Exchange(ref _documentScope, value: null)).Map(static document => RhinoBenchHost.OnMainThread(document.Dispose));
    }
}
