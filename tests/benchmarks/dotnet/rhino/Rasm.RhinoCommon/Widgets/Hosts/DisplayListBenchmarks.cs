using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;

namespace Rasm.RhinoCommon.Benchmarks.Widgets.Hosts;

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class DisplayListBenchmarks {
    private EnvIO? _scope;
    private ShownWidget? _shown;
    private IO<Unit>? _refresh;

    [Params(64, 256, 1_024, 4_096)]
    public int Segments { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Widget lines = new(toSeq(new DeterministicLcg(352u).Generate(Segments, static (rng, index) => {
            (double length, DeterministicLcg next) = rng.NextRange(1d, 4d);
            return (new WidgetPart(new Primitive.Path(new ScalarPoint(index, 0d, 0d), new ScalarPoint(index, length, 0d))), next);
        }).Items)) { Output = true };
        ((_shown, _refresh), _scope) = RhinoBenchHost.OpenSession(
            from native in RhinoBenchHost.Native
            from document in Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), RhinoProcess.Closed)
            let source = StateSource.Held(unit)
            from store in Scopes.Acquired(Store.Open(source, RhinoQuantities.Of(document)))
            from snapshot in store.Now
            from units in DocumentUnits.Read(document)
            let state = new WidgetState<Unit>(snapshot, source.Write, document, units, None)
            let overlay = new WidgetSource<Unit>.State(source, new Residence.Overlay { Document = Some(document) }) { Together = store.Together }
            from hosted in DisplayList.Open(overlay, document, IO.pure((lines, state)))
            select hosted);
        try {
            Validate();
        } catch {
            _ = RhinoBenchHost.OnMainThread(_scope.Dispose);
            throw;
        }
    }

    [Benchmark]
    public Unit RefreshUnchanged() => RhinoBenchHost.Run(DigestValidator.Required(_refresh));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _ = RhinoBenchHost.OnMainThread(() => _scope?.Dispose());
        }
    }

    private void Validate() {
        _ = RefreshUnchanged();
        BoundingBox bounds = RhinoBenchHost.Run(DigestValidator.Required(_shown).Bounds);
        DigestValidator.Require(nameof(RefreshUnchanged), bounds.IsValid && bounds.Contains(Point3d.Origin) && bounds.Contains(new Point3d(Segments - 1, 1d, 0d)));
    }
}
