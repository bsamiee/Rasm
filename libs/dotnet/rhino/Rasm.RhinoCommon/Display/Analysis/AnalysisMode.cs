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

public sealed class AnalysisSettingsLease<TSettings> where TSettings : class {
    internal AnalysisSettingsLease(IO<bool> isOwner, Func<TSettings, IO<bool>> update, Func<TSettings, IO<Unit>> claim)
        => (IsOwner, _update, _claim) = (isOwner, update, claim);

    private readonly Func<TSettings, IO<bool>> _update;
    private readonly Func<TSettings, IO<Unit>> _claim;

    public IO<bool> IsOwner { get; }

    public IO<bool> Update(TSettings value) => _update(value);

    public IO<Unit> Claim(TSettings value) => _claim(value);
}

public record AnalysisMode(Guid Id) {
    private sealed class Activation(AnalysisApplyResult result) {
        public AnalysisApplyResult Result { get; } = result;
    }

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

    public static IO<AnalysisMode> Register<TMode>() where TMode : DefinedAnalysisMode<TMode>, IDefined<AnalysisDefinition>, new()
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

    public IO<AnalysisApplyResult> Enable(RhinoDoc doc, ObjectTarget target, Redraw redraw, Option<ObjectType> supportedKinds = default) {
        uint serial = doc.RuntimeSerialNumber;
        return (from closed in IO.lift(static () => Ref(value: false))
                from watched in DocumentEvents.Closing.WithHeadless(HeadlessSources.All).In(doc).Within(_ => closed.Exchange(static _ => true).Map(unit))
                from activated in Scopes.Acquired<Activation>(
                    Set(doc, target, enabled: true, redraw, supportedKinds).Map(static result => new Activation(result)),
                    held => IO.lift(() => closed.Value || held.Result.Changed.IsEmpty)
                        .Bind(done => done ? unitIO : Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Match(
                            Some: open => Disable(open, held), None: static () => unitIO)).OnMainThread.Uninterrupted)
                select activated.Result).OnMainThread;

        IO<Unit> Disable(RhinoDoc open, Activation held)
            => from mode in Calls.Of(() => VisualAnalysisMode.Find(Id))
               from changed in IO.lift(() => held.Result.Changed.Aggregate(seed: false, (any, item) =>
                   (open.Objects.FindId(item.ObjectId) is { IsDeleted: false } current
                   && current.Document?.RuntimeSerialNumber == serial
                   && current.InVisualAnalysisMode(mode)
                   && current.EnableVisualAnalysisMode(mode, enable: false)) || any))
               from drawn in when(changed, Commits.Drawn(open, redraw, unitIO)).As()
               select unit;
    }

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
        RhinoDoc doc, Seq<RhinoObject> objects, Seq<Guid> missingIds, Func<RhinoObject, bool> enabled, Redraw redraw, Option<ObjectType> supportedKinds) {
        uint serial = doc.RuntimeSerialNumber;
        return Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode =>
            IO.lift(() => toSeq(objects.DistinctBy(static obj => obj.Id)).Fold(
                (Changed: Seq<AnalysisObjectId>(), Unchanged: Seq<AnalysisObjectId>(), Unsupported: Seq<AnalysisObjectId>(), Missing: missingIds),
                (state, obj) => obj.IsDeleted || obj.Document?.RuntimeSerialNumber != serial
                    ? state with { Missing = state.Missing.Add(obj.Id) }
                    : (
                        Identity: AnalysisObjectId.Of(doc, obj),
                        Supported: supportedKinds.ForAll(kinds => (obj.ObjectType & kinds) is not ObjectType.None) && mode.ObjectSupportsAnalysisMode(obj)) switch {
                        (var identity, false) => state with { Unsupported = state.Unsupported.Add(identity) },
                        (var identity, true) => enabled(obj) switch {
                            var wanted when obj.InVisualAnalysisMode(mode) == wanted => state with { Unchanged = state.Unchanged.Add(identity) },
                            var wanted => obj.EnableVisualAnalysisMode(mode, wanted)
                                ? state with { Changed = state.Changed.Add(identity) }
                                : state with { Unsupported = state.Unsupported.Add(identity) },
                        },
                    }))
            .Map(state => new AnalysisApplyResult(serial, Id, state.Changed.Strict(), state.Unchanged.Strict(), state.Unsupported.Strict(), state.Missing.Strict()))
            .Bind(result => when(!result.Changed.IsEmpty, Commits.Drawn(doc, redraw, unitIO)).As().Map(_ => result))).OnMainThread;
    }

    private IO<T> Applied<T>(RhinoDoc doc, Redraw redraw, Func<VisualAnalysisMode, IO<T>> apply)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, apply(mode))).OnMainThread;
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    private sealed record LeaseEntry(object Owner, TSettings Applied, TSettings Prior);

    private sealed class LeaseHandle {
        public Ref<bool> Alive { get; } = Ref(value: true);
    }

    private readonly Func<TSettings, TSettings, bool> _same;
    private readonly Ref<Seq<LeaseEntry>> _leases = Ref(Seq<LeaseEntry>());

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write) : this(id, read, write, Conversions.Same) { }

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write, Func<TSettings, TSettings, bool> same) : base(id) {
        _same = same;
        Settings = Preference.Of(Calls.Of(read).OnMainThread, state => IO.lift(() => write(state)).OnMainThread);
    }

    public Preference<TSettings> Settings { get; }

    public IO<Unit> Hold(TSettings value) => Lease(value).Map(unit);

    public IO<AnalysisSettingsLease<TSettings>> Lease(TSettings value)
        => Scopes.Acquired(
            (from live in Settings.Read
             let handle = new LeaseHandle()
             from applied in WriteAndRead(live, value)
             from pushed in _leases.Exchange(held => {
                 Seq<LeaseEntry> active = held.Last.Exists(top => _same(live, top.Applied)) ? held : [];
                 return active.Add(new LeaseEntry(handle, applied, live));
             })
             select handle).OnMainThread,
            handle => (from ended in handle.Alive.Exchange(static _ => false)
                       from live in Settings.Read
                       from prior in _leases.Exchange(held => FindLeaseIndex(held, handle).Match(
                           Some: index => index < held.Count - 1
                               ? RemoveAt(held, index, held[index].Prior)
                               : _same(live, held[index].Applied) ? held.Init.Strict() : [],
                           None: () => held))
                       let restore = FindLeaseIndex(prior, handle)
                           .Filter(index => index == prior.Count - 1 && _same(live, prior[index].Applied))
                           .Map(index => prior[index].Prior)
                       from restored in restore.Traverse(target => _same(live, target) ? unitIO : Settings.Store(target)).As()
                       select unit).OnMainThread.Uninterrupted)
            .Map(handle => new AnalysisSettingsLease<TSettings>(
                IO.lift(() => handle.Alive.Value).Bind(alive => alive
                    ? Settings.Read.Map(live => _leases.Value.Last.Exists(top => ReferenceEquals(top.Owner, handle) && _same(live, top.Applied)))
                    : IO.pure(value: false)).OnMainThread,
                next => IO.lift(() => handle.Alive.Value).Bind(alive => alive
                    ? Settings.Read.Bind(live =>
                        _leases.ValueIO.Map(held => held.Last.Exists(top => ReferenceEquals(top.Owner, handle) && _same(live, top.Applied)))
                            .Bind(owns => !owns
                                ? IO.pure(value: false)
                                : WriteAndRead(live, next).Bind(applied =>
                                    _leases.Exchange(held => held.Last.Exists(top => ReferenceEquals(top.Owner, handle) && _same(live, top.Applied))
                                        ? held.Map(entry => ReferenceEquals(entry.Owner, handle) ? entry with { Applied = applied } : entry).Strict()
                                        : held)
                                        .Map(prior => prior.Last.Exists(top => ReferenceEquals(top.Owner, handle) && _same(live, top.Applied))))))
                    : IO.pure(value: false)).OnMainThread,
                next => IO.lift(() => Fault.Unless(handle.Alive.Value, RhinoReason.Unavailable, Id)).Bind(_ =>
                    from live in Settings.Read
                    from applied in WriteAndRead(live, next)
                    from updated in _leases.Exchange(held => {
                        Seq<LeaseEntry> active = held.Last.Exists(top => _same(live, top.Applied)) ? held : [];
                        return FindLeaseIndex(active, handle).Match(
                            Some: index => index == active.Count - 1
                                ? active.Map((entry, i) => i == index ? entry with { Applied = applied } : entry).Strict()
                                : RemoveAt(active, index, active[index].Prior).Add(new LeaseEntry(handle, applied, live)),
                            None: () => active.Add(new LeaseEntry(handle, applied, live)));
                    })
                    select unit).OnMainThread));

    private IO<TSettings> WriteAndRead(TSettings live, TSettings target)
        => _same(live, target) ? IO.pure(live) : Settings.Store(target) >> Settings.Read;

    private static Option<int> FindLeaseIndex(Seq<LeaseEntry> entries, object owner)
        => entries.Map(static (entry, index) => (entry.Owner, Index: index))
            .Filter(entry => ReferenceEquals(entry.Owner, owner)).Head.Map(static entry => entry.Index);

    private static Seq<LeaseEntry> RemoveAt(Seq<LeaseEntry> entries, int index, TSettings inheritedPrior)
        => entries.Take(index).Concat(entries.Skip(index + 1).Map((entry, position) => position is 0 ? entry with { Prior = inheritedPrior } : entry))
            .Strict();
}
