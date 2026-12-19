using System.Buffers;
using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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

internal sealed unsafe class HistoryReadContext(ReplayHistoryData data) {
    private Fin<int>? _tableIndex;

    internal ReplayHistoryData Data { get; } = data;

    internal Fin<int> TableIndex(RhinoDoc doc)
        => _tableIndex ??= Native.Value<int>(Data.RecordId, index => DocumentNative.rhino_history_record_find(doc.RuntimeSerialNumber, Data.RecordId, index), Data);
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

    public IO<T> Read(ReplayHistoryData data) => _read(0, new HistoryReadContext(data)).OnMainThread;

    // --- [COMPOSITION]

    public HistoryKey<T> At(int slot)
        => new(
            _slots,
            (_, doc, record, value) => IO.lift(Fault.Unless(slot >= 0, RhinoReason.OutOfRange, slot)) >> _write(slot, doc, record, value),
            (_, context) => IO.lift(Fault.Unless(slot >= 0, RhinoReason.OutOfRange, slot)) >> _read(slot, context));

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
            static (id, _, record, values) => IO.lift(() => WritePooled(record, id, rhino_history_value_kind.transforms, values, static row => row)),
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
            static (id, context) => from doc in IO.lift(() => Conversions.Required(context.Data.Document, subject: context.Data.RecordId))
                                    from rows in IO.lift(() => Read<rhino_object_component, rhino_object_component>(context, rhino_history_value_kind.obj_refs, id, static row => row))
                                    from captures in rows.MapM(row => use(() => new ObjRef(doc, row.@object.id, row.component)).Bind(PickCapture.Of).Bracket())
                                    select captures.Strict());

    public static HistoryKey<(PickCapture Target, T Held)> Object<T>(Func<RhinoObject, Fin<T>> read) where T : notnull
        => new(
            1,
            static (id, doc, record, value) => Referenced(doc, value.Target, reference => Calls.Accepted(() => record.SetObjRef(id, reference))),
            (id, context) => (from reference in use(Calls.Of(() => context.Data.GetRhinoObjRef(id)))
                              from target in PickCapture.Of(reference)
                              from found in IO.lift(() => Conversions.Required(reference.Object(), subject: target.ObjectId))
                              from held in IO.lift(() => read(found))
                              select (target, held)).Bracket());

    public static HistoryKey<Seq<(PickCapture Target, T Held)>> Objects<T>(Func<RhinoObject, Fin<T>> read) where T : notnull
        => new(
            1,
            static (id, doc, record, values) => IO.lift(() => WriteObjRefs(doc, record, id, values.Map(static value => value.Target).Strict())),
            (id, context) => from doc in IO.lift(() => Conversions.Required(context.Data.Document, subject: context.Data.RecordId))
                             from rows in IO.lift(() => Read<rhino_object_component, rhino_object_component>(context, rhino_history_value_kind.obj_refs, id, static row => row))
                             from items in rows.MapM(row => (
                                 from reference in use(() => new ObjRef(doc, row.@object.id, row.component))
                                 from target in PickCapture.Of(reference)
                                 from found in IO.lift(() => Conversions.Required(reference.Object(), subject: target.ObjectId))
                                 from held in IO.lift(() => read(found))
                                 select (target, held)).Bracket())
                             select items.Strict());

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
        => new(1, write, (id, context) => IO.lift(() => Read(context, kind, id, read)));

    private static Fin<Seq<T>> Read<TRow, T>(HistoryReadContext context, rhino_history_value_kind kind, int slot, Func<TRow, T> read) where TRow : unmanaged
        => from doc in Conversions.Required(context.Data.Document, subject: context.Data.RecordId)
           from tableIndex in context.TableIndex(doc)
           from rows in Native.Rows(slot, read, rows => DocumentNative.rhino_history_values_read_at(doc.RuntimeSerialNumber, tableIndex, kind, slot, *rows), context.Data)
           select rows;

    private static IO<Seq<GeometryBase>> Adopted(HistoryReadContext context, int slot)
        => Scopes.Acquired(IO.lift(() => Read<nint, Option<GeometryBase>>(context, rhino_history_value_kind.geometries, slot,
                static pointer => Optional(Interop.CreateFromNativePointer(pointer)))
            .Bind(rows => Calls.Each(rows, (row, index) => Conversions.Required(row, index, subject: slot))
                .MapFail(error => Calls.Disposed(rows.Somes()).Return(error)))));

    private static Fin<Unit> Pinned(HistoryRecord record, int slot, Seq<GeometryBase> values)
        => WritePooled(record, slot, rhino_history_value_kind.geometries, values, Interop.NativeGeometryConstPointer, values);

    private static Fin<Unit> WriteObjRefs(RhinoDoc doc, HistoryRecord record, int slot, Seq<PickCapture> targets) {
        uint serial = doc.RuntimeSerialNumber;
        return WritePooled(record, slot, rhino_history_value_kind.obj_refs, targets, target => new rhino_object_component {
            @object = new rhino_object { document = serial, id = target.ObjectId },
            component = Conversions.Unset(target.GeometryComponentIndex),
        });
    }

    private static Fin<Unit> Chained(HistoryRecord record, int slot, RhinoDoc doc, Seq<PolyEdge> edges) {
        if (edges.IsEmpty) return WrittenRaw(record, slot, rhino_history_value_kind.poly_edges, null, 0);
        int segmentTotal = edges.Sum(static edge => edge.Segments.Count);
        int parameterTotal = edges.Sum(static edge => edge.Parameters.Count);
        uint serial = doc.RuntimeSerialNumber;
        return WithPooled<rhino_curve_proxy, Fin<Unit>>(segmentTotal, span => {
            int offset = 0;
            foreach (PolyEdge edge in edges)
                foreach (PolyEdgeSegment segment in edge.Segments)
                    span[offset++] = new rhino_curve_proxy {
                        curve = new rhino_object_component { @object = new rhino_object { document = serial, id = segment.Object }, component = segment.Component },
                        real_curve = segment.RealCurve,
                        sub_curve = segment.SubCurve,
                        proxy = segment.Proxy,
                        segment_edge = segment.SegmentEdge,
                        segment_trim = segment.SegmentTrim,
                        reversed = segment.Reversed,
                    };
        }, segments => WithPooled<double, Fin<Unit>>(parameterTotal, span => {
            int offset = 0;
            foreach (PolyEdge edge in edges)
                foreach (double parameter in edge.Parameters)
                    span[offset++] = parameter;
        }, parameters => WithPooled<rhino_poly_edge, Fin<Unit>>(edges.Count, span => {
            int row = 0;
            int segmentOffset = 0;
            int parameterOffset = 0;
            foreach (PolyEdge edge in edges) {
                span[row++] = new rhino_poly_edge {
                    segments = segmentTotal is 0 ? null : (rhino_curve_proxy*)segments + segmentOffset,
                    parameters = parameterTotal is 0 ? null : (double*)parameters + parameterOffset,
                    segment_count = (nuint)edge.Segments.Count,
                    parameter_count = (nuint)edge.Parameters.Count,
                    evaluation_mode = edge.EvaluationMode,
                };
                segmentOffset += edge.Segments.Count;
                parameterOffset += edge.Parameters.Count;
            }
        }, rows => WrittenRaw(record, slot, rhino_history_value_kind.poly_edges, (void*)rows, edges.Count))));
    }

    private static Fin<Unit> Chained(HistoryRecord record, int slot, RhinoDoc doc, Seq<SubDChain> chains) {
        if (chains.IsEmpty) return WrittenRaw(record, slot, rhino_history_value_kind.subd_edge_chains, null, 0);
        int edgeTotal = chains.Sum(static chain => chain.Edges.Count);
        uint serial = doc.RuntimeSerialNumber;
        return WithPooled<int, Fin<Unit>>(edgeTotal, span => {
            int offset = 0;
            foreach (SubDChain chain in chains)
                foreach (int edge in chain.Edges)
                    span[offset++] = edge;
        }, edges => WithPooled<rhino_subd_edge_chain, Fin<Unit>>(chains.Count, span => {
            int row = 0;
            int edgeOffset = 0;
            foreach (SubDChain chain in chains) {
                span[row++] = new rhino_subd_edge_chain {
                    subd = new rhino_object { document = serial, id = chain.SubD },
                    edges = edgeTotal is 0 ? null : (int*)edges + edgeOffset,
                    count = (nuint)chain.Edges.Count,
                };
                edgeOffset += chain.Edges.Count;
            }
        }, rows => WrittenRaw(record, slot, rhino_history_value_kind.subd_edge_chains, (void*)rows, chains.Count)));
    }

    private static Fin<Unit> WritePooled<TItem, TRow>(HistoryRecord record, int slot, rhino_history_value_kind kind, Seq<TItem> items, Func<TItem, TRow> encode, object? owner = null)
        where TRow : unmanaged
        => WithPooled<TRow, Fin<Unit>>(items.Count, span => {
            int index = 0;
            foreach (TItem item in items) span[index++] = encode(item);
        }, rows => WrittenRaw(record, slot, kind, (void*)rows, items.Count, owner));

    private static TResult WithPooled<TRow, TResult>(int count, Action<Span<TRow>> fill, Func<nint, TResult> use) where TRow : unmanaged {
        if (count is 0) return use(0);
        TRow[] rented = ArrayPool<TRow>.Shared.Rent(count);
        try {
            fill(rented.AsSpan(0, count));
            fixed (TRow* pinned = rented) return use((nint)pinned);
        } finally {
            ArrayPool<TRow>.Shared.Return(rented);
        }
    }

    private static Fin<Unit> WrittenRaw(HistoryRecord record, int slot, rhino_history_value_kind kind, void* rows, int count, object? owner = null)
        => Native.Value<byte>((kind, slot), _ => DocumentNative.rhino_history_values_write((void*)record.Handle, kind, slot, rows, (nuint)count), record, owner)
            .Map(static _ => unit);

    private static IO<Unit> Referenced(RhinoDoc doc, PickCapture target, Func<ObjRef, IO<Unit>> write)
        => (from reference in use(() => new ObjRef(doc, target.ObjectId, Conversions.Unset(target.GeometryComponentIndex)))
            from owner in IO.lift(() => Conversions.Required(reference.Object(), subject: target.ObjectId))
            from written in write(reference)
            select written).Bracket();

    private static IO<PickCapture> Captured(ReplayHistoryData data, int slot) => use(Calls.Of(() => data.GetRhinoObjRef(slot))).Bind(PickCapture.Of).Bracket();
}
