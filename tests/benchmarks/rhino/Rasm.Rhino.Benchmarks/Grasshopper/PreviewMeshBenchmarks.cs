using System.Drawing;
using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Standard;
using Rasm.Benchmarks.Harness;
using Rasm.Grasshopper.Doc;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.Display;

namespace Rasm.Rhino.Benchmarks.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Grasshopper", "Interface")]
public class PreviewMeshBenchmarks {

    // --- [FIXTURES]

    private Grasshopper2.Doc.Document? _document;
    private RhinoDoc? _rhino;
    private RhinoView? _view;
    private MeshParameter? _parameter;
    private EnvIO? _scope;
    private Mesh[] _meshes = [];
    private long _draws;
    private bool _prepared;

    [Params(1_000, 10_000)]
    public int Primitives { get; init; }

    [GlobalSetup]
    public void PreparePreview() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        RhinoDoc rhino = RhinoBenchHost.OpenDocument();
        _rhino = rhino;
        Grasshopper2.Doc.Document document = RhinoBenchHost.OnUiThread(static () => Grasshopper2.Doc.Document.NewInertDocument());
        _document = document;
        _meshes = [.. Enumerable.Range(0, Primitives).Select(Triangle)];
        MeshParameter parameter = RhinoBenchHost.Run(DocumentEdits.Add(document, new MeshParameter { Display = ObjectDisplay.Visible }));
        _parameter = parameter;
        parameter.PersistentDataWeak = Garden.TreeFromList(_meshes);
        Solution solution = RhinoBenchHost.Run(Solutions.Run(document, SolutionMode.Headless));
        DigestValidator.Require("Rhino.GH2.PreviewCacheReady", SpinWait.SpinUntil(() => parameter.DisplayCache is { HasFaces: true } cache && cache.Solution == solution.Id, TimeSpan.FromSeconds(30)));
        BoundingBox bounds = _meshes.Aggregate(BoundingBox.Empty, static (box, mesh) => BoundingBox.Union(box, mesh.GetBoundingBox(accurate: true)));
        RhinoView view = DisplayBenchHarness.OpenViewport(rhino, new ViewportSpec("GH2BenchPreview", new Size(1_920, 1_080), ViewportDisplayMode.Shaded), bounds);
        _view = view;
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run((Grasshopper2BenchPlugIn.BindNativeSession() >> Conduits.Enable(new ConduitDefinition([
            ConduitChannel.PostDrawObjects(args => {
                if (parameter.DisplayCache is not { HasFaces: true } cache)
                    return;
                cache.DrawFaces(args.Display, document.Display.Guises);
                Interlocked.Increment(ref _draws);
            }),
        ]) {
            Binding = new ConduitBinding.Bound(rhino, IterableNE.create<ViewportSet>(new ViewportSet.One(new ViewportTarget.Id(view.MainViewport.Id))), Exclusive: true),
        }, new RedrawPolicy.Silent())).OnUiThread().Scoped(_scope));
        PushPreviewMeshes();
        VerifyPreview();
        _prepared = true;
        _draws = 0;
    }

    [GlobalCleanup]
    public void ClosePreview() {
        try {
            if (_prepared)
                VerifyPreview();
            if (_rhino is not null)
                _ = DisplayBenchHarness.RequireCleanAudit(_rhino, "after GH2 preview push");
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => {
                _scope?.Dispose();
                _document?.Close();
                foreach (Mesh mesh in _meshes)
                    mesh.Dispose();
            });
            if (_rhino is not null)
                _ = RhinoBenchHost.CloseDocument(_rhino);
        }
    }

    // --- [BENCHMARKS]

    [Benchmark]
    public void PushPreviewMeshes() => RhinoBenchHost.OnUiThread(() => {
        MeshParameter parameter = Conversions.Required(_parameter).ThrowIfFail();
        Grasshopper2.Doc.Document document = Conversions.Required(_document).ThrowIfFail();
        RhinoView view = Conversions.Required(_view).ThrowIfFail();
        parameter.UpdateDisplay(parameter.State.Data, document.Display.CurrentRuleSet, CancellationToken.None);
        view.Redraw();
    });

    // --- [ORACLES]

    private void VerifyPreview() {
        DigestValidator.Require("Rhino.GH2.PreviewMeshCount", _parameter?.State.Data.Tree().ItemCount == Primitives);
        DigestValidator.Require("Rhino.GH2.PreviewCache", _parameter?.DisplayCache is { HasFaces: true, Clipping.IsValid: true });
        DigestValidator.Require("Rhino.GH2.PreviewDraws", _draws > 0);
    }

    // --- [GENERATORS]

    private static Mesh Triangle(int index) {
        (int x, int y) = int.DivRem(index, 100);
        Mesh mesh = new();
        _ = mesh.Vertices.Add(x, y, 0d);
        _ = mesh.Vertices.Add(x + 0.8d, y, 0d);
        _ = mesh.Vertices.Add(x, y + 0.8d, 0.1d);
        _ = mesh.Faces.AddFace(0, 1, 2);
        _ = mesh.Normals.ComputeNormals();
        return mesh;
    }
}
