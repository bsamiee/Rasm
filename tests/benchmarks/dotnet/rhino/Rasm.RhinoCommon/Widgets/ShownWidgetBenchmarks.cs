using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RedrawScope {
    Overlays = 0,
    FullView = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ControlBay(double Span);

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class ShownWidgetBenchmarks {
    private EnvIO? _documentScope;
    private EnvIO? _widgetsScope;
    private RhinoDoc? _document;
    private Seq<ShownWidget> _shown;
    private Action? _redraw;
    private ulong _expectedBounds;

    [Params(4, 16, 64, 256)]
    public int Widgets { get; init; }

    [ParamsAllValues]
    public RedrawScope Scope { get; init; }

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
            int columns = (int)double.Ceiling(double.Sqrt(Widgets));
            double width = scene.Bounds.Max.X - scene.Bounds.Min.X;
            double depth = scene.Bounds.Max.Y - scene.Bounds.Min.Y;
            (_shown, _widgetsScope) = RhinoBenchHost.OpenSession(toSeq(Range(0, Widgets)).MapM(index => {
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
            _redraw = Scope switch {
                RedrawScope.Overlays => view.RedrawOverlays,
                RedrawScope.FullView => view.Redraw,
            };
            _ = DisplayBenchHarness.WarmUp(view);
            _ = Redraw();
            _expectedBounds = BoundsDigest();
        } catch {
            CloseScopes();
            throw;
        }
    }

    [Benchmark]
    public Unit Redraw() => RhinoBenchHost.OnMainThread(DigestValidator.Required(_redraw));

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Redraw();
            DigestValidator.RequireEqual(nameof(Redraw), _expectedBounds, BoundsDigest());
            _ = DisplayBenchHarness.RequireCleanAudit(DigestValidator.Required(_document), nameof(Redraw));
        } finally {
            CloseScopes();
        }
    }

    private ulong BoundsDigest() {
        DigestValidator.Require(nameof(Redraw), _shown.Count == Widgets && _shown.ForAll(static widget => widget.Unserved is WidgetNeeds.None));
        BoundingBox[] boxes = [.. RhinoBenchHost.Run(_shown.MapM(static widget => widget.Bounds))];
        DigestValidator.Require(nameof(Redraw), System.Array.TrueForAll(boxes, static box => box.IsValid));
        return DigestValidator.RequireNonZeroDigest(nameof(Redraw), DigestValidator.HashSpan<BoundingBox>(boxes));
    }

    private void CloseScopes() {
        _ = Optional(Interlocked.Exchange(ref _widgetsScope, value: null)).Map(static widgets => RhinoBenchHost.OnMainThread(widgets.Dispose));
        _ = Optional(Interlocked.Exchange(ref _documentScope, value: null)).Map(static document => RhinoBenchHost.OnMainThread(document.Dispose));
    }
}
