using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HistoryKey<T>(Func<RhinoDoc, HistoryRecord, T, IO<Unit>> Write, Func<ReplayHistoryData, IO<T>> Read) where T : notnull {
    public HistoryKey<(T First, TNext Second)> Zip<TNext>(HistoryKey<TNext> next) where TNext : notnull =>
        new(
            (doc, record, value) => Write(doc, record, value.First) >> next.Write(doc, record, value.Second),
            data => from first in Read(data)
                    from second in next.Read(data)
                    select (first, second));

    public HistoryKey<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from) where TOut : notnull =>
        new((doc, record, value) => Write(doc, record, from(value)), data => Read(data).Map(to));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HistoryKey {
    public static HistoryKey<bool> Bool(int id) => Plain((record, value) => record.SetBool(id, value), data => (data.TryGetBool(id, out bool value), value));

    public static HistoryKey<int> Int(int id) => Plain((record, value) => record.SetInt(id, value), data => (data.TryGetInt(id, out int value), value));

    public static HistoryKey<double> Double(int id) => Plain((record, value) => record.SetDouble(id, value), data => (data.TryGetDouble(id, out double value), value));

    public static HistoryKey<Point3d> Point3d(int id) => Plain((record, value) => record.SetPoint3d(id, value), data => (data.TryGetPoint3d(id, out Point3d value), value));

    public static HistoryKey<Vector3d> Vector3d(int id) => Plain((record, value) => record.SetVector3d(id, value), data => (data.TryGetVector3d(id, out Vector3d value), value));

    public static HistoryKey<Transform> Transform(int id) => Plain((record, value) => record.SetTransorm(id, value), data => (data.TryGetTransform(id, out Transform value), value));

    public static HistoryKey<Color> Color(int id) =>
        Plain((record, value) => record.SetColor(id, value), data => (data.TryGetColor(id, out Color value), value));

    public static HistoryKey<Guid> Guid(int id) => Plain((record, value) => record.SetGuid(id, value), data => (data.TryGetGuid(id, out Guid value), value));

    public static HistoryKey<string> String(int id) => Plain((record, value) => record.SetString(id, value), data => (data.TryGetString(id, out string value), value));

    public static HistoryKey<Seq<int>> Ints(int id) =>
        Plain((record, values) => record.SetInts(id, values), data => (data.TryGetInts(id, out int[] values), values)).Map(toSeq, static values => [.. values]);

    public static HistoryKey<Seq<double>> Doubles(int id) =>
        Plain((record, values) => record.SetDoubles(id, values), data => (data.TryGetDoubles(id, out double[] values), values)).Map(toSeq, static values => [.. values]);

    public static HistoryKey<Seq<Guid>> Guids(int id) =>
        Plain((record, values) => record.SetGuids(id, values), data => (data.TryGetGuids(id, out Guid[] values), values)).Map(toSeq, static values => [.. values]);

    // --- [NATIVE_VALUES]

    [SupportedOSPlatform("macos")]
    public static unsafe HistoryKey<Seq<Transform>> Transforms(int id) =>
        new((_, record, values) => IO.lift(() => WriteTransforms(record, id, [.. values])).OnUiThread(),
            data => Read<Transform>(data, id, rasm_rhino_history_value.transforms, &ReceiveTransforms));

    [SupportedOSPlatform("macos")]
    public static unsafe HistoryKey<Seq<bool>> Bools(int id) =>
        new((_, record, values) => Products.Accepted(() => record.SetBools(id, values)),
            data => Read<bool>(data, id, rasm_rhino_history_value.bools, &ReceiveBools));

    [SupportedOSPlatform("macos")]
    public static unsafe HistoryKey<Seq<Point3d>> Points(int id) =>
        new((_, record, values) => Products.Accepted(() => record.SetPoint3ds(id, values)),
            data => Read<Point3d>(data, id, rasm_rhino_history_value.points, &ReceivePoints));

    [SupportedOSPlatform("macos")]
    public static unsafe HistoryKey<Seq<Vector3d>> Vectors(int id) =>
        new((_, record, values) => Products.Accepted(() => record.SetVector3ds(id, values)),
            data => Read<Vector3d>(data, id, rasm_rhino_history_value.vectors, &ReceiveVectors));

    [SupportedOSPlatform("macos")]
    public static unsafe HistoryKey<Seq<Color>> Colors(int id) =>
        new((_, record, values) => Products.Accepted(() => record.SetColors(id, values)),
            data => Read<Color>(data, id, rasm_rhino_history_value.colors, &ReceiveColors));

    [SupportedOSPlatform("macos")]
    public static unsafe HistoryKey<Seq<string>> Strings(int id) =>
        new((_, record, values) => Products.Accepted(() => record.SetStrings(id, values)),
            data => Read<string>(data, id, rasm_rhino_history_value.strings, &ReceiveStrings));

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<GeometryBase>> Geometries(int id) =>
        new((_, record, values) => IO.lift(() => WriteGeometries(record, id, values)).OnUiThread(),
            data => Products.Acquired(ReadGeometries(data, id)));

    [SupportedOSPlatform("macos")]
    public static HistoryKey<T> Geometry<T>(int id) where T : GeometryBase =>
        new((_, record, value) => value switch {
            Curve curve => Products.Accepted(() => record.SetCurve(id, curve)),
            Surface surface => Products.Accepted(() => record.SetSurface(id, surface)),
            Brep brep => Products.Accepted(() => record.SetBrep(id, brep)),
            Mesh mesh => Products.Accepted(() => record.SetMesh(id, mesh)),
            _ => IO.lift(() => WriteGeometries(record, id, [value])).OnUiThread(),
        },
            data => from rows in Products.Acquired(ReadGeometries(data, id))
                    from one in IO.lift(Fault.Unless(rows.Count is 1, RhinoReason.Mismatched, id))
                    from value in IO.lift(rows.Head.ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(found => Conversions.Cast<T>(found, id)))
                    select value);

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<GeometryBase>> ReadGeometries(ReplayHistoryData data, int id) =>
        IO.lift(() => {
            using SimpleArrayGeometryPointer output = new();
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_history_geometries_read((void*)HistoryData(data), id, (void*)output.NonConstPointer());
            GC.KeepAlive(data);
            return status.ToFin(id, unit).Map(_ => toSeq(output.ToNonConstArray()).Strict());
        }).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> WriteGeometries(HistoryRecord record, int id, Seq<GeometryBase> values) {
        nint[] pointers = [.. values.Map(Interop.NativeGeometryConstPointer)];
        fixed (nint* held = pointers) {
            Fin<Unit> result = Write(record, id, rasm_rhino_history_value.geometries, held, pointers.Length);
            GC.KeepAlive(values);
            return result;
        }
    }

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> WriteTransforms(HistoryRecord record, int id, Transform[] values) {
        fixed (Transform* held = values)
            return Write(record, id, rasm_rhino_history_value.transforms, held, values.Length);
    }

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> Write(HistoryRecord record, int id, rasm_rhino_history_value kind, void* elements, int count) {
        rasm_rhino_history_input input = new() { kind = kind, slot = id, elements = elements, count = (nuint)count };
        Fin<Unit> result = NativeMethods.rasm_rhino_document_history_inputs_write((void*)record.Handle, &input).ToFin(id, unit);
        GC.KeepAlive(record);
        return result;
    }

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<T>> Read<T>(ReplayHistoryData data, int id, rasm_rhino_history_value kind,
        delegate* unmanaged[Cdecl]<void*, rasm_rhino_history_input*, void> receive) =>
        IO.lift(() => DocumentRows.Read<Seq<T>>(id, context => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_history_inputs_read((void*)HistoryData(data), kind, id, (void*)context, receive);
            GC.KeepAlive(data);
            return status;
        })).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveTransforms(void* context, rasm_rhino_history_input* input) =>
        DocumentRows.Receive(context, () => Values<Transform>(input));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveBools(void* context, rasm_rhino_history_input* input) =>
        DocumentRows.Receive(context, () => Values<byte>(input).Map(static value => value is not 0).Strict());

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceivePoints(void* context, rasm_rhino_history_input* input) =>
        DocumentRows.Receive(context, () => Values<Point3d>(input));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveVectors(void* context, rasm_rhino_history_input* input) =>
        DocumentRows.Receive(context, () => Values<Vector3d>(input));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveColors(void* context, rasm_rhino_history_input* input) =>
        DocumentRows.Receive(context, () => Values<int>(input).Map(System.Drawing.Color.FromArgb).Strict());

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveStrings(void* context, rasm_rhino_history_input* input) =>
        DocumentRows.Receive(context, () => Values<rasm_rhino_document_text>(input).Map(DocumentRows.Text).Strict());

    private static unsafe Seq<T> Values<T>(rasm_rhino_history_input* input) where T : unmanaged =>
        toSeq(new ReadOnlySpan<T>(input->elements, checked((int)input->count)).ToArray());

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pConstRhinoHistoryRecord")]
    private static extern ref nint HistoryData(ReplayHistoryData data);

    // --- [REFERENCES]

    public static HistoryKey<PickCapture> ObjRef(int id) =>
        new((doc, record, target) => Referenced(doc, target, reference => Products.Accepted(() => record.SetObjRef(id, reference))), data => Captured(data, id));

    public static HistoryKey<(PickCapture Target, Point3d Point)> Point3dOnObject(int id) =>
        new(
            (doc, record, value) => Referenced(doc, value.Target, reference => Products.Accepted(() => record.SetPoint3dOnObject(id, reference, value.Point))),
            data => from target in Captured(data, id)
                    from point in Products.Accepted(() => (data.TryGetPoint3dOnObject(id, out Point3d value), value))
                    select (target, point));

    private static HistoryKey<T> Plain<T>(Func<HistoryRecord, T, bool> write, Func<ReplayHistoryData, (bool Accepted, T Out)> read) where T : notnull =>
        new((_, record, value) => Products.Accepted(() => write(record, value)), data => Products.Accepted(() => read(data)));

    private static IO<Unit> Referenced(RhinoDoc doc, PickCapture target, Func<ObjRef, IO<Unit>> write) =>
        (from reference in use(() => new ObjRef(doc, target.ObjectId, Conversions.Unset(target.GeometryComponentIndex)))
         from written in write(reference)
         select written).Bracket();

    private static IO<PickCapture> Captured(ReplayHistoryData data, int slot) =>
        use(Products.Of(() => data.GetRhinoObjRef(slot))).Bind(PickCapture.Of).Bracket();
}
