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
        static (left, right) => left.ShowEdgeColor.ToArgb() == right.ShowEdgeColor.ToArgb() && left.ShowEdges == right.ShowEdges);

    public static AnalysisMode<ZebraAnalysisSettingsState> Zebra { get; } = new(
        VisualAnalysisMode.RhinoZebraStripeAnalysisModeId,
        ZebraAnalysisSettings.GetCurrentState,
        ZebraAnalysisSettings.UpdateFromState,
        static (left, right) => left.VerticalStripes == right.VerticalStripes
            && left.ShowIsoCurves == right.ShowIsoCurves
            && left.StripeColor.ToArgb() == right.StripeColor.ToArgb()
            && left.StripeThickness == right.StripeThickness);

    public static AnalysisMode<CurvatureAnalysisSettingsState> CurvatureColor { get; } = new(
        VisualAnalysisMode.RhinoCurvatureColorAnalyisModeId,
        CurvatureAnalysisSettings.GetCurrentState,
        CurvatureAnalysisSettings.UpdateFromState,
        static (left, right) => left.GaussRange == right.GaussRange
            && left.MeanRange == right.MeanRange
            && left.MinRadiusRange == right.MinRadiusRange
            && left.MaxRadiusRange == right.MaxRadiusRange
            && left.Style == right.Style
            && left.ShowIsoCurves == right.ShowIsoCurves);

    public static AnalysisMode<DraftAngleAnalysisSettingsState> DraftAngle { get; } = new(
        VisualAnalysisMode.RhinoDraftAngleAnalysisModeId,
        DraftAngleAnalysisSettings.GetCurrentState,
        DraftAngleAnalysisSettings.UpdateFromState,
        static (left, right) => left.AngleRange == right.AngleRange
            && left.ShowIsoCurves == right.ShowIsoCurves
            && left.UpDirection == right.UpDirection);

    public static AnalysisMode<ThicknessAnalysisSettingsState> Thickness { get; } = new(
        VisualAnalysisMode.RhinoThicknessAnalysisModeId,
        static () => {
            ThicknessAnalysisSettingsState state = ThicknessAnalysisSettings.GetCurrentState();
            state.ShowIsoCurves = ThicknessAnalysisSettings.ShowIsoCurves;
            return state;
        },
        ThicknessAnalysisSettings.UpdateFromState,
        static (left, right) => left.DistanceRange == right.DistanceRange && left.ShowIsoCurves == right.ShowIsoCurves);

    public static AnalysisMode<EmapAnalysisSettingsState> EnvironmentMap { get; } = new(
        VisualAnalysisMode.RhinoEmapAnalysisModeId,
        EmapAnalysisSettings.GetCurrentState,
        static state => (EmapAnalysisSettings.FileName, EmapAnalysisSettings.BlendWithObjectColor, EmapAnalysisSettings.ShowIsoparams) =
            (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams),
        static (left, right) => string.Equals(left.FileName, right.FileName, StringComparison.Ordinal)
            && left.BlendWithObjectColor == right.BlendWithObjectColor
            && left.ShowIsoparams == right.ShowIsoparams);

    public static AnalysisMode<DirectionAnalysisSettingsState> Direction { get; } = new(
        VisualAnalysisMode.RhinoDirectionAnalysisModeId,
        DirectionAnalysisSettings.GetCurrentState,
        static state => (DirectionAnalysisSettings.Direction, DirectionAnalysisSettings.U, DirectionAnalysisSettings.V, DirectionAnalysisSettings.Color) =
            (state.Direction, state.U, state.V, state.Color),
        static (left, right) => left.Color.ToArgb() == right.Color.ToArgb()
            && left.Direction == right.Direction
            && left.U == right.U
            && left.V == right.V);

    public static AnalysisMode<EndAnalysisSettingsState> End { get; } = new(
        VisualAnalysisMode.RhinoEndAnalysisModeId,
        EndAnalysisSettings.GetCurrentState,
        static state => (EndAnalysisSettings.OpenStarts, EndAnalysisSettings.OpenEnds, EndAnalysisSettings.ClosedSeams, EndAnalysisSettings.PolycurveJoints, EndAnalysisSettings.Color) =
            (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color),
        static (left, right) => left.Color.ToArgb() == right.Color.ToArgb()
            && left.OpenStarts == right.OpenStarts
            && left.OpenEnds == right.OpenEnds
            && left.ClosedSeams == right.ClosedSeams
            && left.PolycurveJoints == right.PolycurveJoints);

    public static AnalysisMode CurvatureGraph { get; } = new(VisualAnalysisMode.RhinoCurvatureGraphAnalysisModeId);
    public static AnalysisMode EdgeContinuity { get; } = new(VisualAnalysisMode.RhinoEdgeContinuityAlalysisModeId);

    public static IO<AnalysisMode> Register<TMode>() where TMode : VisualAnalysisMode, new()
        => Calls.Of(static () => VisualAnalysisMode.Register(typeof(TMode))).Map(static mode => new AnalysisMode(mode.Id)).OnMainThread;

    // --- [OBJECTS]

    public IO<AnalysisChange> Set(RhinoDoc doc, ObjectTarget target, Func<RhinoObject, bool> enabled, Redraw redraw)
        => Switched(doc, target, enabled, redraw).Map(static row => row.Change);

    public IO<AnalysisChange> Enable(RhinoDoc doc, ObjectTarget target, Redraw redraw)
        => (from closed in IO.lift(static () => Ref(value: false))
            from watched in DocumentEvents.Closing.WithHeadless(HeadlessSources.All).In(doc).Within(_ => closed.Exchange(static _ => true).Map(unit))
            let document = doc.RuntimeSerialNumber
            from switched in Scopes.Acquired(Switched(doc, target, static _ => true, new Redraw.Silent()),
                held => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(document)).Filter(_ => !closed.Value && !held.Serials.IsEmpty))
                    .Bind(open => open.Traverse(live => Disabled(live, held.Serials, redraw)).As().Map(unit)).OnMainThread.Uninterrupted)
            from drawn in when(!switched.Serials.IsEmpty, Commits.Drawn(doc, redraw, unitIO)).As()
            select switched.Change).OnMainThread.BracketFail();

    private IO<Unit> Disabled(RhinoDoc doc, Seq<uint> serials, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Calls.Each(serials, (serial, index) =>
            RhinoObject.FromRuntimeSerialNumber(serial) is { IsDeleted: false } current
                && current.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber && current.InVisualAnalysisMode(mode)
                ? Fault.Unless(current.EnableVisualAnalysisMode(mode, enable: false), RhinoReason.Declined, current.Id, index)
                : unit)).Map(unit));

    public IO<Seq<Guid>> Active(RhinoDoc doc)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => IO.lift(() => ActiveObjects(doc, mode).Map(static obj => obj.Id).Strict())).OnMainThread;

    public IO<Seq<Guid>> Refresh(RhinoDoc doc, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Calls.Each(
            ActiveObjects(doc, mode),
            (obj, index) => Fault.Unless(obj.EnableVisualAnalysisMode(mode, enable: false) && obj.EnableVisualAnalysisMode(mode, enable: true),
                RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))));

    public IO<Unit> AdjustMeshes(RhinoDoc doc) => Calls.Accepted(() => VisualAnalysisMode.AdjustAnalysisMeshes(doc, Id)).OnMainThread;

    private static Seq<RhinoObject> ActiveObjects(RhinoDoc doc, VisualAnalysisMode mode)
        => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, ReferenceObjects = true }))
            .Filter(obj => obj.InVisualAnalysisMode(mode))
            .Strict();

    private IO<(AnalysisChange Change, Seq<uint> Serials)> Switched(RhinoDoc doc, ObjectTarget target, Func<RhinoObject, bool> enabled, Redraw redraw) {
        return (from mode in Calls.Of(() => VisualAnalysisMode.Find(Id))
                from found in target switch {
                    ObjectTarget.Ids { Values: var ids } => IO.lift(() => ids.Distinct()
                        .Map(id => (Id: id, Object: Optional(doc.Objects.FindId(id)).Filter(static held => !held.IsDeleted))).Strict()),
                    _ => target.In(doc).Map(static objects => toSeq(objects.DistinctBy(static obj => obj.Id)).Map(static obj => (obj.Id, Object: Some(obj))).Strict()),
                }
                let switched = IO.lift(() => found.Fold(
                    (Change: new AnalysisChange([], [], [], []), Serials: Seq<uint>()),
                    (state, row) => row.Object.Match(
                        Some: obj => !mode.ObjectSupportsAnalysisMode(obj) ? Refused(state, row.Id) : enabled(obj) switch {
                            var wanted when obj.InVisualAnalysisMode(mode) == wanted
                                => (state.Change with { Unchanged = state.Change.Unchanged.Add(row.Id) }, state.Serials),
                            var wanted when obj.EnableVisualAnalysisMode(mode, wanted)
                                => (state.Change with { Changed = state.Change.Changed.Add(row.Id) }, state.Serials.Add(obj.RuntimeSerialNumber)),
                            _ => Refused(state, row.Id),
                        },
                        None: () => (state.Change with { Missing = state.Change.Missing.Add(row.Id) }, state.Serials))))
                from drawn in redraw is Redraw.Suppressed ? Commits.Drawn(doc, redraw, switched)
                    : switched.Bind(result => result.Serials.IsEmpty ? IO.pure(result) : Commits.Drawn(doc, redraw, IO.pure(result)))
                select drawn).OnMainThread;

        static (AnalysisChange Change, Seq<uint> Serials) Refused((AnalysisChange Change, Seq<uint> Serials) state, Guid id)
            => (state.Change with { Unsupported = state.Change.Unsupported.Add(id) }, state.Serials);
    }

    private IO<T> Applied<T>(RhinoDoc doc, Redraw redraw, Func<VisualAnalysisMode, IO<T>> apply)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, apply(mode))).OnMainThread;
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    private sealed record Layer(Atom<TSettings> Shown, TSettings Applied, TSettings Prior);

    private readonly Func<TSettings, TSettings, bool> _same;
    private readonly Ref<Seq<Layer>> _layers = Ref(Seq<Layer>());

    public Preference<TSettings> Settings { get; }

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write, Func<TSettings, TSettings, bool> same) : base(id) {
        _same = same;
        Settings = Preference.Of(Calls.Of(read).OnMainThread, state => IO.lift(() => write(state)).OnMainThread);
    }

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write) : this(id, read, write, Conversions.Same) { }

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
