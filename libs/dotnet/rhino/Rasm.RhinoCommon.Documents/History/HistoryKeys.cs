using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.History;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PolyEdgeSegment(
    Guid Object, ComponentIndex Component, Interval RealCurve, Interval SubCurve, Interval Proxy, Interval SegmentEdge, Interval SegmentTrim,
    bool Reversed);

public sealed record PolyEdge(Seq<PolyEdgeSegment> Segments, Seq<double> Parameters, int EvaluationMode);

public sealed record SubDChain(Guid SubD, Seq<int> Edges);

internal sealed unsafe class HistoryReadContext(ReplayHistoryData data, bool composed) {
    private Fin<int>? _tableIndex;

    internal ReplayHistoryData Data { get; } = data;

    internal Fin<Seq<T>> Read<TRow, T>(rhino_history_value_kind kind, int slot, Func<TRow, T> read) where TRow : unmanaged
        => FromRecord((serial, id, index) => Native.Rows(slot, read, rows => index.Match(
            found => DocumentNative.rhino_history_values_read_at(serial, found, kind, slot, *rows),
            () => DocumentNative.rhino_history_values_read(serial, id, kind, slot, *rows)), Data));

    internal Fin<Seq<GeometryBase>> ReadGeometry(int slot)
        => FromRecord((serial, id, index) => Native.GeometryRows<nint, GeometryBase>(slot,
            (_, geometry) => Conversions.Required(geometry, subject: slot), rows => index.Match(
                found => DocumentNative.rhino_history_geometries_read_at(serial, found, slot, *rows),
                () => DocumentNative.rhino_history_geometries_read(serial, id, slot, *rows)), Data));

    private Fin<T> FromRecord<T>(Func<uint, Guid, Option<int>, Fin<T>> read) {
        Guid id = Data.RecordId;
        return Conversions.Required(Data.Document, subject: id).Bind(doc => {
            uint serial = doc.RuntimeSerialNumber;
            return composed
                ? (_tableIndex ??= Native.Value<int>(id, index => DocumentNative.rhino_history_record_find(serial, id, index), Data))
                    .Bind(index => read(serial, id, Some(index)))
                : read(serial, id, None);
        });
    }
}

public sealed class HistoryKey<T> where T : notnull {

    // --- [STATE]

    private readonly int _slots;
    private readonly Func<int, RhinoDoc, HistoryRecord, T, IO<Unit>> _write;
    private readonly Func<int, HistoryReadContext, IO<T>> _read;

    internal HistoryKey(int slots, Func<int, RhinoDoc, HistoryRecord, T, IO<Unit>> write, Func<int, HistoryReadContext, IO<T>> read)
        => (_slots, _write, _read) = (slots, write, read);

    // --- [RECORDS]

    public IO<Unit> Write(RhinoDoc doc, HistoryRecord record, T value) => _write(0, doc, record, value).OnMainThread;

    public IO<T> Read(ReplayHistoryData data) => IO.lift(() => new HistoryReadContext(data, _slots > 1)).Bind(context => _read(0, context)).OnMainThread;

    // --- [COMPOSITION]

    public HistoryKey<T> At(int slot) {
        return new(
            Address(0).Map(start => start + _slots).IfFail(_slots),
            (offset, doc, record, value) => IO.lift(Address(offset)).Bind(start => _write(start, doc, record, value)),
            (offset, context) => IO.lift(Address(offset)).Bind(start => _read(start, context)));

        Fin<int> Address(int offset)
            => Fault.Unless(slot >= 0 && slot <= int.MaxValue - _slots - offset, RhinoReason.OutOfRange, (offset, slot)).Map(_ => offset + slot);
    }

    public HistoryKey<Option<T>> Optional
        => new(
            _slots,
            (slot, doc, record, value) => value.Match(Some: held => _write(slot, doc, record, held), None: static () => unitIO),
            (slot, context) => _read(slot, context).Map(Some)
                | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<T>.None)));

    public HistoryKey<(T First, TNext Second)> Zip<TNext>(HistoryKey<TNext> next) where TNext : notnull
        => new(
            checked(_slots + next._slots),
            (slot, doc, record, value) => _write(slot, doc, record, value.First) >> next._write(slot + _slots, doc, record, value.Second),
            (slot, context) => from first in _read(slot, context)
                               from second in next._read(slot + _slots, context)
                               select (first, second));

    public HistoryKey<TOut> Map<TOut>(Func<T, Fin<TOut>> to, Func<TOut, T> from) where TOut : notnull
        => new(_slots,
            (slot, doc, record, value) => IO.lift(() => from(value)).Bind(decoded => _write(slot, doc, record, decoded)),
            (slot, context) => _read(slot, context).Bind(value => IO.lift(() => to(value))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class HistoryKey {

    // --- [VALUES]

    public static HistoryKey<bool> Bool { get; }
        = Plain<bool>(static record => record.SetBool, static data => data.TryGetBool);

    public static HistoryKey<int> Int { get; }
        = Plain<int>(static record => record.SetInt, static data => data.TryGetInt);

    public static HistoryKey<double> Double { get; }
        = Plain<double>(static record => record.SetDouble, static data => data.TryGetDouble);

    public static HistoryKey<Point3d> Point3d { get; }
        = Plain<Point3d>(static record => record.SetPoint3d, static data => data.TryGetPoint3d);

    public static HistoryKey<Vector3d> Vector3d { get; }
        = Plain<Vector3d>(static record => record.SetVector3d, static data => data.TryGetVector3d);

    public static HistoryKey<Transform> Transform { get; }
        = Plain<Transform>(static record => record.SetTransorm, static data => data.TryGetTransform);

    public static HistoryKey<Color> Color { get; }
        = Plain<Color>(static record => record.SetColor, static data => data.TryGetColor);

    public static HistoryKey<Guid> Guid { get; }
        = Plain<Guid>(static record => record.SetGuid, static data => data.TryGetGuid);

    public static HistoryKey<string> String { get; }
        = Plain<string>(static record => record.SetString, static data => data.TryGetString);

    public static HistoryKey<Seq<int>> Ints { get; }
        = Sequence<int>(static record => record.SetInts, static data => data.TryGetInts);

    public static HistoryKey<Seq<double>> Doubles { get; }
        = Sequence<double>(static record => record.SetDoubles, static data => data.TryGetDoubles);

    public static HistoryKey<Seq<Guid>> Guids { get; }
        = Sequence<Guid>(static record => record.SetGuids, static data => data.TryGetGuids);

    // --- [ARRAYS]

    public static HistoryKey<Seq<Transform>> Transforms { get; }
        = Many<Transform, Transform>(rhino_history_value_kind.transforms,
            static (id, _, record, values) => IO.lift(() => Written(record, id, rhino_history_value_kind.transforms, values)),
            static row => row);

    public static HistoryKey<Seq<bool>> Bools { get; }
        = ArrayKey<bool, bool>(rhino_history_value_kind.bools, static record => record.SetBools, static row => row);

    public static HistoryKey<Seq<Point3d>> Points { get; }
        = ArrayKey<Point3d, Point3d>(rhino_history_value_kind.points, static record => record.SetPoint3ds, static row => row);

    public static HistoryKey<Seq<Vector3d>> Vectors { get; }
        = ArrayKey<Vector3d, Vector3d>(rhino_history_value_kind.vectors, static record => record.SetVector3ds, static row => row);

    public static HistoryKey<Seq<Color>> Colors { get; }
        = ArrayKey<rhino_color, Color>(rhino_history_value_kind.colors, static record => record.SetColors, Native.Argb);

    public static HistoryKey<Seq<string>> Strings { get; }
        = ArrayKey<rhino_text, string>(rhino_history_value_kind.strings, static record => record.SetStrings, Native.Text);

    public static HistoryKey<Seq<GeometryBase>> Geometries { get; }
        = new(1, static (id, _, record, values) => IO.lift(() => Pinned(record, id, values)), static (id, context) => Adopted(context, id));

    public static HistoryKey<T> Geometry<T>() where T : GeometryBase
        => new(
            1,
            static (id, _, record, value) => value switch {
                Curve curve => Calls.Accepted(() => record.SetCurve(id, curve)),
                Surface surface => Calls.Accepted(() => record.SetSurface(id, surface)),
                Brep brep => Calls.Accepted(() => record.SetBrep(id, brep)),
                Mesh mesh => Calls.Accepted(() => record.SetMesh(id, mesh)),
                _ => IO.lift(() => Pinned(record, id, Seq<GeometryBase>(value))),
            },
            static (id, context) => Adopted(context, id)
                .Bind(rows => IO.lift(() => rows switch {
                    [var found] => Conversions.Cast<T>(found, id),
                    _ => Fault.Of(RhinoReason.Mismatched, (id, rows.Count)),
                })));

    // --- [CHAINS]

    public static HistoryKey<Seq<PolyEdge>> EdgeChain { get; }
        = Many<rhino_poly_edge, PolyEdge>(
            rhino_history_value_kind.poly_edges,
            static (id, doc, record, values) => IO.lift(() => Chained(record, id, doc, values)),
            static row => new PolyEdge(
                LanguageExt.Seq.createRange(new ReadOnlySpan<rhino_curve_proxy>(row.segments, checked((int)row.segment_count))).Map(static segment => new PolyEdgeSegment(
                    segment.curve.@object.id, segment.curve.component, segment.real_curve, segment.sub_curve, segment.proxy, segment.segment_edge, segment.segment_trim,
                    segment.reversed)).Strict(),
                LanguageExt.Seq.createRange(new ReadOnlySpan<double>(row.parameters, checked((int)row.parameter_count))),
                row.evaluation_mode));

    public static HistoryKey<Seq<SubDChain>> SubDEdgeChain { get; }
        = Many<rhino_subd_edge_chain, SubDChain>(
            rhino_history_value_kind.subd_edge_chains,
            static (id, doc, record, values) => IO.lift(() => Chained(record, id, doc, values)),
            static row => new SubDChain(row.subd.id, LanguageExt.Seq.createRange(new ReadOnlySpan<int>(row.edges, checked((int)row.count)))));

    // --- [REFERENCES]

    public static HistoryKey<PickCapture> ObjRef { get; }
        = new(1, static (id, doc, record, target) => Referenced(doc, target, reference => Calls.Accepted(() => record.SetObjRef(id, reference))),
            static (id, context) => Captured(context.Data, id));

    public static HistoryKey<Seq<PickCapture>> ObjRefs { get; }
        = new(
            1,
            static (id, doc, record, targets) => IO.lift(() => WriteObjRefs(doc, record, id, targets)),
            static (id, context) => ReadObjects(id, context, PickCapture.Of));

    public static HistoryKey<(PickCapture Target, T Held)> Object<T>(Func<RhinoObject, Fin<T>> read) where T : notnull
        => new(
            1,
            static (id, doc, record, value) => Referenced(doc, value.Target, reference => Calls.Accepted(() => record.SetObjRef(id, reference))),
            (id, context) => use(Calls.Of(() => context.Data.GetRhinoObjRef(id))).Bind(reference => HeldObject(reference, read)).Bracket());

    public static HistoryKey<Seq<(PickCapture Target, T Held)>> Objects<T>(Func<RhinoObject, Fin<T>> read) where T : notnull
        => new(
            1,
            static (id, doc, record, values) => IO.lift(() => WriteObjRefs(doc, record, id, values.Map(static value => value.Target).Strict())),
            (id, context) => ReadObjects(id, context, reference => HeldObject(reference, read)));

    private static IO<Seq<T>> ReadObjects<T>(int slot, HistoryReadContext context, Func<ObjRef, IO<T>> read)
        => from doc in IO.lift(Fin<RhinoDoc> () => Conversions.Required(context.Data.Document, subject: context.Data.RecordId))
           from rows in IO.lift(Fin<Seq<rhino_object_component>> () =>
               context.Read<rhino_object_component, rhino_object_component>(rhino_history_value_kind.obj_refs, slot, static row => row))
           from objects in rows.MapM(row => use(() => new ObjRef(doc, row.@object.id, row.component)).Bind(read).Bracket())
           select objects.Strict();

    private static IO<(PickCapture Target, T Held)> HeldObject<T>(ObjRef reference, Func<RhinoObject, Fin<T>> read) where T : notnull
        => from target in PickCapture.Of(reference)
           from found in IO.lift(Fin<RhinoObject> () => Conversions.Required(reference.Object(), subject: target.ObjectId))
           from held in IO.lift(() => read(found))
           select (target, held);

    public static HistoryKey<(PickCapture Target, Point3d Point)> Point3dOnObject { get; } = new(
        1,
        static (id, doc, record, value) => Referenced(doc, value.Target, reference => Calls.Accepted(() => record.SetPoint3dOnObject(id, reference, value.Point))),
        static (id, context) => from target in Captured(context.Data, id)
                                from point in IO.lift(() => context.Data.TryGetPoint3dOnObject(id, out Point3d value) ? Fin.Succ(value) : Fault.Of(RhinoReason.Missing, typeof(Point3d), id))
                                select (target, point));

    // --- [CODECS]

    private delegate bool Getter<T>(int slot, out T value);

    private static HistoryKey<T> Plain<T>(Func<HistoryRecord, Func<int, T, bool>> write, Func<ReplayHistoryData, Getter<T>> read) where T : notnull
        => new(1, (slot, _, record, value) => IO.lift(() => Fault.Unless(write(record)(slot, value), RhinoReason.Declined, typeof(T), slot)),
            (slot, context) => IO.lift(() => read(context.Data)(slot, out T value) ? Fin.Succ(value) : Fault.Of(RhinoReason.Missing, typeof(T), slot)));

    private static HistoryKey<Seq<T>> Sequence<T>(Func<HistoryRecord, Func<int, IEnumerable<T>, bool>> write, Func<ReplayHistoryData, Getter<T[]>> read)
        => new(1, (slot, _, record, values) => IO.lift(() => Fault.Unless(write(record)(slot, values), RhinoReason.Declined, typeof(T[]), slot)),
            (slot, context) => IO.lift(() => read(context.Data)(slot, out T[] values) ? Fin.Succ(toSeq(values)) : Fault.Of(RhinoReason.Missing, typeof(T[]), slot)));

    private static HistoryKey<Seq<T>> ArrayKey<TRow, T>(
        rhino_history_value_kind kind, Func<HistoryRecord, Func<int, IEnumerable<T>, bool>> write, Func<TRow, T> read) where TRow : unmanaged
        => Many(kind, (slot, _, record, values) => IO.lift(() => Fault.Unless(write(record)(slot, values), RhinoReason.Declined, kind, slot)), read);

    private static HistoryKey<Seq<T>> Many<TRow, T>(
        rhino_history_value_kind kind, Func<int, RhinoDoc, HistoryRecord, Seq<T>, IO<Unit>> write, Func<TRow, T> read) where TRow : unmanaged
        => new(1, write, (id, context) => IO.lift(() => context.Read(kind, id, read)));

    private static IO<Seq<GeometryBase>> Adopted(HistoryReadContext context, int slot)
        => Scopes.Acquired(IO.lift(() => context.ReadGeometry(slot)));

    private static Fin<Unit> Pinned(HistoryRecord record, int slot, Seq<GeometryBase> values)
        => Written(record, slot, rhino_history_value_kind.geometries, values.Map(static value => Interop.NativeGeometryConstPointer(value)), values);

    private static Fin<Unit> WriteObjRefs(RhinoDoc doc, HistoryRecord record, int slot, Seq<PickCapture> targets)
        => Written(record, slot, rhino_history_value_kind.obj_refs, targets.Map(target => new rhino_object_component {
            @object = new rhino_object { document = doc.RuntimeSerialNumber, id = target.ObjectId },
            component = Conversions.Unset(target.GeometryComponentIndex),
        }));

    private static Fin<Unit> Chained(HistoryRecord record, int slot, RhinoDoc doc, Seq<PolyEdge> edges)
        => Native.Pinned(
            edges.Bind(static edge => edge.Segments).Map(segment => new rhino_curve_proxy {
                curve = new rhino_object_component { @object = new rhino_object { document = doc.RuntimeSerialNumber, id = segment.Object }, component = segment.Component },
                real_curve = segment.RealCurve,
                sub_curve = segment.SubCurve,
                proxy = segment.Proxy,
                segment_edge = segment.SegmentEdge,
                segment_trim = segment.SegmentTrim,
                reversed = segment.Reversed,
            }),
            segments => Native.Pinned(edges.Bind(static edge => edge.Parameters), parameters => Written(
                record, slot, rhino_history_value_kind.poly_edges,
                edges.Zip(
                    edges.Scan((Segments: 0, Parameters: 0), static (at, edge) => (at.Segments + edge.Segments.Count, at.Parameters + edge.Parameters.Count)),
                    (edge, at) => new rhino_poly_edge {
                        segments = segments + at.Segments,
                        parameters = parameters + at.Parameters,
                        segment_count = (nuint)edge.Segments.Count,
                        parameter_count = (nuint)edge.Parameters.Count,
                        evaluation_mode = edge.EvaluationMode,
                    }))));

    private static Fin<Unit> Chained(HistoryRecord record, int slot, RhinoDoc doc, Seq<SubDChain> chains)
        => Native.Pinned(chains.Bind(static chain => chain.Edges), edges => Written(
            record, slot, rhino_history_value_kind.subd_edge_chains,
            chains.Zip(
                chains.Scan(0, static (at, chain) => at + chain.Edges.Count),
                (chain, at) => new rhino_subd_edge_chain {
                    subd = new rhino_object { document = doc.RuntimeSerialNumber, id = chain.SubD },
                    edges = edges + at,
                    count = (nuint)chain.Edges.Count,
                })));

    private static Fin<Unit> Written<TRow>(HistoryRecord record, int slot, rhino_history_value_kind kind, Seq<TRow> rows, object? owner = null) where TRow : unmanaged
        => Native.Pinned(rows, pinned => Native.Value<byte>(
                (kind, slot), _ => DocumentNative.rhino_history_values_write((void*)record.Handle, kind, slot, pinned, (nuint)rows.Count), record, owner))
            .Map(static _ => unit);

    private static IO<Unit> Referenced(RhinoDoc doc, PickCapture target, Func<ObjRef, IO<Unit>> write)
        => (from reference in use(() => new ObjRef(doc, target.ObjectId, Conversions.Unset(target.GeometryComponentIndex)))
            from owner in IO.lift(() => Conversions.Required(reference.Object(), subject: target.ObjectId))
            from written in write(reference)
            select written).Bracket();

    private static IO<PickCapture> Captured(ReplayHistoryData data, int slot) => use(Calls.Of(() => data.GetRhinoObjRef(slot))).Bind(PickCapture.Of).Bracket();
}
