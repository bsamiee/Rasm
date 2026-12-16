using System.Runtime.CompilerServices;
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

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class HistoryPause {
    public static readonly HistoryPause Recording = new();
    public static readonly HistoryPause Replay = new();
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class BrokenCount {
    public static readonly BrokenCount Kept = new(resets: false);
    public static readonly BrokenCount Zeroed = new(resets: true);

    internal bool Resets { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class HistoryAction {
    public static readonly HistoryAction Command = new(rhino_history_action.command);
    public static readonly HistoryAction Drag = new(rhino_history_action.drag);

    internal rhino_history_action Kind { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public abstract record HistoryReplay(int Version) {
    public bool CopyOnReplace { get; init; }

    public bool ReplayOnAttributeChange { get; init; }

    public abstract IO<Unit> Replay(ReplayHistoryData data);
}

public sealed record HistoryDefinition<T>(int Version, HistoryKey<T> Inputs, Func<T, IO<Seq<GeometryPair>>> Build) : HistoryReplay(Version) where T : notnull {

    // --- [EXECUTION]

    public IO<Seq<Guid>> Run(RhinoDoc doc, Command command, T inputs, Option<ObjectAttributes> attributes = default)
        => (from built in Outputs(inputs)
            from supported in IO.lift(() => Products.Each(built, static (pair, index) => Prepared(pair, index, null)))
            from record in use(() => new HistoryRecord(command, Version) { CopyOnReplaceObject = CopyOnReplace })
            from written in Inputs.Write(doc, record, inputs)
            from placed in ObjectEdits.Add(doc, built.Map(pair => pair.Attributes.IsSome ? pair : pair with { Attributes = attributes }), Some(record)).Uninterrupted
            select placed).Bracket().OnMainThread;

    private IO<Seq<GeometryPair>> Outputs(T inputs)
        => Products.Acquired(Build(inputs).Map(static pairs => pairs.Strict()), static pairs => IO.lift(() => Products.Disposed(
            pairs.Bind(static pair => Seq<CommonObject>(pair.Geometry) + pair.Attributes.Map<CommonObject>(static held => held).ToSeq()))));

    // --- [REPLAY]

    public override IO<Unit> Replay(ReplayHistoryData data)
        => (from version in IO.lift(() => Fault.Unless(data.HistoryVersion == Version, RhinoReason.Mismatched, (data.HistoryVersion, Version)))
            from inputs in Inputs.Read(data)
            from built in Outputs(inputs)
            let held = data.Results
            from prepared in IO.lift(() => Products.Each(built, (pair, index) => Prepared(pair, index, held.ElementAtOrDefault(index)?.ExistingObject)))
            from resized in when(prepared.Count != held.Length, IO.lift(() =>
                data.UpdateResultArray(Enumerable.Range(0, prepared.Count).Select(index => held.ElementAtOrDefault(index))))).As()
            from applied in IO.lift(() => Applied(data, prepared))
            select applied).Bracket().OnMainThread;

    private static Fin<Unit> Applied(ReplayHistoryData data, Seq<Func<ReplayHistoryData, Fin<Unit>>> updates)
        => Fault.Unless(data.Results.Length == updates.Count, RhinoReason.Mismatched, data.Results.Length)
            .Bind(_ => updates.FoldM(unit, (_, update) => update(data)).As());

    private static Fin<Func<ReplayHistoryData, Fin<Unit>>> Prepared(GeometryPair pair, int index, RhinoObject? existing) {
        GeometryBase geometry = pair.Geometry;
        ObjectType type = geometry.ObjectType;
        return geometry switch {
            _ when !geometry.IsValidWithLog(out string log) => Fault.Of(RhinoReason.Invalid, type, index, Error.New(log)),
            _ when existing is CustomCurveObject or CustomMeshObject or CustomBrepObject or CustomPointObject && existing.ObjectType != type =>
                Fault.Of(RhinoReason.Unsupported, (existing.ObjectType, type), index),
            _ when type is ObjectType.MorphControl or ObjectType.Cage || geometry is Centermark or OrdinateDimension =>
                !Native.Available ? Native.Unavailable :
                pair.Attributes.IsSome ? Fault.Of(RhinoReason.Unsupported, (type, nameof(pair.Attributes)), index) :
                Fin.Succ<Func<ReplayHistoryData, Fin<Unit>>>(data => NativeUpdate(data, index, geometry)),
            _ when HostUpdate(geometry, pair.Attributes.ValueUnsafe()) is { } update =>
                Fin.Succ<Func<ReplayHistoryData, Fin<Unit>>>(data => Fault.Unless(update(data.Results[index]), RhinoReason.Declined, type, index)),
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

    private static unsafe Fin<Unit> NativeUpdate(ReplayHistoryData data, int index, GeometryBase geometry)
        => Native.Value<byte>((geometry.ObjectType, Index: index), _ => DocumentNative.rhino_history_result_update(
                (void*)ObjectPairs(data), index, (void*)Interop.NativeGeometryConstPointer(geometry)), geometry, data)
            .Map(static _ => unit);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pObjectPairArray")]
    private static extern ref nint ObjectPairs(ReplayHistoryData data);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Histories {

    // --- [GRAPH]

    public static IO<ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>>> Graph(RhinoDoc doc, Guid id)
        => GraphSearch.Reach(
                id,
                vertex => IO.lift(() => Conversions.Required(doc.Objects.FindId(vertex), subject: vertex).Map(found =>
                    Conversions.Rows(found.HistoryParents()).Map(parent => new SEquatableEdge<Guid>(parent, vertex))
                    + Conversions.Rows(found.HistoryChildren()).Map(child => new SEquatableEdge<Guid>(vertex, child)))),
                static edges => edges)
            .Map(static reached => reached.Graph)
            .OnMainThread;

    public static IO<(bool MissingAntecedents, bool Descendant, bool Antecedent)> Relation(RhinoDoc doc, Guid id, Guid other)
        => IO.lift(() => Native.Value<rhino_history_relation>((id, other), relation => DocumentNative.rhino_history_relation_read(
                new rhino_object { document = doc.RuntimeSerialNumber, id = id }, other, relation))
            .Map(static relation => (relation.missing_antecedents, relation.descendant, relation.antecedent))).OnMainThread;

    // --- [BREAKS]

    public static IO<int> Broken(BrokenCount count)
        => IO.lift(() => Native.Value<int>(nameof(Broken), held => DocumentNative.rhino_history_breaks_count(count.Resets, held))).OnMainThread;

    public static IO<Unit> ReportBroken(RhinoDoc doc, HistoryAction action, Command command)
        => IO.lift(() => Native.Value<byte>((action, command.Id), _ => DocumentNative.rhino_history_breaks_report(doc.RuntimeSerialNumber, action.Kind, command.Id)))
            .OnMainThread.Map(static _ => unit);

    // --- [UPDATES]

    public static IO<T> Paused<T>(RhinoDoc doc, HistoryPause pause, IO<T> body)
        => IO.lift(() => doc.RuntimeSerialNumber).OnMainThread.Bind(serial => pause.Switch(
            recording: () => Native.Acquire(serial, (session, handle) => {
                rhino_hold hold = new() { kind = rhino_hold_kind.history_recording, data = new() { document = serial } };
                return DocumentNative.rhino_hold_add(session, &hold, handle);
            }).Map(unit),
            replay: static () => Products.Acquired(IO.lift(static () => HistorySettings.UpdateEnabled).OnMainThread,
                    static prior => IO.lift(() => { HistorySettings.UpdateEnabled = prior; }).OnMainThread)
                .Bind(static _ => IO.lift(static () => { HistorySettings.UpdateEnabled = false; }).OnMainThread)))
            .Bind(_ => body).Bracket();

    public static IO<Unit> Replay(RhinoDoc doc)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rhino_history_replay(doc.RuntimeSerialNumber))).OnMainThread.Map(static _ => unit);

    // --- [PURGES]

    public static IO<(int Purged, Option<int> Hidden)> Purge(RhinoDoc doc, Option<ObjectTarget> objects = default)
        => objects.Match(
                Some: target => target.In(doc).Bind(found => IO.lift(() => (Purged: doc.PurgeObjectHistory(found), Hidden: Option<int>.None))),
                None: () => IO.lift(() => (Purged: doc.PurgeObjectHistory(out int hidden), Hidden: Some(hidden))))
            .OnMainThread;
}
