using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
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
                (state, id) => doc.Objects.FindId(id) is { } found
                    ? (state.Found.Add(found), state.Missing)
                    : (state.Found, state.Missing.Add(id)))),
            _ => target.In(doc).Map(static found => (Found: found, Missing: Seq<Guid>())),
        }).Bind(resolved => SetResolved(doc, resolved.Found, resolved.Missing, _ => enabled, redraw, supportedKinds)).OnMainThread;

    public IO<AnalysisApplyResult> Set(RhinoDoc doc, Seq<RhinoObject> objects, Func<RhinoObject, bool> enabled, Redraw redraw, Option<ObjectType> supportedKinds = default)
        => SetResolved(doc, objects, [], enabled, redraw, supportedKinds).OnMainThread;

    public IO<AnalysisApplyResult> Enable(RhinoDoc doc, ObjectTarget target, Redraw redraw, Option<ObjectType> supportedKinds = default) {
        uint serial = doc.RuntimeSerialNumber;
        return (from closed in IO.lift(static () => Ref(false))
                from watched in DocumentEvents.Closing.In(doc).Within(_ => closed.Exchange(static _ => true).Map(unit))
                from activated in Scopes.Acquired(
                    Set(doc, target, enabled: true, redraw, supportedKinds),
                    result => (from isClosed in IO.lift(() => closed.Value)
                               from released in isClosed || result.Changed.IsEmpty
                                   ? unitIO
                                   : Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
                                       .Traverse(open => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode =>
                                           IO.lift(() => result.Changed.Fold(false, (any, item) =>
                                                   open.Objects.FindId(item.ObjectId) is { } current
                                                   && current.Document?.RuntimeSerialNumber == serial
                                                   && current.InVisualAnalysisMode(mode)
                                                   && current.EnableVisualAnalysisMode(mode, enable: false)
                                                       ? true
                                                       : any))
                                               .Bind(any => when(any, Commits.Drawn(open, redraw, unitIO)).As())))
                                       .As().Map(unit)
                               select released).OnMainThread.Uninterrupted)
                select activated).OnMainThread;
    }

    public IO<Seq<AnalysisObjectId>> Active(RhinoDoc doc)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => IO.lift(() =>
            Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                    HiddenObjects = true, LockedObjects = true, ReferenceObjects = true,
                }))
                .Filter(obj => obj.InVisualAnalysisMode(mode))
                .Map(obj => AnalysisObjectId.Of(doc, obj))
                .Strict())).OnMainThread;

    public IO<Seq<Guid>> Refresh(RhinoDoc doc, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Calls.Each(
            Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                HiddenObjects = true, LockedObjects = true, ReferenceObjects = true,
            })).Filter(obj => obj.InVisualAnalysisMode(mode)),
            (obj, index) => Fault.Unless(obj.EnableVisualAnalysisMode(mode, enable: false) && obj.EnableVisualAnalysisMode(mode, enable: true),
                RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))));

    public IO<Unit> AdjustMeshes(RhinoDoc doc) => Calls.Accepted(() => VisualAnalysisMode.AdjustAnalysisMeshes(doc, Id)).OnMainThread;

    private IO<AnalysisApplyResult> SetResolved(
        RhinoDoc doc, Seq<RhinoObject> objects, Seq<Guid> missingIds, Func<RhinoObject, bool> enabled, Redraw redraw, Option<ObjectType> supportedKinds) {
        uint serial = doc.RuntimeSerialNumber;
        return Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode =>
            IO.lift(() => toSeq(objects.DistinctBy(static obj => obj.Id)).Fold(
                (Changed: Seq<AnalysisObjectId>(), Unchanged: Seq<AnalysisObjectId>(), Unsupported: Seq<AnalysisObjectId>(), Missing: missingIds),
                (state, obj) => {
                    if (obj.Document?.RuntimeSerialNumber != serial)
                        return state with { Missing = state.Missing.Add(obj.Id) };
                    AnalysisObjectId identity = AnalysisObjectId.Of(doc, obj);
                    bool kindAllowed = supportedKinds.ForAll(kinds => (obj.ObjectType & kinds) is not ObjectType.None);
                    if (!kindAllowed || !mode.ObjectSupportsAnalysisMode(obj))
                        return state with { Unsupported = state.Unsupported.Add(identity) };
                    bool wanted = enabled(obj);
                    if (obj.InVisualAnalysisMode(mode) == wanted)
                        return state with { Unchanged = state.Unchanged.Add(identity) };
                    return obj.EnableVisualAnalysisMode(mode, wanted)
                        ? state with { Changed = state.Changed.Add(identity) }
                        : state with { Unsupported = state.Unsupported.Add(identity) };
                }))
            .Map(state => new AnalysisApplyResult(serial, Id, state.Changed.Strict(), state.Unchanged.Strict(), state.Unsupported.Strict(), state.Missing.Strict()))
            .Bind(result => result.Changed.IsEmpty
                ? IO.pure(result)
                : Commits.Drawn(doc, redraw, IO.pure(result)))).OnMainThread;
    }

    private IO<T> Applied<T>(RhinoDoc doc, Redraw redraw, Func<VisualAnalysisMode, IO<T>> apply)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, apply(mode))).OnMainThread;
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    private sealed record LeaseEntry(object Owner, TSettings Applied, TSettings Prior);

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
             let owner = new object()
             from written in WriteIfChanged(live, value)
             from pushed in _leases.Exchange(held => {
                 Seq<LeaseEntry> active = held.Last.Exists(top => _same(live, top.Applied)) ? held : [];
                 return active.Add(new LeaseEntry(owner, value, live));
             })
             select owner).OnMainThread,
            owner => ReleaseLease(owner)).Map(owner => new AnalysisSettingsLease<TSettings>(
                IsOwnerOf(owner),
                next => UpdateLease(owner, next),
                next => ClaimLease(owner, next)));

    private IO<bool> IsOwnerOf(object owner)
        => Settings.Read.Map(live => _leases.Value.Last.Exists(top => ReferenceEquals(top.Owner, owner) && _same(live, top.Applied))).OnMainThread;

    private IO<bool> UpdateLease(object owner, TSettings next)
        => (from live in Settings.Read
            let owns = _leases.Value.Last.Exists(top => ReferenceEquals(top.Owner, owner) && _same(live, top.Applied))
            from updated in owns
                ? WriteIfChanged(live, next)
                    >> _leases.Exchange(held => held.Map(entry => ReferenceEquals(entry.Owner, owner) ? entry with { Applied = next } : entry).Strict())
                    >> IO.pure(true)
                : IO.pure(false)
            select updated).OnMainThread;

    private IO<Unit> ClaimLease(object owner, TSettings next)
        => (from live in Settings.Read
            from written in WriteIfChanged(live, next)
            from updated in _leases.Exchange(held => {
                Seq<LeaseEntry> active = held.Last.Exists(top => _same(live, top.Applied)) ? held : [];
                int index = FindLeaseIndex(active, owner);
                if (index < 0)
                    return active.Add(new LeaseEntry(owner, next, live));
                if (index == active.Count - 1)
                    return active.Map((entry, i) => i == index ? entry with { Applied = next } : entry).Strict();
                LeaseEntry existing = active[index];
                return RemoveAt(active, index, existing.Prior).Add(new LeaseEntry(owner, next, live));
            })
            select unit).OnMainThread;

    private IO<Unit> ReleaseLease(object owner)
        => (from live in Settings.Read
            from prior in _leases.Exchange(held => {
                int index = FindLeaseIndex(held, owner);
                if (index < 0)
                    return held;
                if (index < held.Count - 1)
                    return RemoveAt(held, index, held[index].Prior);
                return _same(live, held[index].Applied) ? held.Init.Strict() : [];
            })
            let index = FindLeaseIndex(prior, owner)
            let restore = index >= 0 && index == prior.Count - 1 && _same(live, prior[index].Applied)
                ? Some(prior[index].Prior)
                : None
            from restored in restore.Traverse(target => WriteIfChanged(live, target)).As()
            select unit).OnMainThread.Uninterrupted;

    private IO<Unit> WriteIfChanged(TSettings live, TSettings target) => _same(live, target) ? unitIO : Settings.Store(target);

    private static int FindLeaseIndex(Seq<LeaseEntry> entries, object owner) {
        for (int index = 0; index < entries.Count; index++)
            if (ReferenceEquals(entries[index].Owner, owner))
                return index;
        return -1;
    }

    private static Seq<LeaseEntry> RemoveAt(Seq<LeaseEntry> entries, int index, TSettings inheritedPrior)
        => entries.Map((entry, i) => i == index + 1 ? entry with { Prior = inheritedPrior } : entry)
            .Filter((_, i) => i != index)
            .Strict();
}
