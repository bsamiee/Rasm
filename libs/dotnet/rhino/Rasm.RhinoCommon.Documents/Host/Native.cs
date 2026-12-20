using System.Buffers;
using System.Collections.Generic;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using System.Runtime.Versioning;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate rhino_status NativeEntry<T>(T* value) where T : unmanaged;

public delegate rhino_status RowsEntry<TValue>(TValue* value, rhino_rows rows) where TValue : unmanaged;

public delegate rhino_status RowBatchesEntry<TValue>(TValue* value, rhino_rows rows, rhino_rows extra) where TValue : unmanaged;

public delegate rhino_status SessionEntry<T>(rhino_session* session, T* value) where T : unmanaged;

public delegate rhino_status NativeRegistration(rhino_session* session, void* context, rhino_handle* handle);

public delegate T SentEntry<TValue, out T>(TValue* value) where TValue : unmanaged;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record HostArchive(
    [property: JsonPropertyName("archive3dm")] int Version, [property: JsonPropertyName("opennurbs")] uint OpenNurbs, [property: JsonPropertyName("data")] byte[] Data);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class NativeSession() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {

    // --- [LIFECYCLE]

    public static Fin<NativeSession> Open(Guid product)
        => OperatingSystem.IsMacOS()
            ? use(static () => new NativeSession()).Bind(held => IO.lift(() => Adopted(held, product))).BracketFail().RunSafe()
                .MapFail(static error => error.ToException() is TypeInitializationException { InnerException: { } cause } ? Error.New(cause) : error)
            : Fault.Of(RhinoReason.Unsupported, product);

    private static Fin<NativeSession> Adopted(NativeSession held, Guid product) {
        rhino_session* opened = null;
        rhino_status status = DocumentNative.rhino_open(product, &opened);
        held.SetHandle((nint)opened);
        return status.ToFin(product, held);
    }

    protected override bool ReleaseHandle() {
        DocumentNative.rhino_close((rhino_session*)handle);
        return true;
    }

    // --- [CALLS]

    public Fin<T> Invoke<T>(object subject, SessionEntry<T> entry) where T : unmanaged {
        T value = default;
        SafeHandleMarshaller<NativeSession>.ManagedToUnmanagedIn held = new();
        try {
            held.FromManaged(this);
            return entry((rhino_session*)held.ToUnmanaged(), &value).ToFin(subject, value);
        } catch (ObjectDisposedException) when (IsClosed) {
            return Fault.Of(RhinoReason.Missing, subject);
        } finally {
            held.Free();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Native {

    private delegate rhino_status GeometryDelivery(void* rows, nuint count, void* batch, delegate* unmanaged[Cdecl]<void*, nuint, void*> take);

    private sealed class RowReceiver<TRow, T> : IDisposable where TRow : unmanaged {
        private GCHandle<Action<nint, nuint>> _context;
        private Fin<T>? _received;

        public RowReceiver(Func<ReadOnlySpan<TRow>, T> read)
            => _context = new((rows, count) => _received = Try.lift(() => read(new ReadOnlySpan<TRow>((void*)rows, checked((int)count)))).Run());

        public rhino_rows Receiver => new() { context = (void*)GCHandle<Action<nint, nuint>>.ToIntPtr(_context), receive = &Delivered };

        public Fin<T> Result(object subject) => _received ?? Fault.Of(RhinoReason.Missing, subject);

        public void Dispose() => _context.Dispose();
    }

    // --- [HOST_ACCESSORS]

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern nint ConstPointer(CommonObject value);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern nint NonConstPointer(CommonObject value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "ON_Object_Delete")]
    private static extern void DeleteGeometry([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint geometry);

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern DisplayPipeline ConstructPipeline(nint pointer);

    public static DisplayPipeline Pipeline(nint pointer) {
        ArgumentOutOfRangeException.ThrowIfZero(pointer);
        return ConstructPipeline(pointer);
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pObjectPairArray")]
    internal static extern ref nint HistoryObjectPairs(ReplayHistoryData data);

    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "_namedCallbacks")]
    internal static extern ref Dictionary<string, EventHandler<NamedParametersEventArgs>>? NamedCallbacks(
        [UnsafeAccessorType("Rhino.Runtime.HostUtils, RhinoCommon")] object? owner);

    // --- [AVAILABILITY]

    [SupportedOSPlatformGuard("macos")]
    public static bool Available => OperatingSystem.IsMacOS() && Session.Native.IsSucc;

    public static Error Unavailable => Session.Native.Match(Succ: static _ => Fault.Of(RhinoReason.Unsupported, typeof(Native)), Fail: static error => error);

    // --- [VALUES]

    public static rhino_color Argb(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };

    public static Color Argb(rhino_color color) => Color.FromArgb(unchecked((int)color.argb));

    public static rhino_mesh_parameters Meshing(MeshingParameters parameters) {
        using SubDDisplayParameters subd = parameters.SubDDisplayParameters();
        return new() {
            tolerance = parameters.Tolerance,
            relative_tolerance = parameters.RelativeTolerance,
            minimum_tolerance = parameters.MinimumTolerance,
            minimum_edge_length = parameters.MinimumEdgeLength,
            maximum_edge_length = parameters.MaximumEdgeLength,
            grid_aspect_ratio = parameters.GridAspectRatio,
            grid_angle = parameters.GridAngle,
            grid_amplification = parameters.GridAmplification,
            refine_angle = parameters.RefineAngle,
            grid_min_count = parameters.GridMinCount,
            grid_max_count = parameters.GridMaxCount,
            texture_range = (uint)parameters.TextureRange,
            subd_density = subd.DisplayDensity(SubD.Empty),
            subd_location = checked((byte)subd.MeshLocation),
            subd_absolute = subd.DisplayDensityIsAbsolute,
            jagged_seams = parameters.JaggedSeams,
            refine = parameters.RefineGrid,
            simple_planes = parameters.SimplePlanes,
            compute_curvature = parameters.ComputeCurvature,
            closed_object_post_process = parameters.ClosedObjectPostProcess,
            double_precision = parameters.DoublePrecision,
        };
    }

    public static string Text(rhino_text text) => text.count is 0 ? "" : new((char*)text.units, 0, checked((int)text.count));

    public static T Sent<T>(Option<string> text, Func<rhino_text, T> call) => text.Match(Some: held => Sent(held, call), None: () => call(default));

    public static T Sent<TValue, T>(Option<TValue> value, SentEntry<TValue, T> call) where TValue : unmanaged => value.Match(Some: held => call(&held), None: () => call(value: null));

    public static T Sent<T>(string text, Func<rhino_text, T> call) {
        fixed (char* units = text) return call(new() { units = (ushort*)units, count = (nuint)text.Length });
    }

    public static T Cancelable<T>(Func<rhino_cancellation, T> call, CancellationToken cancellation) {
        int cancelled = cancellation.IsCancellationRequested ? 1 : 0;
        int* flag = &cancelled;
        using CancellationTokenRegistration registration = cancellation.CanBeCanceled && cancelled is 0
            ? cancellation.UnsafeRegister(static state => Volatile.Write(ref *(int*)(nint)state!, 1), (nint)flag)
            : default;
        return call(new() { context = flag, requested = &Requested });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static bool Requested(void* context) => context is not null && Volatile.Read(ref *(int*)context) is not 0;

    public static T Pinned<TItem, T>(ReadOnlyMemory<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
        using MemoryHandle held = items.Pin();
        return call((TItem*)held.Pointer);
    }

    internal static T Pinned<TItem, T>(Seq<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
        fixed (TItem* values = items.AsSpan()) return call(values);
    }

    // --- [ARCHIVES]

    public static Fin<T> Archived<TObject, T>(Option<TObject> value, Func<rhino_archive, T> call) where TObject : CommonObject
        => value.Match(
            Some: held => Optional(held.ToJSON(options: null))
                .Bind(static json => Optional(JsonSerializer.Deserialize(json, HostArchives.Default.HostArchive)))
                .ToFin(Fault.Of(RhinoReason.Unreadable, held.GetType()))
                .Map(archive => Pinned<byte, T>(archive.Data, data =>
                    call(new() { data = data, count = (nuint)archive.Data.Length, version = archive.Version, opennurbs = archive.OpenNurbs }))),
            None: () => call(default));

    public static Fin<T> Unarchived<T>(rhino_archive archive) where T : CommonObject
        => Calls.Checked<T>(
            CommonObject.FromBase64String(
                archive.version, unchecked((int)archive.opennurbs), Convert.ToBase64String(new ReadOnlySpan<byte>(archive.data, checked((int)archive.count)))),
            typeof(T));

    // --- [STATUS]

    extension(rhino_status status) {
        public Fin<T> ToFin<T>(object subject, T value, Option<int> index = default)
            => Conversions.Known(status).Bind(known => known switch {
                rhino_status.done => Fin.Succ(value),
                rhino_status.declined => Fault.Of(RhinoReason.Declined, subject, index),
                rhino_status.missing => Fault.Of(RhinoReason.Missing, subject, index),
                rhino_status.invalid => Fault.Of(RhinoReason.Invalid, subject, index),
                rhino_status.out_of_range => Fault.Of(RhinoReason.OutOfRange, subject, index),
                rhino_status.mismatched => Fault.Of(RhinoReason.Mismatched, subject, index),
                rhino_status.circular => Fault.Of(RhinoReason.Circular, subject, index),
                rhino_status.unsupported => Fault.Of(RhinoReason.Unsupported, subject, index),
                rhino_status.out_of_memory => Fault.Of(RhinoReason.OutOfMemory, subject, index),
                rhino_status.failed => Fault.Of(RhinoReason.Failed, subject, index),
            });
    }

    extension<T>(Fin<T> outcome) {
        public Fin<Option<T>> Found => outcome.Map(static value => Some(value)).BindFail(static error => error.Only(RhinoReason.Declined) ? Option<T>.None : error);
    }

    // --- [CALLS]

    public static Fin<T> Value<T>(object subject, NativeEntry<T> entry, params ReadOnlySpan<object?> held) where T : unmanaged {
        T value = default;
        Fin<NativeSession> session = Session.Native;
        try {
            return session.IsFail ? (Error)session : entry(&value).ToFin(subject, value);
        } finally {
            foreach (object? owner in held) GC.KeepAlive(owner);
        }
    }

    public static Fin<T> Geometry<T>(object subject, NativeEntry<nint> entry, params ReadOnlySpan<object?> held) where T : GeometryBase
        => Value(subject, entry, held).Bind(made => Calls.Checked<T>(AdoptedGeometry(made), subject));

    public static GeometryBase? AdoptedGeometry(nint address) {
        GeometryBase? geometry = address is 0 ? null : Interop.CreateFromNativePointer(address);
        Conversions.Present(address is not 0 && geometry is null, address).Iter(static rejected => DeleteGeometry(owner: null, rejected));
        return geometry;
    }

    public static Fin<Seq<T>> Rows<TRow, T>(object subject, Func<TRow, T> read, NativeEntry<rhino_rows> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Rows<byte, TRow, T>(subject, read, (_, rows) => entry(&rows), held).Map(static found => found.Rows);

    public static Fin<(TValue Value, Seq<T> Rows)> Rows<TValue, TRow, T>(object subject, Func<TRow, T> read, RowsEntry<TValue> entry, params ReadOnlySpan<object?> held)
        where TValue : unmanaged where TRow : unmanaged => Read<TValue, TRow, Seq<T>>(subject, rows => ReadSequence(rows, read), entry, held);

    public static Fin<(TValue Value, Seq<T> Rows, Seq<TExtra> Extra)> Rows<TValue, TRow, T, TExtraRow, TExtra>(
        object subject, Func<TRow, T> read, Func<TExtraRow, TExtra> readExtra, RowBatchesEntry<TValue> entry, params ReadOnlySpan<object?> held)
        where TValue : unmanaged where TRow : unmanaged where TExtraRow : unmanaged {
        using RowReceiver<TRow, Seq<T>> rows = new(batch => ReadSequence(batch, read));
        using RowReceiver<TExtraRow, Seq<TExtra>> extra = new(batch => ReadSequence(batch, readExtra));
        return Value<TValue>(subject, value => entry(value, rows.Receiver, extra.Receiver), held)
            .Bind(value => (rows.Result(subject), extra.Result(subject)).Apply((primary, additional) => (Value: value, Rows: primary, Extra: additional)).As());
    }

    private static Seq<T> ReadSequence<TRow, T>(ReadOnlySpan<TRow> rows, Func<TRow, T> read)
        => LanguageExt.Seq.createRange(rows).Map(read).Strict();

    internal static Fin<(TValue Value, T Rows)> Read<TValue, TRow, T>(
        object subject, Func<ReadOnlySpan<TRow>, T> read, RowsEntry<TValue> entry, params ReadOnlySpan<object?> held)
        where TValue : unmanaged where TRow : unmanaged {
        using RowReceiver<TRow, T> rows = new(read);
        return Value<TValue>(subject, value => entry(value, rows.Receiver), held).Bind(value => rows.Result(subject).Map(batch => (value, batch)));
    }

    public static Fin<Seq<T>> GeometryRows<TRow, T>(
        object subject, Func<TRow, Option<GeometryBase>, Fin<T>> read, NativeEntry<rhino_owned_rows> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged {
        Option<Fin<Seq<T>>> received = None;
        GeometryBase?[] acquired = [];
        bool transferred = false;
        using GCHandle<GeometryDelivery> context = new(Receive);
        nint token = GCHandle<GeometryDelivery>.ToIntPtr(context);
        try {
            Fin<byte> called = Value<byte>(subject, _ => {
                rhino_owned_rows receiver = new() { context = (void*)token, receive = &DeliveredGeometry };
                return entry(&receiver);
            }, held);
            Fin<Seq<T>> result = received.Match(
                answer => answer.Bind(rows => called.Map(_ => rows)),
                () => called.Bind<Seq<T>>(_ => Fault.Of(RhinoReason.Missing, subject)));
            transferred = result.IsSucc;
            return result;
        } finally {
            Conversions.Present(!transferred, acquired).Iter(static geometries => Calls.Disposed(toSeq(geometries)));
        }

        rhino_status Receive(void* rows, nuint count, void* batch, delegate* unmanaged[Cdecl]<void*, nuint, void*> take) {
            Fin<Seq<T>> answer = received.IsSome
                ? Fault.Of(RhinoReason.Mismatched, subject)
                : Try.lift<Seq<T>>(() => AdoptRows((TRow*)rows, checked((int)count), batch, take)).Run();
            received = Some(answer);
            return answer.IsSucc ? rhino_status.done : rhino_status.failed;
        }

        Fin<Seq<T>> AdoptRows(TRow* rows, int count, void* batch, delegate* unmanaged[Cdecl]<void*, nuint, void*> take) {
            acquired = new GeometryBase?[count];
            return toSeq(Enumerable.Range(0, count)).TraverseM(Adopt).As().Map(static values => values.Strict());

            Fin<T> Adopt(int index) {
                nint address = (nint)take(batch, (nuint)index);
                acquired[index] = AdoptedGeometry(address);
                return address is not 0 && acquired[index] is null
                    ? Fault.Of(RhinoReason.Mismatched, subject, index)
                    : read(rows[index], Optional(acquired[index])).MapFail(error => Error.Many(error.FoldM(leaf =>
                        Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } refusal ? refusal with { Index = index } : leaf)).As()));
            }
        }
    }

    public static IO<T> Call<T>(object subject, SessionEntry<T> entry) where T : unmanaged => IO.lift(() => Session.Native.Bind(session => session.Invoke(subject, entry))).OnMainThread;

    public static IO<rhino_handle> Acquire(object subject, SessionEntry<rhino_handle> add)
        => IO.lift(static () => Session.Native).Bind(session => Scopes.Acquired(
            IO.lift(() => session.Invoke<rhino_handle>(subject, (native, handle) => Added(native, handle, add))).OnMainThread,
            handle => IO.lift(() => session.Invoke<byte>(subject, (native, _) => DocumentNative.rhino_release(native, handle))).Map(unit).OnMainThread
                | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(unit))));

    public static IO<rhino_handle> Register<TContext>(object subject, TContext context, NativeRegistration register) where TContext : class
        => Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            try {
                return register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
            } finally {
                Conversions.Present(handle->pool is 0, held).Iter(static unused => Freed(unused));
            }
        });

    private static rhino_status Added(rhino_session* session, rhino_handle* handle, SessionEntry<rhino_handle> add) {
        Fin<rhino_status> added = Try.lift(() => add(session, handle)).Run();
        Conversions.Present(handle->pool is not 0 && !added.Exists(static status => status is rhino_status.done), *handle)
            .Iter(refused => DocumentNative.rhino_release(session, refused));
        return added.ThrowIfFail();
    }

    // --- [CALLBACKS]

    public static rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rhino_status>> on, [CallerMemberName] string member = "") where TContext : class
        => Try.lift(() => GCHandle<object>.FromIntPtr((nint)context).Target is TContext held ? on(held) : Fault.Of(RhinoReason.Mismatched, typeof(TContext))).Run()
            .IfFail(error => Session.Failed(error, member).Return(rhino_status.declined));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context) => ignore(Try.lift(() => Freed(GCHandle<object>.FromIntPtr((nint)context))).Run().IfFail(static error => Session.Failed(error, nameof(Released))));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Delivered(void* context, void* rows, nuint count)
        => GCHandle<Action<nint, nuint>>.FromIntPtr((nint)context).Target?.Invoke((nint)rows, count);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status DeliveredGeometry(void* context, void* rows, nuint count, void* batch, delegate* unmanaged[Cdecl]<void*, nuint, void*> take)
        => Try.lift(() => GCHandle<GeometryDelivery>.FromIntPtr((nint)context).Target?.Invoke(rows, count, batch, take) ?? rhino_status.invalid)
            .Run().IfFail(static error => error.HasException<OutOfMemoryException>()
                ? rhino_status.out_of_memory
                : Session.Failed(error, nameof(DeliveredGeometry)).Return(rhino_status.failed));

    private static Unit Freed(GCHandle<object> context) {
        using GCHandle<object> held = context;
        return Optional(held.Target as IDisposable).Iter(static target => target.Dispose());
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[JsonSourceGenerationOptions(RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(HostArchive))]
internal sealed partial class HostArchives : JsonSerializerContext;
