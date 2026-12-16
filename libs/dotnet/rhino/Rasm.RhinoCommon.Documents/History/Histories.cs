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
    public static readonly HistoryAction Command = new(rasm_rhino_history_action.command);
    public static readonly HistoryAction Drag = new(rasm_rhino_history_action.drag);

    internal rasm_rhino_history_action Kind { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct HistoryRelation(bool MissingAntecedents, bool Descendant, bool Antecedent);

public abstract record HistoryReplay(int Version) {
    public bool CopyOnReplace { get; init; }

    public bool ReplayOnAttributeChange { get; init; }

    public abstract IO<Unit> Replay(ReplayHistoryData data);
}

public sealed record HistoryDefinition<T>(int Version, HistoryKey<T> Inputs, Func<T, IO<Seq<GeometryBase>>> Build) : HistoryReplay(Version) where T : notnull {

    // --- [EXECUTION]

    public IO<Seq<Guid>> Run(RhinoDoc doc, Command command, T inputs, Option<ObjectAttributes> attributes = default)
        => (from built in Products.Acquired(Build(inputs))
            from supported in IO.lift(() => Products.Each(built, static (geometry, index) =>
                Fault.Unless(geometry.IsValid, RhinoReason.Invalid, geometry.ObjectType, index).Bind(_ => Replacement(geometry, index))))
            from record in use(() => new HistoryRecord(command, Version) { CopyOnReplaceObject = CopyOnReplace })
            from written in Inputs.Write(doc, record, inputs)
            from placed in ObjectEdits.Add(doc, built.Map(geometry => new GeometryPair(geometry, attributes)), Some(record)).Uninterrupted
            select placed).Bracket().OnMainThread;

    // --- [REPLAY]

    public override IO<Unit> Replay(ReplayHistoryData data)
        => (from version in IO.lift(() => Fault.Unless(data.HistoryVersion == Version, RhinoReason.Mismatched, data.HistoryVersion))
            from inputs in Inputs.Read(data)
            from built in Products.Acquired(Build(inputs))
            let held = data.Results
            from prepared in IO.lift(() => Products.Each(built, (geometry, index) => Prepared(held.ElementAtOrDefault(index), geometry, index)))
            from resized in when(prepared.Count != held.Length, IO.lift(() =>
                data.UpdateResultArray(Enumerable.Range(0, prepared.Count).Select(index => held.ElementAtOrDefault(index))))).As()
            from matched in IO.lift(() => Fault.Unless(data.Results.Length == prepared.Count, RhinoReason.Mismatched, data.Results.Length))
            from updated in prepared.Map((replace, index) => (Replace: replace, Index: index)).MapM(row => IO.lift(() => row.Replace(data, row.Index)))
            select unit).Bracket().OnMainThread;

    private static Fin<Func<ReplayHistoryData, int, Fin<Unit>>> Prepared(ReplayHistoryResult? result, GeometryBase geometry, int index)
        => from valid in Fault.Unless(geometry.IsValid, RhinoReason.Invalid, geometry.ObjectType, index)
           from kept in Fault.Unless(
               result is not { ExistingObject: CustomCurveObject or CustomMeshObject or CustomBrepObject or CustomPointObject } || result.ExistingObject.ObjectType == geometry.ObjectType,
               RhinoReason.Unsupported, geometry.ObjectType, index)
           from replace in Replacement(geometry, index)
           select replace;

    private static Fin<Func<ReplayHistoryData, int, Fin<Unit>>> Replacement(GeometryBase geometry, int index)
        => (geometry.ObjectType is ObjectType.MorphControl or ObjectType.Cage || geometry is Centermark or OrdinateDimension, Optional(HostUpdate(geometry))) switch {
            (true, _) when Native.Available => Fin.Succ<Func<ReplayHistoryData, int, Fin<Unit>>>((data, at) => NativeUpdate(data, at, geometry)),
            (true, _) => Fault.Of(RhinoReason.Unavailable, geometry.ObjectType, index),
            (false, var update) => update
                .Map<Func<ReplayHistoryData, int, Fin<Unit>>>(updated => (data, at) => Fault.Unless(updated(data.Results[at]), RhinoReason.Declined, geometry.ObjectType, index))
                .ToFin(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType, index)),
        };

    private static Func<ReplayHistoryResult, bool>? HostUpdate(GeometryBase geometry)
        => geometry switch {
            Point point => result => result.UpdateToPoint(point.Location, attributes: null),
            PointCloud cloud => result => result.UpdateToPointCloud(cloud, attributes: null),
            TextDot dot => result => result.UpdateToTextDot(dot, attributes: null),
            LinearDimension dimension => result => result.UpdateToLinearDimension(dimension, attributes: null),
            RadialDimension dimension => result => result.UpdateToRadialDimension(dimension, attributes: null),
            AngularDimension dimension => result => result.UpdateToAngularDimension(dimension, attributes: null),
            TextEntity text => result => result.UpdateToText(text, attributes: null),
            Leader leader => result => result.UpdateToLeader(leader, attributes: null),
            Hatch hatch => result => result.UpdateToHatch(hatch, attributes: null),
            InstanceReferenceGeometry instance => result => result.UpdateToInstanceReferenceGeometry(instance, attributes: null),
            SubD subd => result => result.UpdateToSubD(subd, attributes: null),
            Mesh mesh => result => result.UpdateToMesh(mesh, attributes: null),
            Extrusion extrusion => result => result.UpdateToExtrusion(extrusion, attributes: null),
            Brep brep => result => result.UpdateToBrep(brep, attributes: null),
            ClippingPlaneSurface clip => !clip.PlaneDepthEnabled && !clip.ParticipationListsEnabled && clip.ViewportIds() is [_, ..] views
                ? result => result.UpdateToClippingPlane(
                    clip.Plane with { Origin = clip.PointAt(clip.Domain(0).T0, clip.Domain(1).T0) }, clip.Domain(0).Length, clip.Domain(1).Length, views, attributes: null)
                : null,
            Surface surface => result => result.UpdateToSurface(surface, attributes: null),
            Curve curve => result => result.UpdateToCurve(curve, attributes: null),
            _ => null,
        };

    private static unsafe Fin<Unit> NativeUpdate(ReplayHistoryData data, int index, GeometryBase geometry)
        => Native.Value<byte>((geometry.ObjectType, Index: index), _ => DocumentNative.rasm_rhino_history_result_update(
                (void*)ObjectPairs(data), index, (void*)Interop.NativeGeometryConstPointer(geometry)), geometry, data)
            .Map(static _ => unit);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pObjectPairArray")]
    private static extern ref nint ObjectPairs(ReplayHistoryData data);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Histories {

    // --- [GRAPH]

    public static IO<ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>>> Graph(RhinoDoc doc, Guid id)
        => GraphTraversals.Reached(
                id,
                vertex => IO.lift(() => Conversions.Required(doc.Objects.FindId(vertex), subject: vertex).Map(found =>
                    toSeq(found.HistoryParents()).Map(parent => new SEquatableEdge<Guid>(parent, vertex))
                    + toSeq(found.HistoryChildren()).Map(child => new SEquatableEdge<Guid>(vertex, child)))),
                static edges => edges)
            .Map(static reached => reached.Graph)
            .OnMainThread;

    public static IO<HistoryRelation> Relation(RhinoDoc doc, Guid id, Guid other)
        => IO.lift(() => Native.Value<rasm_rhino_history_relation>((id, other), relation => DocumentNative.rasm_rhino_history_relation_read(
                new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = id }, other, relation))
            .Map(static relation => new HistoryRelation(relation.missing_antecedents, relation.descendant, relation.antecedent))).OnMainThread;

    // --- [BREAKS]

    public static IO<int> Broken(BrokenCount count)
        => IO.lift(() => Native.Value<int>(nameof(Broken), held => DocumentNative.rasm_rhino_history_breaks_count(count.Resets, held))).OnMainThread;

    public static IO<Unit> ReportBroken(RhinoDoc doc, HistoryAction action, Command command)
        => IO.lift(() => Native.Value<byte>((action, command.Id), _ => DocumentNative.rasm_rhino_history_breaks_report(doc.RuntimeSerialNumber, action.Kind, command.Id)))
            .OnMainThread.Map(static _ => unit);

    // --- [UPDATES]

    public static IO<T> Paused<T>(RhinoDoc doc, HistoryPause pause, IO<T> body)
        => pause.Switch(
            (Document: doc.RuntimeSerialNumber, Body: body),
            recording: static held => Native.Acquire(held.Document, (session, handle) => {
                rasm_rhino_hold hold = new() { kind = rasm_rhino_hold_kind.history_recording, data = new() { document = held.Document } };
                return DocumentNative.rasm_rhino_hold_add(session, &hold, handle);
            }).Bind(_ => held.Body).Bracket(),
            replay: static held => Products.Changed(static () => HistorySettings.UpdateEnabled, static enabled => HistorySettings.UpdateEnabled = enabled, value: false)
                .Bind(_ => held.Body)
                .Bracket());

    public static IO<Unit> Replay(RhinoDoc doc)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rasm_rhino_history_replay(doc.RuntimeSerialNumber))).OnMainThread.Map(static _ => unit);

    // --- [PURGES]

    public static IO<(int Purged, Option<int> Hidden)> Purge(RhinoDoc doc, Option<ObjectTarget> objects = default)
        => objects.Match(
                Some: target => target.In(doc).Bind(found => IO.lift(() => (Purged: doc.PurgeObjectHistory(found), Hidden: Option<int>.None))),
                None: () => IO.lift(() => (Purged: doc.PurgeObjectHistory(out int hidden), Hidden: Some(hidden))))
            .OnMainThread;
}
