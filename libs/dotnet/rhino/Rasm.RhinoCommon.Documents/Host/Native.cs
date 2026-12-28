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
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate rhino_status NativeEntry<T>(T* value) where T : unmanaged;

public delegate rhino_status RowsEntry<TValue>(TValue* value, rhino_rows rows) where TValue : unmanaged;

public delegate rhino_status RowBatchesEntry<TValue>(TValue* value, rhino_rows rows, rhino_rows extra) where TValue : unmanaged;

public delegate rhino_status SessionEntry<T>(rhino_session* session, T* value) where T : unmanaged;

public delegate rhino_status NativeRegistration(rhino_session* session, void* context, rhino_handle* handle);

public delegate T SentEntry<TValue, out T>(TValue* value) where TValue : unmanaged;

internal sealed record HostArchive(
    [property: JsonPropertyName("archive3dm")] int Version, [property: JsonPropertyName("opennurbs")] uint OpenNurbs, [property: JsonPropertyName("data")] byte[] Data);

internal sealed unsafe class NativeSession() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {
    public static Fin<NativeSession> Open(Guid product)
        => OperatingSystem.IsMacOS()
            ? use(static () => new NativeSession()).Bind(held => IO.lift(() => Adopted(held, product))).BracketFail().RunSafe()
                .MapFail(static error => error.ToException() is TypeInitializationException { InnerException: { } cause } ? Error.New(cause) : error)
            : Fault.Of(RhinoReason.Unsupported, product);

    private static Fin<NativeSession> Adopted(NativeSession held, Guid product) {
        rhino_session* opened = null;
        rhino_status status = DocumentNative.rhino_session_open(product, &opened);
        held.SetHandle((nint)opened);
        return status.ToFin(product, held);
    }

    protected override bool ReleaseHandle() {
        DocumentNative.rhino_session_close((rhino_session*)handle);
        return true;
    }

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

[JsonSourceGenerationOptions(RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(HostArchive))]
internal sealed partial class HostArchives : JsonSerializerContext;

public sealed unsafe class RowReceiver<T> : IDisposable {
    internal delegate Fin<T> Reading(void* rows, int count, Func<int, Fin<Option<GeometryBase>>> take);

    private readonly object _subject;
    private readonly Reading _read;
    private GCHandle<RowReceiver.Delivery> _context;
    private Option<Fin<T>> _received;
    private GeometryBase?[] _acquired = [];

    internal RowReceiver(object subject, Reading read) => (_subject, _read, _context) = (subject, read, new GCHandle<RowReceiver.Delivery>(Receive));

    public rhino_rows Rows => new() { context = (void*)GCHandle<RowReceiver.Delivery>.ToIntPtr(_context), receive = &RowReceiver.Received };

    public Fin<TValue> Explained<TValue>(Fin<TValue> called)
        => called.MapFail(error => _received.Bind(static received => received.Match(Succ: static _ => Option<Error>.None, Fail: static fault => Some(fault))).IfNone(error));

    public Fin<T> Take<TValue>(Fin<TValue> called) {
        Fin<T> taken = _received.Match(
            Some: received => received.Bind(value => called.Map(_ => value)),
            None: () => called.Bind<T>(_ => Fault.Of(RhinoReason.Missing, _subject)));
        _acquired = taken.IsSucc ? [] : _acquired;
        return taken;
    }

    private rhino_status Receive(void* rows, nuint count, nint* geometry) {
        Fin<T> received = _received.IsSome ? Fault.Of(RhinoReason.Mismatched, _subject) : Try.lift(() => {
            int length = checked((int)count);
            _acquired = new GeometryBase?[geometry is null ? 0 : length];
            return _read(rows, length, index => Adopted(geometry, index));
        }).Run();
        _received = Some(received);
        return received.Match(
            Succ: static _ => rhino_status.done,
            Fail: static error => error.HasException<OutOfMemoryException>() ? rhino_status.out_of_memory : rhino_status.failed);
    }

    private Fin<Option<GeometryBase>> Adopted(nint* geometry, int index) {
        nint address = geometry[index];
        geometry[index] = 0;
        GeometryBase? adopted = Native.AdoptedGeometry(address);
        _acquired[index] = adopted;
        return Fault.Unless(address is 0 || adopted is not null, RhinoReason.Mismatched, _subject, index).Map(_ => Optional(adopted));
    }

    public void Dispose() {
        _context.Dispose();
        _ = Calls.Disposed(toSeq(_acquired));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Native {
    // --- [HOST_ACCESSORS]

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    public static extern nint ConstPointer(CommonObject value);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    public static extern nint ConstPointer(MeshingParameters value);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    public static extern nint NonConstPointer(CommonObject value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "ON_Object_Delete")]
    private static extern void DeleteGeometry([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, nint geometry);

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern DisplayPipeline ConstructPipeline(nint pointer);

    public static DisplayPipeline Pipeline(nint pointer) {
        ArgumentOutOfRangeException.ThrowIfZero(pointer);
        return ConstructPipeline(pointer);
    }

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
            grid_angle_radians = parameters.GridAngle,
            grid_amplification = parameters.GridAmplification,
            refine_angle_radians = parameters.RefineAngle,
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

    public static T Pinned<TItem, T>(Seq<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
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

    // --- [ROWS]

    public static Fin<Seq<T>> Rows<TRow, T>(object subject, Func<TRow, T> read, NativeEntry<rhino_rows> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Received(subject, RowReceiver.Of(subject, read), entry, held);

    public static Fin<(TValue Value, Seq<T> Rows)> Rows<TValue, TRow, T>(object subject, Func<TRow, T> read, RowsEntry<TValue> entry, params ReadOnlySpan<object?> held)
        where TValue : unmanaged where TRow : unmanaged {
        using RowReceiver<Seq<T>> rows = RowReceiver.Of(subject, read);
        Fin<TValue> called = Value<TValue>(subject, value => entry(value, rows.Rows), held);
        return from taken in rows.Take(called)
               from value in called
               select (value, taken);
    }

    public static Fin<(TValue Value, Seq<T> Rows, Seq<TExtra> Extra)> Rows<TValue, TRow, T, TExtraRow, TExtra>(
        object subject, Func<TRow, T> read, Func<TExtraRow, TExtra> readExtra, RowBatchesEntry<TValue> entry, params ReadOnlySpan<object?> held)
        where TValue : unmanaged where TRow : unmanaged where TExtraRow : unmanaged {
        using RowReceiver<Seq<T>> rows = RowReceiver.Of(subject, read);
        using RowReceiver<Seq<TExtra>> extra = RowReceiver.Of(subject, readExtra);
        Fin<TValue> called = extra.Explained(Value<TValue>(subject, value => entry(value, rows.Rows, extra.Rows), held));
        return from primary in rows.Take(called)
               from additional in extra.Take(called)
               from value in called
               select (value, primary, additional);
    }

    public static Fin<T> Read<TRow, T>(object subject, Func<ReadOnlySpan<TRow>, T> read, NativeEntry<rhino_rows> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Received(subject, RowReceiver.Spanned(subject, read), entry, held);

    public static Fin<Seq<T>> GeometryRows<T>(object subject, Func<Option<GeometryBase>, Fin<T>> read, NativeEntry<rhino_rows> entry, params ReadOnlySpan<object?> held)
        => Received(subject, RowReceiver.Geometry(subject, read), entry, held);

    public static Fin<Seq<T>> GeometryRows<TRow, T>(
        object subject, Func<TRow, Option<GeometryBase>, Fin<T>> read, NativeEntry<rhino_rows> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Received(subject, RowReceiver.Geometry(subject, read), entry, held);

    private static Fin<T> Received<T>(object subject, RowReceiver<T> receiver, NativeEntry<rhino_rows> entry, ReadOnlySpan<object?> held) {
        using RowReceiver<T> rows = receiver;
        return rows.Take(Value<byte>(subject, _ => {
            rhino_rows lent = rows.Rows;
            return entry(&lent);
        }, held));
    }

    // --- [REGISTRATIONS]

    public static IO<T> Call<T>(object subject, SessionEntry<T> entry) where T : unmanaged => IO.lift(() => Session.Native.Bind(session => session.Invoke(subject, entry))).OnMainThread;

    public static IO<rhino_handle> Acquire(object subject, SessionEntry<rhino_handle> add)
        => IO.lift(static () => Session.Native).Bind(session => Scopes.Acquired(
            IO.lift(() => session.Invoke<rhino_handle>(subject, (native, handle) => Added(native, handle, add))).OnMainThread,
            handle => IO.lift(() => session.Invoke<byte>(subject, (native, _) => DocumentNative.rhino_session_release(native, handle))).Map(unit).OnMainThread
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
            .Iter(refused => DocumentNative.rhino_session_release(session, refused));
        return added.ThrowIfFail();
    }

    // --- [CALLBACKS]

    public static rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rhino_status>> on, [CallerMemberName] string member = "") where TContext : class
        => Try.lift(() => GCHandle<object>.FromIntPtr((nint)context).Target is TContext held ? on(held) : Fault.Of(RhinoReason.Mismatched, typeof(TContext))).Run()
            .IfFail(error => Session.Failed(error, member).Return(rhino_status.declined));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context) => ignore(Try.lift(() => Freed(GCHandle<object>.FromIntPtr((nint)context))).Run().IfFail(static error => Session.Failed(error, nameof(Released))));

    private static Unit Freed(GCHandle<object> context) {
        using GCHandle<object> held = context;
        return Optional(held.Target as IDisposable).Iter(static target => target.Dispose());
    }
}

public static unsafe class RowReceiver {
    internal delegate rhino_status Delivery(void* rows, nuint count, nint* geometry);

    public static RowReceiver<Seq<T>> Of<TRow, T>(object subject, Func<TRow, T> read) where TRow : unmanaged
        => Spanned<TRow, Seq<T>>(subject, rows => LanguageExt.Seq.createRange(rows).Map(read).Strict());

    public static RowReceiver<T> Spanned<TRow, T>(object subject, Func<ReadOnlySpan<TRow>, T> read) where TRow : unmanaged
        => new(subject, (rows, count, _) => read(new ReadOnlySpan<TRow>(rows, count)));

    public static RowReceiver<Seq<T>> Geometry<T>(object subject, Func<Option<GeometryBase>, Fin<T>> read)
        => new(subject, (_, count, take) => Each(count, index => take(index).Bind(read)));

    public static RowReceiver<Seq<T>> Geometry<TRow, T>(object subject, Func<TRow, Option<GeometryBase>, Fin<T>> read) where TRow : unmanaged
        => new(subject, (rows, count, take) => Each(count, index => take(index).Bind(made => read(((TRow*)rows)[index], made))));

    private static Fin<Seq<T>> Each<T>(int count, Func<int, Fin<T>> read)
        => toSeq(Enumerable.Range(0, count)).TraverseM(index => read(index).MapFail(error => Error.Many(error.FoldM(leaf =>
            Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault.At(index) : leaf)).As()))).As().Map(static values => values.Strict());

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    internal static rhino_status Received(void* context, void* rows, nuint count, ON_Geometry** geometry)
        => GCHandle<Delivery>.FromIntPtr((nint)context).Target?.Invoke(rows, count, (nint*)geometry) ?? rhino_status.invalid;
}
