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

public sealed class HistoryKey<T> where T : notnull {

    // --- [STATE]

    private readonly int _slots;
    private readonly Func<int, RhinoDoc, HistoryRecord, T, IO<Unit>> _write;
    private readonly Func<int, ReplayHistoryData, IO<T>> _read;

    internal HistoryKey(int slots, Func<int, RhinoDoc, HistoryRecord, T, IO<Unit>> write, Func<int, ReplayHistoryData, IO<T>> read)
        => (_slots, _write, _read) = (slots, write, read);

    // --- [RECORDS]

    public IO<Unit> Write(RhinoDoc doc, HistoryRecord record, T value) => _write(0, doc, record, value);

    public IO<T> Read(ReplayHistoryData data) => _read(0, data);

    // --- [COMPOSITION]

    public HistoryKey<(T First, TNext Second)> Zip<TNext>(HistoryKey<TNext> next) where TNext : notnull
        => new(
            _slots + next._slots,
            (slot, doc, record, value) => _write(slot, doc, record, value.First) >> next._write(slot + _slots, doc, record, value.Second),
            (slot, data) => from first in _read(slot, data)
                            from second in next._read(slot + _slots, data)
                            select (first, second));

    public HistoryKey<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from) where TOut : notnull
        => new(_slots, (slot, doc, record, value) => _write(slot, doc, record, from(value)), (slot, data) => _read(slot, data).Map(to));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class HistoryKey {

    // --- [VALUES]

    public static HistoryKey<bool> Bool { get; }
        = Plain(static (id, record, value) => record.SetBool(id, value), static (id, data) => (data.TryGetBool(id, out bool value), value));

    public static HistoryKey<int> Int { get; }
        = Plain(static (id, record, value) => record.SetInt(id, value), static (id, data) => (data.TryGetInt(id, out int value), value));

    public static HistoryKey<double> Double { get; }
        = Plain(static (id, record, value) => record.SetDouble(id, value), static (id, data) => (data.TryGetDouble(id, out double value), value));

    public static HistoryKey<Point3d> Point3d { get; }
        = Plain(static (id, record, value) => record.SetPoint3d(id, value), static (id, data) => (data.TryGetPoint3d(id, out Point3d value), value));

    public static HistoryKey<Vector3d> Vector3d { get; }
        = Plain(static (id, record, value) => record.SetVector3d(id, value), static (id, data) => (data.TryGetVector3d(id, out Vector3d value), value));

    public static HistoryKey<Transform> Transform { get; }
        = Plain(static (id, record, value) => record.SetTransorm(id, value), static (id, data) => (data.TryGetTransform(id, out Transform value), value));

    public static HistoryKey<Color> Color { get; }
        = Plain(static (id, record, value) => record.SetColor(id, value), static (id, data) => (data.TryGetColor(id, out Color value), value));

    public static HistoryKey<Guid> Guid { get; }
        = Plain(static (id, record, value) => record.SetGuid(id, value), static (id, data) => (data.TryGetGuid(id, out Guid value), value));

    public static HistoryKey<string> String { get; }
        = Plain(static (id, record, value) => record.SetString(id, value), static (id, data) => (data.TryGetString(id, out string value), value));

    public static HistoryKey<Seq<int>> Ints { get; }
        = Plain(static (id, record, values) => record.SetInts(id, values), static (id, data) => (data.TryGetInts(id, out int[] values), values)).Map(toSeq, static values => [.. values]);

    public static HistoryKey<Seq<double>> Doubles { get; }
        = Plain(static (id, record, values) => record.SetDoubles(id, values), static (id, data) => (data.TryGetDoubles(id, out double[] values), values)).Map(toSeq, static values => [.. values]);

    public static HistoryKey<Seq<Guid>> Guids { get; }
        = Plain(static (id, record, values) => record.SetGuids(id, values), static (id, data) => (data.TryGetGuids(id, out Guid[] values), values)).Map(toSeq, static values => [.. values]);

    // --- [ARRAYS]

    public static HistoryKey<Seq<Transform>> Transforms { get; }
        = Many<Transform, Transform>(
            rasm_rhino_history_value_kind.transforms,
            static (id, _, record, values) => IO.lift(() => Native.Pinned<Transform, Fin<Unit>>(
                values.ToArray(), held => Written(record, id, rasm_rhino_history_value_kind.transforms, held, values.Count))).OnMainThread,
            static row => row);

    public static HistoryKey<Seq<bool>> Bools { get; }
        = Many<bool, bool>(rasm_rhino_history_value_kind.bools, static (id, _, record, values) => Products.Accepted(() => record.SetBools(id, values)), static row => row);

    public static HistoryKey<Seq<Point3d>> Points { get; }
        = Many<Point3d, Point3d>(rasm_rhino_history_value_kind.points, static (id, _, record, values) => Products.Accepted(() => record.SetPoint3ds(id, values)), static row => row);

    public static HistoryKey<Seq<Vector3d>> Vectors { get; }
        = Many<Vector3d, Vector3d>(rasm_rhino_history_value_kind.vectors, static (id, _, record, values) => Products.Accepted(() => record.SetVector3ds(id, values)), static row => row);

    public static HistoryKey<Seq<Color>> Colors { get; }
        = Many<rasm_rhino_color, Color>(
            rasm_rhino_history_value_kind.colors,
            static (id, _, record, values) => Products.Accepted(() => record.SetColors(id, values)),
            Native.Argb);

    public static HistoryKey<Seq<string>> Strings { get; }
        = Many<rasm_rhino_text, string>(rasm_rhino_history_value_kind.strings, static (id, _, record, values) => Products.Accepted(() => record.SetStrings(id, values)), Native.Text);

    public static HistoryKey<Seq<GeometryBase>> Geometries { get; }
        = new(1, static (id, _, record, values) => IO.lift(() => Pinned(record, id, values)).OnMainThread, static (id, data) => Products.Acquired(Adopted(data, id)));

    public static HistoryKey<T> Geometry<T>() where T : GeometryBase
        => new(
            1,
            static (id, _, record, value) => value switch {
                Curve curve => Products.Accepted(() => record.SetCurve(id, curve)),
                Surface surface => Products.Accepted(() => record.SetSurface(id, surface)),
                Brep brep => Products.Accepted(() => record.SetBrep(id, brep)),
                Mesh mesh => Products.Accepted(() => record.SetMesh(id, mesh)),
                _ => IO.lift(() => Pinned(record, id, Seq<GeometryBase>(value))).OnMainThread,
            },
            static (id, data) => Products.Acquired(Adopted(data, id))
                .Bind(rows => IO.lift(() => rows switch {
                    [var found] => Conversions.Cast<T>(found, id),
                    _ => Fault.Of(RhinoReason.Mismatched, (id, rows.Count)),
                })));

    // --- [CHAINS]

    public static HistoryKey<Seq<PolyEdge>> EdgeChain { get; }
        = Many<rasm_rhino_poly_edge, PolyEdge>(
            rasm_rhino_history_value_kind.poly_edges,
            static (id, doc, record, values) => IO.lift(() => Chained(record, id, doc, values)).OnMainThread,
            static row => new PolyEdge(
                toSeq(new ReadOnlySpan<rasm_rhino_curve_proxy>(row.segments, checked((int)row.segment_count)).ToArray()).Map(static segment => new PolyEdgeSegment(
                    segment.curve.@object.id, segment.curve.component, segment.real_curve, segment.sub_curve, segment.proxy, segment.segment_edge, segment.segment_trim,
                    segment.reversed)).Strict(),
                toSeq(new ReadOnlySpan<double>(row.parameters, checked((int)row.parameter_count)).ToArray()),
                row.evaluation_mode));

    public static HistoryKey<Seq<SubDChain>> SubDEdgeChain { get; }
        = Many<rasm_rhino_subd_edge_chain, SubDChain>(
            rasm_rhino_history_value_kind.subd_edge_chains,
            static (id, doc, record, values) => IO.lift(() => Chained(record, id, doc, values)).OnMainThread,
            static row => new SubDChain(row.subd.id, toSeq(new ReadOnlySpan<int>(row.edges, checked((int)row.count)).ToArray())));

    // --- [REFERENCES]

    public static HistoryKey<PickCapture> ObjRef { get; }
        = new(1, static (id, doc, record, target) => Referenced(doc, target, reference => Products.Accepted(() => record.SetObjRef(id, reference))), static (id, data) => Captured(data, id));

    public static HistoryKey<(PickCapture Target, T Held)> Object<T>(Func<RhinoObject, Fin<T>> read) where T : notnull
        => new(
            1,
            static (id, doc, record, value) => Referenced(doc, value.Target, reference => Products.Accepted(() => record.SetObjRef(id, reference))),
            (id, data) => (from reference in use(Products.Of(() => data.GetRhinoObjRef(id)))
                           from target in PickCapture.Of(reference)
                           from found in IO.lift(() => Conversions.Required(reference.Object(), subject: target.ObjectId))
                           from held in IO.lift(() => read(found))
                           select (target, held)).Bracket());

    public static HistoryKey<(PickCapture Target, Point3d Point)> Point3dOnObject { get; } = new(
        1,
        static (id, doc, record, value) => Referenced(doc, value.Target, reference => Products.Accepted(() => record.SetPoint3dOnObject(id, reference, value.Point))),
        static (id, data) => from target in Captured(data, id)
                             from point in Products.Accepted(() => (data.TryGetPoint3dOnObject(id, out Point3d value), value))
                             select (target, point));

    // --- [CODECS]

    private static HistoryKey<T> Plain<T>(Func<int, HistoryRecord, T, bool> write, Func<int, ReplayHistoryData, (bool Accepted, T Out)> read) where T : notnull
        => new(1, (id, _, record, value) => Products.Accepted(() => write(id, record, value)), (id, data) => Products.Accepted(() => read(id, data)));

    private static HistoryKey<Seq<T>> Many<TRow, T>(
        rasm_rhino_history_value_kind kind, Func<int, RhinoDoc, HistoryRecord, Seq<T>, IO<Unit>> write, Func<TRow, T> read) where TRow : unmanaged
        => new(1, write, (id, data) => IO.lift(() => Read(data, kind, id, read)).OnMainThread);

    private static Fin<Seq<T>> Read<TRow, T>(ReplayHistoryData data, rasm_rhino_history_value_kind kind, int slot, Func<TRow, T> read) where TRow : unmanaged
        => Conversions.Required(data.Document, subject: data.RecordId)
            .Bind(doc => Native.Rows(slot, read, rows => DocumentNative.rasm_rhino_history_values_read(doc.RuntimeSerialNumber, data.RecordId, kind, slot, *rows), data));

    private static IO<Seq<GeometryBase>> Adopted(ReplayHistoryData data, int slot)
        => IO.lift(() => Read<nint, nint>(data, rasm_rhino_history_value_kind.geometries, slot, static pointer => pointer)
            .Bind(pointers => Products.Each(pointers, (pointer, index) => Conversions.Required(Interop.CreateFromNativePointer(pointer), index, subject: slot))))
            .OnMainThread;

    private static Fin<Unit> Pinned(HistoryRecord record, int slot, Seq<GeometryBase> values)
        => Native.Pinned<nint, Fin<Unit>>(
            values.Map(Interop.NativeGeometryConstPointer).ToArray(), held => Written(record, slot, rasm_rhino_history_value_kind.geometries, held, values.Count, values));

    private static Fin<Unit> Chained(HistoryRecord record, int slot, RhinoDoc doc, Seq<PolyEdge> edges)
        => Native.Pinned<rasm_rhino_curve_proxy, Fin<Unit>>(
            edges.Bind(static edge => edge.Segments).Map(segment => new rasm_rhino_curve_proxy {
                curve = new rasm_rhino_object_component { @object = new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = segment.Object }, component = segment.Component },
                real_curve = segment.RealCurve,
                sub_curve = segment.SubCurve,
                proxy = segment.Proxy,
                segment_edge = segment.SegmentEdge,
                segment_trim = segment.SegmentTrim,
                reversed = segment.Reversed,
            }).ToArray(),
            segments => Native.Pinned<double, Fin<Unit>>(edges.Bind(static edge => edge.Parameters).ToArray(), parameters => Native.Pinned<rasm_rhino_poly_edge, Fin<Unit>>(
                edges.Zip(
                    edges.Scan((Segment: 0, Parameter: 0), static (at, edge) => (at.Segment + edge.Segments.Count, at.Parameter + edge.Parameters.Count)),
                    (edge, at) => new rasm_rhino_poly_edge {
                        segments = segments + at.Segment,
                        parameters = parameters + at.Parameter,
                        segment_count = (nuint)edge.Segments.Count,
                        parameter_count = (nuint)edge.Parameters.Count,
                        evaluation_mode = edge.EvaluationMode,
                    }).ToArray(),
                rows => Written(record, slot, rasm_rhino_history_value_kind.poly_edges, rows, edges.Count))));

    private static Fin<Unit> Chained(HistoryRecord record, int slot, RhinoDoc doc, Seq<SubDChain> chains)
        => Native.Pinned<int, Fin<Unit>>(chains.Bind(static chain => chain.Edges).ToArray(), edges => Native.Pinned<rasm_rhino_subd_edge_chain, Fin<Unit>>(
            chains.Zip(chains.Scan(0, static (at, chain) => at + chain.Edges.Count), (chain, at) => new rasm_rhino_subd_edge_chain {
                subd = new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = chain.SubD },
                edges = edges + at,
                count = (nuint)chain.Edges.Count,
            }).ToArray(),
            rows => Written(record, slot, rasm_rhino_history_value_kind.subd_edge_chains, rows, chains.Count)));

    private static Fin<Unit> Written(HistoryRecord record, int slot, rasm_rhino_history_value_kind kind, void* values, int count, params ReadOnlySpan<object?> held)
        => Native.Value<byte>((kind, slot), _ => DocumentNative.rasm_rhino_history_values_write((void*)record.Handle, kind, slot, values, (nuint)count), [record, .. held])
            .Map(static _ => unit);

    private static IO<Unit> Referenced(RhinoDoc doc, PickCapture target, Func<ObjRef, IO<Unit>> write)
        => use(() => new ObjRef(doc, target.ObjectId, Conversions.Unset(target.GeometryComponentIndex))).Bind(write).Bracket();

    private static IO<PickCapture> Captured(ReplayHistoryData data, int slot) => use(Products.Of(() => data.GetRhinoObjRef(slot))).Bind(PickCapture.Of).Bracket();
}
