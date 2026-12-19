using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using QuikGraph;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.History;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HistoryGraph(ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Graph, HashSet<Guid> Missing);

public sealed record HistorySettingsSnapshot(
    bool RecordingEnabled,
    bool RecordNextCommand,
    bool UpdateEnabled,
    bool ObjectLockingEnabled,
    bool BrokenRecordWarningEnabled);

public sealed record HistoryRecordInfo(Guid Id, Guid CommandId, int Version, Seq<Guid> Antecedents, Seq<Guid> Descendants);

public abstract record HistoryReplay(int Version) {
    public bool CopyOnReplace { get; init; }

    public bool ReplayOnAttributeChange { get; init; }

    public abstract IO<Unit> Replay(ReplayHistoryData data);
}

public sealed record HistoryDefinition<T>(int Version, HistoryKey<T> Inputs, Func<T, IO<Seq<GeometryPair>>> Build) : HistoryReplay(Version) where T : notnull {

    // --- [EXECUTION]

    public IO<Seq<Guid>> Run(RhinoDoc doc, Command command, T inputs, Option<ObjectAttributes> attributes = default)
        => (from built in Outputs(inputs)
            from supported in IO.lift(() => Calls.Each(built, static (pair, index) => Prepared(pair, index, existing: null)))
            from record in use(() => new HistoryRecord(command, Version) { CopyOnReplaceObject = CopyOnReplace })
            from written in Inputs.Write(doc, record, inputs)
            from placed in ObjectEdits.Add(doc, built.Map(pair => pair.Attributes.IsSome ? pair : pair with { Attributes = attributes }), Some(record)).Uninterrupted
            select placed).Bracket().OnMainThread;

    private IO<Seq<GeometryPair>> Outputs(T inputs)
        => Scopes.Acquired(Build(inputs).Map(static pairs => pairs.Strict()), static pairs => IO.lift(() => Calls.Disposed(
            pairs.Bind(static pair => Seq<CommonObject>(pair.Geometry) + pair.Attributes.Map<CommonObject>(static held => held).ToSeq()))));

    // --- [REPLAY]

    public override IO<Unit> Replay(ReplayHistoryData data)
        => Histories.Replaying((
            from version in IO.lift(() => Fault.Unless(data.HistoryVersion == Version, RhinoReason.Mismatched, (data.HistoryVersion, Version)))
            from inputs in Inputs.Read(data)
            from built in Outputs(inputs)
            let held = data.Results
            from prepared in IO.lift(() => Calls.Each(built, (pair, index) => Prepared(pair, index, held.ElementAtOrDefault(index)?.ExistingObject)))
            let count = prepared.Count
            from results in count == held.Length ? IO.pure(held) : IO.lift(() => {
                data.UpdateResultArray(Enumerable.Range(0, count).Select(index => held.ElementAtOrDefault(index)));
                return data.Results;
            })
            from matched in IO.lift(Fault.Unless(results.Length == count, RhinoReason.Mismatched, results.Length))
            from applied in IO.lift(() => prepared.FoldM(unit, (_, update) => update(data, results)).As())
            select applied).Bracket().OnMainThread);

    private static Fin<Func<ReplayHistoryData, ReplayHistoryResult[], Fin<Unit>>> Prepared(GeometryPair pair, int index, RhinoObject? existing) {
        GeometryBase geometry = pair.Geometry;
        ObjectType type = geometry.ObjectType;
        bool native = type is ObjectType.MorphControl or ObjectType.Cage
            || geometry is Centermark or OrdinateDimension or DetailView
            || (geometry is ClippingPlaneSurface clip && (clip.PlaneDepthEnabled || clip.ParticipationListsEnabled || clip.ViewportIds() is []));
        return geometry switch {
            _ when !geometry.IsValidWithLog(out string log) => Fault.Of(RhinoReason.Invalid, type, index, Error.New(log)),
            _ when pair.Attributes.Exists(static held => !held.IsValid) => Fault.Of(RhinoReason.Invalid, (type, nameof(pair.Attributes)), index),
            _ when existing is CustomCurveObject or CustomMeshObject or CustomBrepObject or CustomPointObject && existing.ObjectType != type =>
                Fault.Of(RhinoReason.Unsupported, (existing.ObjectType, type), index),
            _ when native => !Native.Available
                ? Native.Unavailable
                : Fin.Succ<Func<ReplayHistoryData, ReplayHistoryResult[], Fin<Unit>>>((data, _) => NativeUpdate(data, index, geometry, pair.Attributes)),
            _ when HostUpdate(geometry, pair.Attributes.ValueUnsafe()) is { } update =>
                Fin.Succ<Func<ReplayHistoryData, ReplayHistoryResult[], Fin<Unit>>>((_, results) => Fault.Unless(update(results[index]), RhinoReason.Declined, type, index)),
            _ => Fault.Of(RhinoReason.Unsupported, type, index),
        };
    }

    private static Func<ReplayHistoryResult, bool>? HostUpdate(GeometryBase geometry, ObjectAttributes? attributes)
        => geometry switch {
            Point point => result => result.UpdateToPoint(point.Location, attributes),
            PointCloud cloud => result => result.UpdateToPointCloud(cloud, attributes),
            TextDot dot => result => result.UpdateToTextDot(dot, attributes),
            LinearDimension dimension => result => result.UpdateToLinearDimension(dimension, attributes),
            RadialDimension dimension => result => result.UpdateToRadialDimension(dimension, attributes),
            AngularDimension dimension => result => result.UpdateToAngularDimension(dimension, attributes),
            TextEntity text => result => result.UpdateToText(text, attributes),
            Leader leader => result => result.UpdateToLeader(leader, attributes),
            Hatch hatch => result => result.UpdateToHatch(hatch, attributes),
            InstanceReferenceGeometry instance => result => result.UpdateToInstanceReferenceGeometry(instance, attributes),
            SubD subd => result => result.UpdateToSubD(subd, attributes),
            Mesh mesh => result => result.UpdateToMesh(mesh, attributes),
            Extrusion extrusion => result => result.UpdateToExtrusion(extrusion, attributes),
            Brep brep => result => result.UpdateToBrep(brep, attributes),
            ClippingPlaneSurface clip => !clip.PlaneDepthEnabled && !clip.ParticipationListsEnabled && clip.ViewportIds() is [_, ..] views
                ? result => result.UpdateToClippingPlane(
                    clip.Plane with { Origin = clip.PointAt(clip.Domain(0).T0, clip.Domain(1).T0) }, clip.Domain(0).Length, clip.Domain(1).Length, views, attributes)
                : null,
            Surface surface => result => result.UpdateToSurface(surface, attributes),
            Curve curve => result => result.UpdateToCurve(curve, attributes),
            _ => null,
        };

    private static unsafe Fin<Unit> NativeUpdate(ReplayHistoryData data, int index, GeometryBase geometry, Option<ObjectAttributes> attributes)
        => Native.Value<byte>((geometry.ObjectType, Index: index), _ => DocumentNative.rhino_history_result_update(
                (void*)Native.HistoryObjectPairs(data), index, (void*)Interop.NativeGeometryConstPointer(geometry),
                (void*)attributes.Match(Some: static held => ConstPointer(held), None: static () => (nint)0)),
                geometry, attributes.ValueUnsafe(), data)
            .Map(static _ => unit);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint ConstPointer(CommonObject value);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Histories {

    // --- [STATE]

    private sealed class PauseLease;

    private sealed record ReplayPauseState(int Depth, bool Prior);

    private sealed record RecordingPauseState(int Depth, bool Recording, bool NextCommand);

    private sealed class RecordInfoCollector {
        internal Atom<Option<Fin<Seq<Guid>>>> Antecedents { get; } = Atom(Option<Fin<Seq<Guid>>>.None);
        internal Atom<Option<Fin<Seq<Guid>>>> Descendants { get; } = Atom(Option<Fin<Seq<Guid>>>.None);
    }

    private static readonly AsyncLocal<int> s_replayDepth = new();
    private static readonly Atom<ReplayPauseState> s_replayPause = Atom(new ReplayPauseState(Depth: 0, Prior: true));
    private static readonly Atom<RecordingPauseState> s_recordingPause = Atom(new RecordingPauseState(Depth: 0, Recording: false, NextCommand: false));

    public static bool IsReplaying => s_replayDepth.Value > 0;

    internal static IO<T> Replaying<T>(IO<T> body)
        => IO.liftVAsync(async environment => {
            int prior = s_replayDepth.Value;
            s_replayDepth.Value = prior + 1;
            try {
                return await body.RunAsync(environment).ConfigureAwait(false);
            } finally {
                s_replayDepth.Value = prior;
            }
        });

    // --- [SETTINGS]

    public static IO<HistorySettingsSnapshot> Settings { get; }
        = IO.lift(static () => new HistorySettingsSnapshot(
            HistorySettings.RecordingEnabled,
            HistorySettings.RecordNextCommand,
            HistorySettings.UpdateEnabled,
            HistorySettings.ObjectLockingEnabled,
            HistorySettings.BrokenRecordWarningEnabled)).OnMainThread;

    public static IO<Unit> Apply(HistorySettingsSnapshot settings)
        => IO.lift(() => {
            HistorySettings.RecordingEnabled = settings.RecordingEnabled;
            HistorySettings.RecordNextCommand = settings.RecordNextCommand;
            HistorySettings.UpdateEnabled = settings.UpdateEnabled;
            HistorySettings.ObjectLockingEnabled = settings.ObjectLockingEnabled;
            HistorySettings.BrokenRecordWarningEnabled = settings.BrokenRecordWarningEnabled;
        }).OnMainThread;

    // --- [GRAPH]

    public static IO<HistoryGraph> Graph(RhinoDoc doc, Guid id)
        => GraphSearch.Reach(
                [id],
                vertex => IO.lift(() => Optional(doc.Objects.FindId(vertex))
                    .Filter(static found => !found.IsDeleted)
                    .Map(found => Conversions.Rows(found.HistoryParents()).Map(parent => new SEquatableEdge<Guid>(parent, vertex))
                        + Conversions.Rows(found.HistoryChildren()).Map(child => new SEquatableEdge<Guid>(vertex, child)))),
                static (vertex, edges) => edges.IfNone([]).Map(edge => edge.GetOtherVertex(vertex)))
            .Map(static reached => {
                HashSet<Guid> missing = toHashSet(reached.Vertices.Filter(vertex => reached.Readings[vertex].ToOption().Bind(identity).IsNone));
                ILookup<Guid, SEquatableEdge<Guid>> outgoing = reached.Vertices
                    .Bind(vertex => reached.Readings[vertex].ToSeq().Bind(static reading => reading.ToSeq()).Bind(static edges => edges))
                    .Distinct().ToLookup(static edge => edge.Source);
                return new HistoryGraph(reached.Vertices.ToBidirectionalGraph(vertex => outgoing[vertex]).ToArrayBidirectionalGraph(), missing);
            })
            .OnMainThread;

    public static IO<(bool MissingAntecedents, bool Descendant, bool Antecedent)> Relation(RhinoDoc doc, Guid id, Guid other)
        => IO.lift(() => Native.Value<rhino_history_relation>((id, other), relation => DocumentNative.rhino_history_relation_read(
                new rhino_object { document = doc.RuntimeSerialNumber, id = id }, other, relation))
            .Map(static relation => (relation.missing_antecedents, relation.descendant, relation.antecedent))).OnMainThread;

    public static IO<HistoryRecordInfo> RecordInfo(RhinoDoc doc, Guid recordId)
        => IO.lift(() => {
            RecordInfoCollector collector = new();
            using GCHandle<RecordInfoCollector> held = new(collector);
            void* context = (void*)GCHandle<RecordInfoCollector>.ToIntPtr(held);
            rhino_rows antecedents = new() { context = context, receive = &CollectAntecedents };
            rhino_rows descendants = new() { context = context, receive = &CollectDescendants };
            return from info in Native.Value<rhino_history_record_info>(recordId, header => DocumentNative.rhino_history_record_info_read(
                       doc.RuntimeSerialNumber, recordId, header, antecedents, descendants))
                   from parents in collector.Antecedents.Value.IfNone(() => Fault.Of(RhinoReason.Missing, recordId))
                   from children in collector.Descendants.Value.IfNone(() => Fault.Of(RhinoReason.Missing, recordId))
                   select new HistoryRecordInfo(recordId, info.command_id, info.version, parents, children);
        }).OnMainThread;

    private static void CollectGuids(Atom<Option<Fin<Seq<Guid>>>> target, void* rows, nuint count)
        => _ = target.Swap(_ => Some(Try.lift(() => LanguageExt.Seq.createRange(new ReadOnlySpan<Guid>(rows, checked((int)count))).Strict()).Run()));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void CollectAntecedents(void* context, void* rows, nuint count) {
        if (context is not null) CollectGuids(GCHandle<RecordInfoCollector>.FromIntPtr((nint)context).Target.Antecedents, rows, count);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void CollectDescendants(void* context, void* rows, nuint count) {
        if (context is not null) CollectGuids(GCHandle<RecordInfoCollector>.FromIntPtr((nint)context).Target.Descendants, rows, count);
    }

    // --- [BREAKS]

    public static IO<int> Broken(bool reset = false)
        => IO.lift(() => Native.Value<int>(reset, held => DocumentNative.rhino_history_breaks_count(
            reset ? rhino_broken_count.zeroed : rhino_broken_count.kept, held))).OnMainThread;

    public static IO<Unit> ReportBroken(RhinoDoc doc, Option<Command> command = default, bool drag = false)
        => IO.lift(() => {
            Guid id = Conversions.Unset(command.Map(static held => held.Id));
            rhino_history_action action = drag ? rhino_history_action.drag : rhino_history_action.command;
            return Native.Value<byte>((action, id), _ => DocumentNative.rhino_history_breaks_report(doc.RuntimeSerialNumber, action, id));
        }).OnMainThread.Map(static _ => unit);

    // --- [UPDATES]

    public static IO<T> PauseRecording<T>(RhinoDoc doc, IO<T> body)
        => IO.lift(static () => Native.Available).Bind(native => native
            ? IO.lift(() => doc.RuntimeSerialNumber).OnMainThread
                .Bind(static serial => Native.Acquire(serial, (session, handle) => {
                    rhino_hold hold = new() { kind = rhino_hold_kind.history_recording, data = new() { document = serial } };
                    return DocumentNative.rhino_hold_add(session, &hold, handle);
                }))
                .Bind(_ => body).Bracket()
            : Scopes.Acquired(
                    IO.lift(static () => {
                        bool recording = HistorySettings.RecordingEnabled;
                        bool nextCommand = HistorySettings.RecordNextCommand;
                        _ = s_recordingPause.Swap(held => new(held.Depth + 1, held.Depth is 0 ? recording : held.Recording, held.Depth is 0 ? nextCommand : held.NextCommand));
                        HistorySettings.RecordingEnabled = false;
                        HistorySettings.RecordNextCommand = false;
                        return new PauseLease();
                    }).OnMainThread,
                    static _ => IO.lift(static () => {
                        RecordingPauseState next = s_recordingPause.Swap(static held => held.Depth > 0 ? held with { Depth = held.Depth - 1 } : held);
                        if (next.Depth is 0) {
                            HistorySettings.RecordingEnabled = next.Recording;
                            HistorySettings.RecordNextCommand = next.NextCommand;
                        }
                    }).OnMainThread)
                .Bind(_ => body).Bracket());

    public static IO<T> PauseReplay<T>(IO<T> body)
        => Scopes.Acquired(
                IO.lift(static () => {
                    bool current = HistorySettings.UpdateEnabled;
                    _ = s_replayPause.Swap(held => new(held.Depth + 1, held.Depth is 0 ? current : held.Prior));
                    HistorySettings.UpdateEnabled = false;
                    return new PauseLease();
                }).OnMainThread,
                static _ => IO.lift(static () => {
                    ReplayPauseState next = s_replayPause.Swap(static held => held.Depth > 0 ? held with { Depth = held.Depth - 1 } : held);
                    if (next.Depth is 0) HistorySettings.UpdateEnabled = next.Prior;
                }).OnMainThread)
            .Bind(_ => body).Bracket();

    public static IO<Unit> Replay(RhinoDoc doc)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rhino_history_replay(doc.RuntimeSerialNumber))).OnMainThread.Map(static _ => unit);

    // --- [PURGES]

    public static IO<Unit> DeleteRecord(RhinoDoc doc, Guid objectId)
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(objectId), subject: objectId)
                .Bind(found => Fault.Unless(found.HasHistoryRecord(), RhinoReason.Missing, objectId)
                    .Bind(_ => Fault.Unless(found.DeleteHistoryRecord(), RhinoReason.Declined, objectId))))
            .OnMainThread;

    public static IO<Unit> PurgeRecord(RhinoDoc doc, Guid recordId)
        => IO.lift(() => Native.Value<byte>(recordId, _ => DocumentNative.rhino_history_record_purge(doc.RuntimeSerialNumber, recordId)).Map(static _ => unit))
            .OnMainThread;

    public static IO<(int Purged, Option<int> Hidden)> Purge(RhinoDoc doc, Option<ObjectTarget> objects = default)
        => objects.Match(
                Some: target => target.In(doc).Bind(found => IO.lift(() => (Purged: doc.PurgeObjectHistory(found), Hidden: Option<int>.None))),
                None: () => IO.lift(() => (Purged: doc.PurgeObjectHistory(out int hidden), Hidden: Some(hidden))))
            .OnMainThread;
}
