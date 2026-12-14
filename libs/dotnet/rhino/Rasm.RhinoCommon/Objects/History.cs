using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rhino.Runtime;
using QuikGraph;
using Rasm.RhinoCommon.Blocks;
using Rasm.RhinoCommon.Document;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record HistoryReplay(int Version) {
    public bool CopyOnReplace { get; init; }

    public bool ReplayOnAttributeChange { get; init; }

    public abstract IO<Unit> Replay(ReplayHistoryData data);
}

public sealed record HistoryDefinition<T>(int Version, HistoryKey<T> Inputs, Func<T, IO<Seq<GeometryBase>>> Build) : HistoryReplay(Version) where T : notnull {

    // --- [EXECUTION]

    public IO<Seq<Guid>> Run(RhinoDoc doc, Command command, T inputs, Option<ObjectAttributes> attributes)
        => (from built in Products.Acquired(Build(inputs))
            from supported in IO.lift(Products.Each(built, static (geometry, index) =>
                Fault.Unless(Recordable(geometry), RhinoReason.Unsupported, geometry.ObjectType, index)
                    .Bind(_ => Fault.Unless(geometry.IsValid, RhinoReason.Invalid, geometry.ObjectType, index))))
            from record in use(() => new HistoryRecord(command, Version) { CopyOnReplaceObject = CopyOnReplace })
            from written in Inputs.Write(doc, record, inputs)
            from placed in built.IsEmpty ? IO.pure(Seq<Guid>()) : Commits.Joined(doc, command.LocalName, Added(doc, record, attributes.ValueUnsafe(), built)).Uninterruptible()
            select placed).Bracket().OnUiThread();

    private static IO<Seq<Guid>> Added(RhinoDoc doc, HistoryRecord record, ObjectAttributes? attributes, Seq<GeometryBase> built)
        => built.Map(static (geometry, index) => (Geometry: geometry, Index: index)).FoldM(Seq<Guid>(), (placed, row) =>
            (IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(row.Geometry, attributes, record, reference: false)), row.Index))
                | @catch(error => Removed(doc, placed, error))).Map(placed.Add)).As();

    private static IO<Guid> Removed(RhinoDoc doc, Seq<Guid> placed, Error cause)
        => Products.Each(placed.Rev().Map(id => IO.lift(Fin<Unit> () =>
                Fault.Unless(doc.Objects.FindId(id) is not { } found || doc.Objects.Delete(found, quiet: true, ignoreModes: true), RhinoReason.Declined, id))))
            .MapFail(failed => Error.Many(Seq(cause, failed)))
            .Bind(_ => IO.fail<Guid>(cause));

    // --- [REPLAY]

    public override IO<Unit> Replay(ReplayHistoryData data)
        => (from version in IO.lift(() => Fault.Unless(data.HistoryVersion == Version, RhinoReason.Mismatched, data.HistoryVersion))
            from inputs in Inputs.Read(data)
            from built in Products.Acquired(Build(inputs))
            let held = data.Results
            from prepared in IO.lift(Products.Each(built, (geometry, index) => Prepared(data, held.ElementAtOrDefault(index), geometry, index)))
            from resized in when(prepared.Count != held.Length, IO.lift(() =>
                data.UpdateResultArray(Enumerable.Range(0, prepared.Count).Select(index => held.ElementAtOrDefault(index))))).As()
            let targets = data.Results
            from matched in IO.lift(Fault.Unless(targets.Length == prepared.Count, RhinoReason.Mismatched, targets.Length))
            from updated in prepared.Map((replace, index) => IO.lift(() => replace(targets[index]))).TraverseM(static update => update).As()
            select unit).Bracket().OnUiThread();

    private static Fin<Func<ReplayHistoryResult, Fin<Unit>>> Prepared(ReplayHistoryData data, ReplayHistoryResult? result, GeometryBase geometry, int index)
        => from valid in Fault.Unless(geometry.IsValid, RhinoReason.Invalid, geometry.ObjectType, index)
           from kept in Fault.Unless(
               result?.ExistingObject is not { } existing || existing.GetType().Assembly == typeof(RhinoObject).Assembly || existing.ObjectType == geometry.ObjectType,
               RhinoReason.Unsupported, geometry.ObjectType, index)
           from replace in OperatingSystem.IsMacOSVersionAtLeast(27) && (geometry.ObjectType is ObjectType.MorphControl or ObjectType.Cage || geometry is Centermark or OrdinateDimension)
               ? NativeReplacement(data, index, geometry)
               : Optional(Replacement(geometry)).ToFin(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType, index))
                   .Map<Func<ReplayHistoryResult, Fin<Unit>>>(update => held => Fault.Unless(update(held), RhinoReason.Declined, geometry.ObjectType, index))
           select replace;

    private static bool Recordable(GeometryBase geometry) => geometry is ClippingPlaneSurface or MorphControl or Centermark or OrdinateDimension || Replacement(geometry) is not null;

    private static Func<ReplayHistoryResult, bool>? Replacement(GeometryBase geometry)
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
            ClippingPlaneSurface clip => clip.ViewportIds() is [_, ..] views
                ? result => result.UpdateToClippingPlane(
                    clip.Plane with { Origin = clip.PointAt(clip.Domain(0).T0, clip.Domain(1).T0) }, clip.Domain(0).Length, clip.Domain(1).Length, views, attributes: null)
                : null,
            Surface surface => result => result.UpdateToSurface(surface, attributes: null),
            Curve curve => result => result.UpdateToCurve(curve, attributes: null),
            _ => null,
        };

    [SupportedOSPlatform("macos")]
    private static unsafe Func<ReplayHistoryResult, Fin<Unit>> NativeReplacement(ReplayHistoryData data, int index, GeometryBase geometry)
        => _ => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_history_result_update(
                (void*)ObjectPairs(data), index, (void*)Interop.NativeGeometryConstPointer(geometry));
            GC.KeepAlive(geometry);
            GC.KeepAlive(data);
            return status.ToFin(geometry.ObjectType, unit, index);
        };

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pObjectPairArray")]
    private static extern ref nint ObjectPairs(ReplayHistoryData data);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Histories {

    [SupportedOSPlatform("macos")]
    public static unsafe IO<T> PauseRecording<T>(RhinoDoc doc, IO<T> body)
        => Native.Acquire(doc.RuntimeSerialNumber, (session, handle) => NativeMethods.rasm_rhino_document_history_pause_add(session, doc.RuntimeSerialNumber, handle))
            .Bind(_ => body).Bracket();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Update(RhinoDoc doc)
        => Native.Call<Unit>(doc.RuntimeSerialNumber, (_, _) => NativeMethods.rasm_rhino_document_history_replay(doc.RuntimeSerialNumber));

    [SupportedOSPlatform("macos")]
    public static unsafe IO<bool> MissingAntecedents(RhinoDoc doc, Guid objectId)
        => Native.Call<byte>(objectId, (_, missing) => NativeMethods.rasm_rhino_document_history_missing(
            new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = objectId }, missing)).Map(static found => found is not 0);

    public static IO<ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>>> Graph(RhinoDoc doc, Guid id)
        => Graphs.Reached(
                id,
                vertex => IO.lift(() => Conversions.Required(doc.Objects.FindId(vertex)).Map(found =>
                    toSeq(found.HistoryParents()).Map(parent => new SEquatableEdge<Guid>(parent, vertex)) + toSeq(found.HistoryChildren()).Map(child => new SEquatableEdge<Guid>(vertex, child)))),
                static edges => edges)
            .Map(static reached => reached.Graph);
}
