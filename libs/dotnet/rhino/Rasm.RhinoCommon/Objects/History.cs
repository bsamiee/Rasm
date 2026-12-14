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
                Fault.Unless(Represented(geometry, index).Recordable, RhinoReason.Unsupported, geometry.ObjectType, index)
                    .Bind(_ => Fault.Unless(geometry.IsValid, RhinoReason.Invalid, geometry.ObjectType, index))))
            from record in use(() => new HistoryRecord(command, Version) { CopyOnReplaceObject = CopyOnReplace })
            from written in Inputs.Write(doc, record, inputs)
            from placed in built.IsEmpty ? IO.pure(Seq<Guid>()) : Placed(doc, command, record, attributes.ValueUnsafe(), built)
            select placed).Bracket().OnUiThread();

    private static IO<Seq<Guid>> Placed(RhinoDoc doc, Command command, HistoryRecord record, ObjectAttributes? attributes, Seq<GeometryBase> built)
        => IO.lift(() => doc.UndoRecordingEnabled && !doc.UndoRecordingIsActive && !Command.InCommand())
            .Bind(ownsUndo => ownsUndo
                ? Commits.Commit(doc, command.LocalName, new RedrawPolicy.Silent(), Added(doc, record, attributes, built, IO.pure)).Map(static committed => committed.Value)
                : Reverting(doc, noted => Added(doc, record, attributes, built, noted)))
            .Uninterruptible();

    private static IO<Seq<Guid>> Reverting(RhinoDoc doc, Func<Func<Guid, IO<Guid>>, IO<Seq<Guid>>> add)
        => from placed in atomIO(Seq<Guid>())
           from added in add(id => IO.lift(() => placed.Swap(held => id.Cons(held))).Map(_ => id)) | @catch(error => Removed(doc, placed.Value, error))
           select added;

    private static IO<Seq<Guid>> Removed(RhinoDoc doc, Seq<Guid> placed, Error cause)
        => Products.Each(placed.Map(id => IO.lift(Fin<Unit> () =>
                Fault.Unless(doc.Objects.FindId(id) is not { } found || doc.Objects.Delete(found, quiet: true, ignoreModes: true), RhinoReason.Declined, id))))
            .MapFail(failed => Error.Many(Seq(cause, failed)))
            .Bind(_ => IO.fail<Seq<Guid>>(cause));

    private static IO<Seq<Guid>> Added(RhinoDoc doc, HistoryRecord record, ObjectAttributes? attributes, Seq<GeometryBase> built, Func<Guid, IO<Guid>> noted)
        => built.Map((geometry, index) => IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, attributes, record, reference: false)), index))
                .Bind(noted))
            .TraverseM(static added => added).As();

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
        => Fault.Unless(geometry.IsValid, RhinoReason.Invalid, geometry.ObjectType, index).Bind(_ => (result?.ExistingObject is not { } existing || existing.GetType().Assembly == typeof(RhinoObject).Assembly || existing.ObjectType == geometry.ObjectType)
            && Represented(geometry, index, data).Replace is { } replace
                ? Fin.Succ(replace)
                : Fault.Of(RhinoReason.Unsupported, geometry.ObjectType, index));

    private static (bool Recordable, Func<ReplayHistoryResult, Fin<Unit>>? Replace) Represented(GeometryBase geometry, int index, ReplayHistoryData? data = null) {
        Fin<Unit> Accepted(bool accepted) => Fault.Unless(accepted, RhinoReason.Declined, geometry.ObjectType, index);

        Func<ReplayHistoryResult, Fin<Unit>>? Clipping(ClippingPlaneSurface clip) {
            Interval u = clip.Domain(0);
            Interval v = clip.Domain(1);
            Plane plane = new(clip.PointAt(u.T0, v.T0), clip.Plane.XAxis, clip.Plane.YAxis);
            Guid[] views = clip.ViewportIds();
            return views is [] ? null : result => Accepted(result.UpdateToClippingPlane(plane, u.Length, v.Length, views, attributes: null));
        }

        return geometry switch {
            _ when data is not null && OperatingSystem.IsMacOSVersionAtLeast(27)
                && (geometry.ObjectType is ObjectType.MorphControl or ObjectType.Cage || geometry is Centermark or OrdinateDimension) =>
                (geometry.ObjectType is not ObjectType.Cage, NativeReplacement(data, index, geometry)),
            Point point => (true, result => Accepted(result.UpdateToPoint(point.Location, attributes: null))),
            PointCloud cloud => (true, result => Accepted(result.UpdateToPointCloud(cloud, attributes: null))),
            TextDot dot => (true, result => Accepted(result.UpdateToTextDot(dot, attributes: null))),
            LinearDimension dimension => (true, result => Accepted(result.UpdateToLinearDimension(dimension, attributes: null))),
            RadialDimension dimension => (true, result => Accepted(result.UpdateToRadialDimension(dimension, attributes: null))),
            AngularDimension dimension => (true, result => Accepted(result.UpdateToAngularDimension(dimension, attributes: null))),
            TextEntity text => (true, result => Accepted(result.UpdateToText(text, attributes: null))),
            Leader leader => (true, result => Accepted(result.UpdateToLeader(leader, attributes: null))),
            Hatch hatch => (true, result => Accepted(result.UpdateToHatch(hatch, attributes: null))),
            InstanceReferenceGeometry instance => (true, result => Accepted(result.UpdateToInstanceReferenceGeometry(instance, attributes: null))),
            SubD subd => (true, result => Accepted(result.UpdateToSubD(subd, attributes: null))),
            Mesh mesh => (true, result => Accepted(result.UpdateToMesh(mesh, attributes: null))),
            Extrusion extrusion => (true, result => Accepted(result.UpdateToExtrusion(extrusion, attributes: null))),
            Brep brep => (true, result => Accepted(result.UpdateToBrep(brep, attributes: null))),
            ClippingPlaneSurface clip => (true, data is null ? null : Clipping(clip)),
            Surface surface => (true, result => Accepted(result.UpdateToSurface(surface, attributes: null))),
            Curve curve => (true, result => Accepted(result.UpdateToCurve(curve, attributes: null))),
            MorphControl or Centermark or OrdinateDimension => (true, null),
            _ => (false, null),
        };
    }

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
