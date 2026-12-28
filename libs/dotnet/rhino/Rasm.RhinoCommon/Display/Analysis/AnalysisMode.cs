using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnalysisChange(Seq<Guid> Changed, Seq<Guid> Unchanged, Seq<Guid> Unsupported, Seq<Guid> Missing);

public record AnalysisMode(Guid Id) {
    public static AnalysisMode<EdgeAnalysisSettingsState> Edge { get; } = new(
        VisualAnalysisMode.RhinoEdgeAnalysisModeId,
        EdgeAnalysisSettings.GetCurrentState,
        EdgeAnalysisSettings.UpdateFromState,
        static state => (state.ShowEdgeColor.ToArgb(), state.ShowEdges));

    public static AnalysisMode<ZebraAnalysisSettingsState> Zebra { get; } = new(
        VisualAnalysisMode.RhinoZebraStripeAnalysisModeId,
        ZebraAnalysisSettings.GetCurrentState,
        ZebraAnalysisSettings.UpdateFromState,
        static state => (state.VerticalStripes, state.ShowIsoCurves, state.StripeColor.ToArgb(), state.StripeThickness));

    public static AnalysisMode<CurvatureAnalysisSettingsState> CurvatureColor { get; } = new(
        VisualAnalysisMode.RhinoCurvatureColorAnalyisModeId,
        CurvatureAnalysisSettings.GetCurrentState,
        CurvatureAnalysisSettings.UpdateFromState,
        static state => (state.GaussRange, state.MeanRange, state.MinRadiusRange, state.MaxRadiusRange, state.Style, state.ShowIsoCurves));

    public static AnalysisMode<DraftAngleAnalysisSettingsState> DraftAngle { get; } = new(
        VisualAnalysisMode.RhinoDraftAngleAnalysisModeId,
        DraftAngleAnalysisSettings.GetCurrentState,
        DraftAngleAnalysisSettings.UpdateFromState,
        static state => (state.AngleRange, state.ShowIsoCurves, state.UpDirection));

    public static AnalysisMode<ThicknessAnalysisSettingsState> Thickness { get; } = new(
        VisualAnalysisMode.RhinoThicknessAnalysisModeId,
        static () => {
            ThicknessAnalysisSettingsState state = ThicknessAnalysisSettings.GetCurrentState();
            state.ShowIsoCurves = ThicknessAnalysisSettings.ShowIsoCurves;
            return state;
        },
        ThicknessAnalysisSettings.UpdateFromState,
        static state => (state.DistanceRange, state.ShowIsoCurves));

    public static AnalysisMode<EmapAnalysisSettingsState> EnvironmentMap { get; } = new(
        VisualAnalysisMode.RhinoEmapAnalysisModeId,
        EmapAnalysisSettings.GetCurrentState,
        static state => (EmapAnalysisSettings.FileName, EmapAnalysisSettings.BlendWithObjectColor, EmapAnalysisSettings.ShowIsoparams) =
            (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams),
        static state => (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams));

    public static AnalysisMode<DirectionAnalysisSettingsState> Direction { get; } = new(
        VisualAnalysisMode.RhinoDirectionAnalysisModeId,
        DirectionAnalysisSettings.GetCurrentState,
        static state => (DirectionAnalysisSettings.Direction, DirectionAnalysisSettings.U, DirectionAnalysisSettings.V, DirectionAnalysisSettings.Color) =
            (state.Direction, state.U, state.V, state.Color),
        static state => (state.Direction, state.U, state.V, state.Color.ToArgb()));

    public static AnalysisMode<EndAnalysisSettingsState> End { get; } = new(
        VisualAnalysisMode.RhinoEndAnalysisModeId,
        EndAnalysisSettings.GetCurrentState,
        static state => (EndAnalysisSettings.OpenStarts, EndAnalysisSettings.OpenEnds, EndAnalysisSettings.ClosedSeams, EndAnalysisSettings.PolycurveJoints, EndAnalysisSettings.Color) =
            (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color),
        static state => (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color.ToArgb()));

    public static AnalysisMode CurvatureGraph { get; } = new(VisualAnalysisMode.RhinoCurvatureGraphAnalysisModeId);
    public static AnalysisMode EdgeContinuity { get; } = new(VisualAnalysisMode.RhinoEdgeContinuityAlalysisModeId);

    public static IO<AnalysisMode> Register<TMode>() where TMode : VisualAnalysisMode, new()
        => Calls.Of(static () => VisualAnalysisMode.Register(typeof(TMode))).Map(static mode => new AnalysisMode(mode.Id)).OnMainThread;

    // --- [OBJECTS]

    public IO<AnalysisChange> Set(RhinoDoc doc, ObjectTarget target, Func<RhinoObject, bool> enabled, Redraw redraw)
        => (from mode in Calls.Of(() => VisualAnalysisMode.Find(Id))
            from found in target switch {
                ObjectTarget.Ids { Values: var ids } => IO.lift(() => ids.Distinct()
                    .Map(id => (Id: id, Object: Optional(doc.Objects.FindId(id)).Filter(static held => !held.IsDeleted))).Strict()),
                _ => target.In(doc).Map(static objects => toSeq(objects.DistinctBy(static obj => obj.Id)).Map(static obj => (obj.Id, Object: Some(obj))).Strict()),
            }
            let switched = IO.lift(() => found.Fold(new AnalysisChange([], [], [], []), (change, row) => row.Object.Match(
                Some: obj => (Wanted: enabled(obj), Shown: obj.InVisualAnalysisMode(mode)) switch {
                    var (wanted, shown) when wanted == shown => change with { Unchanged = change.Unchanged.Add(row.Id) },
                    var (wanted, _) when (!wanted || mode.ObjectSupportsAnalysisMode(obj)) && obj.EnableVisualAnalysisMode(mode, wanted)
                        => change with { Changed = change.Changed.Add(row.Id) },
                    _ => change with { Unsupported = change.Unsupported.Add(row.Id) },
                },
                None: () => change with { Missing = change.Missing.Add(row.Id) })))
            from drawn in redraw is Redraw.Suppressed ? Commits.Drawn(doc, redraw, switched)
                : switched.Bind(change => change.Changed.IsEmpty ? IO.pure(change) : Commits.Drawn(doc, redraw, IO.pure(change)))
            select drawn).OnMainThread;

    public IO<AnalysisChange> Enable(RhinoDoc doc, ObjectTarget target, Redraw redraw, Option<HostEvent<Unit>> changed = default)
        => (from document in IO.lift(() => doc.RuntimeSerialNumber)
            from switched in Scopes.Acquired(Set(doc, target, static _ => true, redraw),
                held => IO.lift(() => RhinoDoc.Live(document).Filter(_ => !held.Changed.IsEmpty))
                    .Bind(open => open.Traverse(live => Set(live, new ObjectTarget.Ids(held.Changed), static _ => false, redraw)).As().Map(unit)).OnMainThread.Uninterrupted)
            let shown = switched.Changed.ToFrozenSet()
            from kept in (DocumentEvents.ObjectReplaced.In(doc).Choose(args => Conversions.Present(shown.Contains(args.Added.Id), unit))
                    + DocumentEvents.ObjectUndeleted.In(doc).Choose(args => Conversions.Present(shown.Contains(args.ObjectId), unit)))
                .PerTurn().Within(_ => Set(doc, new ObjectTarget.Ids(switched.Changed), static _ => true, redraw).Map(unit))
            from followed in changed.Traverse(signal => signal.PerTurn().Within(_ => Commits.Drawn(doc, redraw, unitIO))).As()
            select switched).OnMainThread.BracketFail();

    public IO<Seq<Guid>> Active(RhinoDoc doc)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => IO.lift(() => ActiveObjects(doc, mode).Map(static obj => obj.Id).Strict())).OnMainThread;

    public IO<Seq<Guid>> Refresh(RhinoDoc doc, Redraw redraw)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, IO.lift(() => Calls.Each(
            ActiveObjects(doc, mode),
            (obj, index) => Fault.Unless(obj.EnableVisualAnalysisMode(mode, enable: false) && obj.EnableVisualAnalysisMode(mode, enable: true),
                RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))))).OnMainThread;

    public IO<Unit> AdjustMeshes(RhinoDoc doc) => Calls.Accepted(() => VisualAnalysisMode.AdjustAnalysisMeshes(doc, Id)).OnMainThread;

    private static Seq<RhinoObject> ActiveObjects(RhinoDoc doc, VisualAnalysisMode mode)
        => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, ReferenceObjects = true }))
            .Filter(obj => obj.InVisualAnalysisMode(mode))
            .Strict();
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    private sealed record Layer(Atom<TSettings> Shown, TSettings Applied, TSettings Prior);

    private readonly Func<TSettings, TSettings, bool> _same;
    private readonly Ref<Seq<Layer>> _layers = Ref(Seq<Layer>());

    public Preference<TSettings> Settings { get; }

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write, Func<TSettings, object> values) : base(id) {
        _same = (left, right) => values(left).Equals(values(right));
        Settings = Preference.Of(Calls.Of(read).OnMainThread, state => IO.lift(() => write(state)).OnMainThread);
    }

    public IO<Unit> Hold(Atom<TSettings> shown)
        => Scopes.Acquired(Written(shown, shown.Value, claim: true).Map(_ => shown), Released)
            .Bind(held => HostEvent.Of(held).Within(value => Written(held, value, claim: false)));

    private IO<Unit> Written(Atom<TSettings> shown, TSettings value, bool claim)
        => Settings.Read.Bind(live => {
            Seq<Layer> held = _layers.Value;
            Seq<Layer> active = held.Last.Exists(layer => _same(live, layer.Applied)) ? held : [];
            bool top = active.Last.Exists(layer => ReferenceEquals(layer.Shown, shown));
            return when(top || claim, (_same(live, value) ? IO.pure(live) : Settings.Write(value) >> Settings.Read)
                .Bind(applied => _layers.Exchange(_ => top
                    ? active.Init.Add(active[^1] with { Applied = applied })
                    : Without(active, shown).Add(new Layer(shown, applied, live))).Map(unit))).As();
        }).OnMainThread;

    private IO<Unit> Released(Atom<TSettings> shown)
        => _layers.Exchange(held => Without(held, shown)).Bind(prior => prior.Last.Filter(top => ReferenceEquals(top.Shown, shown)).Traverse(top =>
            Settings.Read.Bind(live => _same(live, top.Applied)
                ? _same(live, top.Prior) ? unitIO : Settings.Write(top.Prior)
                : _layers.Exchange(static _ => []).Map(unit))).As().Map(unit)).OnMainThread.Uninterrupted;

    private static Seq<Layer> Without(Seq<Layer> layers, Atom<TSettings> shown)
        => layers.Map(static (layer, index) => (Layer: layer, Index: index)).Filter(row => ReferenceEquals(row.Layer.Shown, shown)).Head.Match(
            Some: row => layers.Take(row.Index).Concat(layers.Skip(row.Index + 1)
                .Map((layer, position) => position is 0 ? layer with { Prior = row.Layer.Prior } : layer)).Strict(),
            None: () => layers);
}
