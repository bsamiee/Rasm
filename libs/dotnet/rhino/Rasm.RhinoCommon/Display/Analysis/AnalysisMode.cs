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

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct AnalysisObjectId(uint DocumentSerial, Guid ObjectId, uint RuntimeSerialNumber) {
    public static AnalysisObjectId Of(RhinoDoc doc, RhinoObject obj) => new(doc.RuntimeSerialNumber, obj.Id, obj.RuntimeSerialNumber);
}

public sealed record AnalysisApplyResult(
    uint DocumentSerial,
    Guid ModeId,
    Seq<AnalysisObjectId> Changed,
    Seq<AnalysisObjectId> Unchanged,
    Seq<AnalysisObjectId> Unsupported,
    Seq<Guid> Missing);

public record AnalysisMode(Guid Id) {

    // --- [HOST]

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

    public IO<Seq<Guid>> Apply(RhinoDoc doc, Seq<RhinoObject> objects, Func<RhinoObject, bool> enabled, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Calls.Each(objects, (obj, index) =>
            Fault.Unless(obj.EnableVisualAnalysisMode(mode, enabled(obj)), RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))));

    public IO<AnalysisApplyResult> Set(RhinoDoc doc, ObjectTarget target, bool enabled, Redraw redraw, Option<ObjectType> supportedKinds = default)
        => (target switch {
            ObjectTarget.Ids { Values: var ids } => IO.lift(() => ids.Distinct().Fold(
                (Found: Seq<RhinoObject>(), Missing: Seq<Guid>()),
                (state, id) => doc.Objects.FindId(id) is { IsDeleted: false } found
                    ? (state.Found.Add(found), state.Missing)
                    : (state.Found, state.Missing.Add(id)))),
            _ => target.In(doc).Map(static found => (Found: found, Missing: Seq<Guid>())),
        }).Bind(resolved => SetResolved(doc, resolved.Found, resolved.Missing, _ => enabled, redraw, supportedKinds)).OnMainThread;

    public IO<AnalysisApplyResult> Set(RhinoDoc doc, Seq<RhinoObject> objects, Func<RhinoObject, bool> enabled, Redraw redraw, Option<ObjectType> supportedKinds = default)
        => SetResolved(doc, objects, [], enabled, redraw, supportedKinds).OnMainThread;

    public IO<AnalysisApplyResult> Enable(RhinoDoc doc, ObjectTarget target, Redraw redraw, Option<ObjectType> supportedKinds = default)
        => (from closed in IO.lift(static () => Ref(value: false))
            from watched in DocumentEvents.Closing.WithHeadless(HeadlessSources.All).In(doc).Within(_ => closed.Exchange(static _ => true).Map(unit))
            from activation in Scopes.Acquired(Set(doc, target, enabled: true, new Redraw.Silent(), supportedKinds),
                held => IO.lift(() => closed.Value || held.Changed.IsEmpty)
                    .Bind(done => done ? unitIO : Optional(RhinoDoc.FromRuntimeSerialNumber(held.DocumentSerial)).Match(
                        Some: open => Disable(open, held.Changed, redraw), None: static () => unitIO)).OnMainThread.Uninterrupted)
            from drawn in when(!activation.Changed.IsEmpty, Commits.Drawn(doc, redraw, unitIO)).As()
            select activation).OnMainThread.BracketFail();

    private IO<Unit> Disable(RhinoDoc doc, Seq<AnalysisObjectId> enabled, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Calls.Each(enabled, (item, index) =>
            doc.Objects.FindId(item.ObjectId) is { IsDeleted: false } current
                && current.RuntimeSerialNumber == item.RuntimeSerialNumber && current.InVisualAnalysisMode(mode)
                ? Fault.Unless(current.EnableVisualAnalysisMode(mode, enable: false), RhinoReason.Declined, item, index)
                : Fin.Succ(unit))).Map(unit));

    public IO<Seq<AnalysisObjectId>> Active(RhinoDoc doc)
        => Calls.Of(() => VisualAnalysisMode.Find(Id))
            .Bind(mode => IO.lift(() => ActiveObjects(doc, mode).Map(obj => AnalysisObjectId.Of(doc, obj)).Strict()))
            .OnMainThread;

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

    private IO<AnalysisApplyResult> SetResolved(
        RhinoDoc doc, Seq<RhinoObject> objects, Seq<Guid> missingIds, Func<RhinoObject, bool> enabled, Redraw redraw, Option<ObjectType> supportedKinds)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => {
            IO<AnalysisApplyResult> apply = IO.lift(() => toSeq(objects.DistinctBy(static obj => obj.Id)).Fold(
                new AnalysisApplyResult(doc.RuntimeSerialNumber, Id, [], [], [], missingIds),
                (state, obj) => {
                    if (obj.IsDeleted || obj.Document?.RuntimeSerialNumber != state.DocumentSerial)
                        return state with { Missing = state.Missing.Add(obj.Id) };
                    AnalysisObjectId item = AnalysisObjectId.Of(doc, obj);
                    bool supported = supportedKinds.ForAll(kinds => (obj.ObjectType & kinds) is not ObjectType.None) && mode.ObjectSupportsAnalysisMode(obj);
                    return supported ? enabled(obj) switch {
                        var wanted when obj.InVisualAnalysisMode(mode) == wanted => state with { Unchanged = state.Unchanged.Add(item) },
                        var wanted when obj.EnableVisualAnalysisMode(mode, wanted) => state with { Changed = state.Changed.Add(item) },
                        _ => state with { Unsupported = state.Unsupported.Add(item) },
                    } : state with { Unsupported = state.Unsupported.Add(item) };
                }));
            return redraw is Redraw.Suppressed ? Commits.Drawn(doc, redraw, apply)
                : apply.Bind(result => result.Changed.IsEmpty ? IO.pure(result) : Commits.Drawn(doc, redraw, IO.pure(result)));
        }).OnMainThread;

    private IO<T> Applied<T>(RhinoDoc doc, Redraw redraw, Func<VisualAnalysisMode, IO<T>> apply)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, apply(mode))).OnMainThread;
}

// --- [SETTINGS] ------------------------------------------------------------------------

public sealed class AnalysisSettingsLease<TSettings> where TSettings : class {
    private readonly AnalysisMode<TSettings> _mode;

    internal AnalysisSettingsLease(AnalysisMode<TSettings> mode) => _mode = mode;

    internal Ref<bool> Alive { get; } = Ref(value: true);

    public IO<bool> IsOwner => _mode.Access(this, None);
    public IO<bool> Update(TSettings value) => _mode.Access(this, Some(value));
    public IO<Unit> Claim(TSettings value) => _mode.Access(this, Some(value), claim: true).Map(unit);
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    private sealed record Layer(AnalysisSettingsLease<TSettings> Owner, TSettings Applied, TSettings Prior);

    private readonly Func<TSettings, TSettings, bool> _same;
    private readonly Ref<Seq<Layer>> _layers = Ref(Seq<Layer>());

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write, Func<TSettings, TSettings, bool> same) : base(id) {
        _same = same;
        Settings = Preference.Of(Calls.Of(read).OnMainThread, state => IO.lift(() => write(state)).OnMainThread);
    }

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write) : this(id, read, write, Conversions.Same) { }

    public Preference<TSettings> Settings { get; }

    public IO<Unit> Hold(TSettings value) => Lease(value).Map(unit);

    public IO<AnalysisSettingsLease<TSettings>> Lease(TSettings value)
        => Scopes.Acquired(IO.lift(() => new AnalysisSettingsLease<TSettings>(this)).Bind(owner => owner.Claim(value).Map(_ => owner)), Release);

    internal IO<bool> Access(AnalysisSettingsLease<TSettings> owner, Option<TSettings> replacement, bool claim = false)
        => IO.lift(() => owner.Alive.Value).Bind(alive => alive
            ? Settings.Read.Bind(live => {
                Seq<Layer> held = _layers.Value;
                Seq<Layer> active = held.Last.Exists(layer => _same(live, layer.Applied)) ? held : [];
                bool owned = active.Last.Exists(layer => layer.Owner == owner);
                return replacement.Filter(_ => owned || claim).Match(
                    Some: next => (_same(live, next) ? IO.pure(live) : Settings.Store(next) >> Settings.Read)
                        .Bind(applied => _layers.Exchange(_ => owned
                            ? active.Init.Add(active[^1] with { Applied = applied })
                            : Removed(active, owner).Add(new Layer(owner, applied, live))).Map(static _ => true)),
                    None: () => IO.pure(owned));
            })
            : claim ? IO.fail<bool>(Fault.Of(RhinoReason.Unavailable, Id)) : IO.pure(value: false)).OnMainThread;

    private IO<Unit> Release(AnalysisSettingsLease<TSettings> owner)
        => (from ended in owner.Alive.Exchange(static _ => false)
            from prior in _layers.Exchange(held => Removed(held, owner))
            from restored in prior.Last.Filter(top => top.Owner == owner).Traverse(top =>
                Settings.Read.Bind(live => _same(live, top.Applied)
                    ? _same(live, top.Prior) ? unitIO : Settings.Store(top.Prior)
                    : _layers.Exchange(static _ => []).Map(unit))).As()
            select unit).OnMainThread.Uninterrupted;

    private static Seq<Layer> Removed(Seq<Layer> layers, AnalysisSettingsLease<TSettings> owner)
        => layers.Map(static (layer, index) => (Layer: layer, Index: index)).Filter(row => row.Layer.Owner == owner).Head.Match(
            Some: row => layers.Take(row.Index).Concat(layers.Skip(row.Index + 1)
                .Map((layer, position) => position is 0 ? layer with { Prior = row.Layer.Prior } : layer)).Strict(),
            None: () => layers);
}
