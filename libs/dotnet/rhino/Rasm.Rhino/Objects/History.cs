using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rhino.Runtime;
using QuikGraph;
using Rasm.Rhino.Blocks;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;

namespace Rasm.Rhino.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record HistoryReplay(int Version) {
    public bool CopyOnReplace { get; init; }

    public bool ReplayOnAttributeChange { get; init; }

    public abstract IO<Unit> Replay(ReplayHistoryData data);
}

public sealed record HistoryDefinition<T>(int Version, HistoryKey<T> Inputs, Func<T, IO<Seq<GeometryBase>>> Build) : HistoryReplay(Version) where T : notnull {

    // --- [EXECUTION]

    public IO<Seq<Guid>> Run(RhinoDoc doc, Command command, T inputs, Option<ObjectAttributes> attributes) =>
        (from record in use(() => new HistoryRecord(command, Version) { CopyOnReplaceObject = CopyOnReplace })
         from built in Products.Acquired(Build(inputs))
         from written in Inputs.Write(doc, record, inputs)
         from placed in IO.lift(Products.Each(built, (geometry, index) =>
             Conversions.Required(Conversions.Present(geometry is MorphControl control
                 ? doc.Objects.AddMorphControl(control, attributes.ValueUnsafe(), record, reference: false)
                 : doc.Objects.Add(geometry, attributes.ValueUnsafe(), record, reference: false)), index)))
         select placed).Bracket().OnUiThread();

    // --- [REPLAY]

    public override IO<Unit> Replay(ReplayHistoryData data) =>
        (from version in IO.lift(() => Fault.Unless(data.HistoryVersion == Version, RhinoReason.Mismatched, data.HistoryVersion))
         from inputs in Inputs.Read(data)
         from built in Products.Acquired(Build(inputs))
         let held = data.Results
         from resized in when(built.Count != held.Length, IO.lift(() =>
             data.UpdateResultArray(Enumerable.Range(0, built.Count).Select(index => held.ElementAtOrDefault(index))))).As()
         let targets = data.Results
         from matched in IO.lift(Fault.Unless(targets.Length == built.Count, RhinoReason.Mismatched, targets.Length))
         from updated in IO.lift(Products.Each(built, (geometry, index) => Replaced(data, targets[index], geometry, index)))
         select unit).Bracket().OnUiThread();

    private static Fin<Unit> Replaced(ReplayHistoryData data, ReplayHistoryResult result, GeometryBase geometry, int index) =>
        geometry switch {
            _ when result.ExistingObject is { } existing && existing.GetType().Assembly != typeof(RhinoObject).Assembly && existing.ObjectType != geometry.ObjectType =>
                Fault.Of(RhinoReason.Unsupported, geometry.ObjectType, index),
            _ when OperatingSystem.IsMacOSVersionAtLeast(27) && geometry.ObjectType is ObjectType.MorphControl or ObjectType.Cage =>
                UpdateControl(data, index, geometry),
            _ => (geometry switch {
                Point point => Some(result.UpdateToPoint(point.Location, attributes: null)),
                PointCloud cloud => Some(result.UpdateToPointCloud(cloud, attributes: null)),
                TextDot dot => Some(result.UpdateToTextDot(dot, attributes: null)),
                LinearDimension dimension => Some(result.UpdateToLinearDimension(dimension, attributes: null)),
                RadialDimension dimension => Some(result.UpdateToRadialDimension(dimension, attributes: null)),
                AngularDimension dimension => Some(result.UpdateToAngularDimension(dimension, attributes: null)),
                TextEntity text => Some(result.UpdateToText(text, attributes: null)),
                Leader leader => Some(result.UpdateToLeader(leader, attributes: null)),
                Hatch hatch => Some(result.UpdateToHatch(hatch, attributes: null)),
                InstanceReferenceGeometry instance => Some(result.UpdateToInstanceReferenceGeometry(instance, attributes: null)),
                SubD subd => Some(result.UpdateToSubD(subd, attributes: null)),
                Mesh mesh => Some(result.UpdateToMesh(mesh, attributes: null)),
                Extrusion extrusion => Some(result.UpdateToExtrusion(extrusion, attributes: null)),
                Brep brep => Some(result.UpdateToBrep(brep, attributes: null)),
                ClippingPlaneSurface clip => Some(result.UpdateToClippingPlane(new Plane(clip.PointAt(clip.Domain(0).T0, clip.Domain(1).T0), clip.Plane.XAxis, clip.Plane.YAxis), clip.Domain(0).Length, clip.Domain(1).Length, clip.ViewportIds(), attributes: null)),
                Surface surface => Some(result.UpdateToSurface(surface, attributes: null)),
                Curve curve => Some(result.UpdateToCurve(curve, attributes: null)),
                _ => Option<bool>.None,
            }).Match(
                Some: accepted => Fault.Unless(accepted, RhinoReason.Declined, geometry.ObjectType, index),
                None: () => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType, index)),
        };

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> UpdateControl(ReplayHistoryData data, int index, GeometryBase control) {
        rasm_rhino_status status = NativeMethods.rasm_rhino_document_history_control_update(
            (void*)ObjectPairs(data), index, (void*)Interop.NativeGeometryConstPointer(control));
        GC.KeepAlive(control);
        GC.KeepAlive(data);
        return status.ToFin(control.ObjectType, unit, index);
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pObjectPairArray")]
    private static extern ref nint ObjectPairs(ReplayHistoryData data);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Histories {

    [SupportedOSPlatform("macos")]
    public static unsafe IO<T> PauseRecording<T>(RhinoDoc doc, IO<T> body) =>
        Native.Acquire(doc.RuntimeSerialNumber, (session, handle) => NativeMethods.rasm_rhino_document_history_pause_add(session, doc.RuntimeSerialNumber, handle))
            .Bind(_ => body).Bracket();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Update(RhinoDoc doc) =>
        Native.Call<Unit>(doc.RuntimeSerialNumber, (_, _) => NativeMethods.rasm_rhino_document_history_replay(doc.RuntimeSerialNumber));

    [SupportedOSPlatform("macos")]
    public static unsafe IO<bool> MissingAntecedents(RhinoDoc doc, Guid objectId) =>
        Native.Call<byte>(objectId, (_, missing) => NativeMethods.rasm_rhino_document_history_missing(
            new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = objectId }, missing)).Map(static found => found is not 0);

    public static IO<ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>>> Graph(RhinoDoc doc, Guid id) =>
        Graphs.Reached(
                id,
                vertex => IO.lift(() => Conversions.Required(doc.Objects.FindId(vertex)).Map(found =>
                    toSeq(found.HistoryParents()).Map(parent => new SEquatableEdge<Guid>(parent, vertex)) + toSeq(found.HistoryChildren()).Map(child => new SEquatableEdge<Guid>(vertex, child)))),
                static edges => edges)
            .Map(static reached => reached.Graph);
}
