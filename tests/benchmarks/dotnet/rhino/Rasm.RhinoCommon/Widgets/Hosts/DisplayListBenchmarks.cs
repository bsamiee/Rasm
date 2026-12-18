using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Typography;

namespace Rasm.RhinoCommon.Benchmarks.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DragFrameRegime {
    ValuesOnly = 0,
    ShapeChanged = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record BaySlot(double Offset);

internal sealed record BaySpan(Seq<BaySlot> Slots);

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Widgets", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class DisplayListBenchmarks {
    private const double MarkerElevation = 20d;
    private const double DragShift = 6d;

    private RhinoBenchHost.Scope? _scope;
    private WidgetPeer<BaySpan>? _peer;
    private ShownWidget? _shown;
    private Store<BaySpan>? _store;
    private double[] _poseA = [];
    private double[] _poseB = [];
    private BoundingBox _boundsA;
    private BoundingBox _boundsB;
    private bool _toSecond;

    [Params(4, 16, 64, 256)]
    public int Grips { get; init; }

    [ParamsAllValues]
    public DragFrameRegime Regime { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ImmutableArray<double> initialOffsets = new DeterministicLcg(352u).Generate(Grips, static (rng, _) => rng.NextRange(1d, 2.5d)).Items;
        _poseA = [.. initialOffsets];
        _poseB = [.. initialOffsets];
        _poseB[0] = _poseA[0] + DragShift;
        BaySpan initial = new(toSeq(_poseA).Map(static offset => new BaySlot(offset)).Strict());
        _scope = RhinoBenchHost.OpenSession(Cancellation,
            DisplayBenchHarness.InDocument(document =>
                from source in IO.lift(() => StateSource.Held(initial))
                from store in Scopes.Acquired(Store.Open(source, RhinoQuantities.Of(document)))
                from shaping in Scopes.Acquired(IO.lift(static () => new Shaping()))
                let history = new WidgetHistory()
                let drawn = new WidgetSource<BaySpan>.State(source, new WidgetHost.Drawn(document)) { Together = store.Together }
                let defined =
                    from snapshot in store.Now
                    from units in DocumentUnits.Read(document)
                    let state = new WidgetState<BaySpan>(snapshot, source.Write, document, units, None, None, None, history, shaping)
                    select (Build(state), state)
                from prepared in Scopes.Serialized<(WidgetPeer<BaySpan> Peer, ShownWidget Shown)>(serialize =>
                    from scope in IO.env
                    let pictures = Atom(Seq<CameraPicture>())
                    let readiness = Atom(HashMap<CameraPicture.FrameKey, bool>())
                    let peer = new WidgetPeer<BaySpan>(drawn, document, defined, pictures, readiness, unitIO, serialize, scope)
                    from shown in peer.Added
                    select ((peer, shown), unitIO))
                select (prepared.Peer, prepared.Shown, store)),
            (prepared, cancellation) => {
                (_peer, _shown, _store) = prepared;
                _toSecond = true;
                _ = Drag(cancellation);
                _boundsB = CurrentBounds(_poseB[0], cancellation);
                _ = Drag(cancellation);
                _boundsA = CurrentBounds(_poseA[0], cancellation);
                DigestValidator.Require(nameof(Drag), _boundsA.IsValid && _boundsB.IsValid
                    && double.Abs(_boundsB.Max.Y - _boundsA.Max.Y - DragShift) <= 1e-3d);
            }).Scope;
    }

    [Benchmark]
    public Unit Drag() => Drag(Cancellation);

    private Unit Drag(CancellationToken cancellation) {
        double value = _toSecond ? _poseB[0] : _poseA[0];
        _toSecond = !_toSecond;
        WidgetPeer<BaySpan> peer = DigestValidator.Required(_peer);
        unsafe {
            uint component = 0u;
            rhino_display_event moved = new() {
                kind = rhino_display_event_kind.moved,
                values = &value,
                value_count = 1u,
                held = component,
                parts = &component,
                part_count = 1u,
            };
            rhino_status status = RhinoBenchHost.Run(peer.On(moved), cancellation);
            DigestValidator.Require(nameof(Drag), status is rhino_status.done);
        }

        return RhinoBenchHost.Run(peer.Refreshed, cancellation);
    }

    [GlobalCleanup]
    public void Verify()
        => RhinoBenchHost.CloseSession(ref _scope, IO.lift(environment => {
            ValidateCurrent(environment.Token);
            _ = Drag(environment.Token);
            ValidateCurrent(environment.Token);
            return unit;
        }));

    private Widget Build(WidgetState<BaySpan> state) {
        Seq<Bound<double>> bounds = state
            .Each(static span => span.Slots, static (_, slots) => new BaySpan(slots))
            .Map(static slot => slot.Of(static item => item.Offset).Within(0d, 10d))
            .Strict();
        Widget handles = Monoid.combine(bounds.Map(static (bound, index) => (Widget)Handles.Along(bound, new Ray3d(new Point3d(index * 4d, 0d, 0d), Vector3d.YAxis))));
        double end = (Grips - 1) * 4d;
        double elevation = MarkerElevation + state.Value.Slots[0].Offset;
        WidgetPart marker = Regime switch {
            DragFrameRegime.ValuesOnly => new WidgetPart(new Primitive.Path(
                new ScalarPoint(0d, MarkerElevation, 0d), new ScalarPoint(end, MarkerElevation, 0d))) {
                Motions = [new Motion.Translate(bounds[0], Plane.WorldXY, Axes.Y)],
            },
            DragFrameRegime.ShapeChanged => new WidgetPart(new Primitive.Path(new Point3d(0d, elevation, 0d), new Point3d(end, elevation, 0d))),
        };
        return handles + marker;
    }

    private void ValidateCurrent(CancellationToken cancellation) {
        (double expectedOffset, BoundingBox expectedBounds) = _toSecond ? (_poseA[0], _boundsA) : (_poseB[0], _boundsB);
        BoundingBox actual = CurrentBounds(expectedOffset, cancellation);
        DigestValidator.Require(nameof(Drag), actual.IsValid
            && actual.Min.DistanceTo(expectedBounds.Min) <= 1e-3d
            && actual.Max.DistanceTo(expectedBounds.Max) <= 1e-3d);
    }

    private BoundingBox CurrentBounds(double expectedOffset, CancellationToken cancellation) {
        Snapshot<BaySpan> snapshot = RhinoBenchHost.Run(DigestValidator.Required(_store).Now, cancellation);
        DigestValidator.Require(nameof(Drag), !snapshot.Targets.IsEmpty
            && double.Abs(snapshot.Targets[0].Slots[0].Offset - expectedOffset) <= 1e-9d);
        ShownWidget shown = DigestValidator.Required(_shown);
        DigestValidator.Require(nameof(Drag), shown.IsPresented);
        return RhinoBenchHost.Run(shown.Bounds, cancellation);
    }
}
