using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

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

public static class HistoryKey {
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

    // --- [NATIVE_VALUES]

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<Transform>> Transforms { get; }
        = Many<Transform, Transform>(rasm_rhino_history_value.transforms, static (id, record, values) => IO.lift(() => WriteTransforms(record, id, values)).OnUiThread(), identity);

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<bool>> Bools { get; }
        = Many<byte, bool>(rasm_rhino_history_value.bools, static (id, record, values) => Products.Accepted(() => record.SetBools(id, values)), static value => value is not 0);

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<Point3d>> Points { get; }
        = Many<Point3d, Point3d>(rasm_rhino_history_value.points, static (id, record, values) => Products.Accepted(() => record.SetPoint3ds(id, values)), identity);

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<Vector3d>> Vectors { get; }
        = Many<Vector3d, Vector3d>(rasm_rhino_history_value.vectors, static (id, record, values) => Products.Accepted(() => record.SetVector3ds(id, values)), identity);

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<Color>> Colors { get; }
        = Many<int, Color>(rasm_rhino_history_value.colors, static (id, record, values) => Products.Accepted(() => record.SetColors(id, values)), System.Drawing.Color.FromArgb);

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<string>> Strings { get; }
        = Many<rasm_rhino_document_text, string>(rasm_rhino_history_value.strings, static (id, record, values) => Products.Accepted(() => record.SetStrings(id, values)), NativeRows.Text);

    [SupportedOSPlatform("macos")]
    public static HistoryKey<Seq<GeometryBase>> Geometries { get; }
        = new(1, static (id, _, record, values) => IO.lift(() => WriteGeometries(record, id, values)).OnUiThread(),
            static (id, data) => Products.Acquired(ReadGeometries(data, id)));

    [SupportedOSPlatform("macos")]
    public static HistoryKey<T> Geometry<T>() where T : GeometryBase
        => new(1, (id, _, record, value) => value switch {
            Curve curve => Products.Accepted(() => record.SetCurve(id, curve)),
            Surface surface => Products.Accepted(() => record.SetSurface(id, surface)),
            Brep brep => Products.Accepted(() => record.SetBrep(id, brep)),
            Mesh mesh => Products.Accepted(() => record.SetMesh(id, mesh)),
            _ => IO.lift(() => WriteGeometries(record, id, [value])).OnUiThread(),
        },
            static (id, data) => from rows in Products.Acquired(ReadGeometries(data, id))
                                 from value in IO.lift(rows is [var found] ? Conversions.Cast<T>(found, id) : Fault.Of(RhinoReason.Mismatched, (id, rows.Count)))
                                 select value);

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<GeometryBase>> ReadGeometries(ReplayHistoryData data, int id)
        => IO.lift(() => {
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
    private static unsafe Fin<Unit> WriteTransforms(HistoryRecord record, int id, Seq<Transform> values) {
        fixed (Transform* held = values.AsSpan())
            return Write(record, id, rasm_rhino_history_value.transforms, held, values.Count);
    }

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> Write(HistoryRecord record, int id, rasm_rhino_history_value kind, void* elements, int count) {
        rasm_rhino_history_input input = new() { kind = kind, slot = id, elements = elements, count = (nuint)count };
        Fin<Unit> result = NativeMethods.rasm_rhino_document_history_inputs_write((void*)record.Handle, &input).ToFin(id, unit);
        GC.KeepAlive(record);
        return result;
    }

    [SupportedOSPlatform("macos")]
    private static unsafe HistoryKey<Seq<T>> Many<TRow, T>(rasm_rhino_history_value kind, Func<int, HistoryRecord, Seq<T>, IO<Unit>> write, Func<TRow, T> raised) where TRow : unmanaged
        => new(1, (id, _, record, values) => write(id, record, values),
            (id, data) => IO.lift(() => NativeRows.Read(id, raised, context => {
                rasm_rhino_status status = NativeMethods.rasm_rhino_document_history_inputs_read((void*)HistoryData(data), kind, id, (void*)context, &Receive);
                GC.KeepAlive(data);
                return status;
            })).OnUiThread());

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void Receive(void* context, rasm_rhino_history_input* input) => NativeRows.Deliver(context, input->elements, input->count);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pConstRhinoHistoryRecord")]
    private static extern ref nint HistoryData(ReplayHistoryData data);

    // --- [REFERENCES]

    public static HistoryKey<PickCapture> ObjRef { get; }
        = new(1, static (id, doc, record, target) => Referenced(doc, target, reference => Products.Accepted(() => record.SetObjRef(id, reference))), static (id, data) => Captured(data, id));

    public static HistoryKey<(PickCapture Target, Point3d Point)> Point3dOnObject { get; } = new(
            1,
            static (id, doc, record, value) => Referenced(doc, value.Target, reference => Products.Accepted(() => record.SetPoint3dOnObject(id, reference, value.Point))),
            static (id, data) => from target in Captured(data, id)
                                 from point in Products.Accepted(() => (data.TryGetPoint3dOnObject(id, out Point3d value), value))
                                 select (target, point));

    private static HistoryKey<T> Plain<T>(Func<int, HistoryRecord, T, bool> write, Func<int, ReplayHistoryData, (bool Accepted, T Out)> read) where T : notnull
        => new(1, (id, _, record, value) => Products.Accepted(() => write(id, record, value)), (id, data) => Products.Accepted(() => read(id, data)));

    private static IO<Unit> Referenced(RhinoDoc doc, PickCapture target, Func<ObjRef, IO<Unit>> write)
        => use(() => new ObjRef(doc, target.ObjectId, Conversions.Unset(target.GeometryComponentIndex))).Bind(write).Bracket();

    private static IO<PickCapture> Captured(ReplayHistoryData data, int slot)
        => use(Products.Of(() => data.GetRhinoObjRef(slot))).Bind(PickCapture.Of).Bracket();
}
