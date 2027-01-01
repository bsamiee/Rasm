using System.Buffers;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.ClangSharp;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Bindings;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate rhino_status RowsEntry<TValue>(TValue* value, rhino_rows rows) where TValue : unmanaged;
public delegate rhino_status RowBatchesEntry<TValue>(TValue* value, rhino_rows rows, rhino_rows extra) where TValue : unmanaged;
public delegate rhino_status SessionEntry<T>(rhino_session* session, T* value) where T : unmanaged;
public delegate rhino_status NativeRegistration(rhino_session* session, void* context, rhino_handle* handle);
public delegate T SentEntry<TValue, out T>(TValue* value) where TValue : unmanaged;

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
            _acquired = geometry is null ? [] : new GeometryBase?[length];
            return _read(rows, length, index => {
                if (geometry is null)
                    return Fault.Of(RhinoReason.Missing, _subject, index);
                nint address = geometry[index];
                geometry[index] = 0;
                GeometryBase? adopted = Native.AdoptedGeometry(address);
                _acquired[index] = adopted;
                return Fault.Unless(address is 0 || adopted is not null, RhinoReason.Mismatched, _subject, index).Map(_ => Optional(adopted));
            });
        }).Run();
        _received = Some(received);
        return received.Match(
            Succ: static _ => rhino_status.done,
            Fail: static error => error.HasException<OutOfMemoryException>() ? rhino_status.out_of_memory : rhino_status.failed);
    }

    public void Dispose() {
        _context.Dispose();
        _ = Calls.Disposed(toSeq(_acquired));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class NativeSession {
    internal static Fin<NativeResource> Open(Guid product)
        => OperatingSystem.IsMacOS()
            ? Try.lift(() => {
                rhino_session* opened = null;
                rhino_status status = NativeMethods.rhino_session_open(product, &opened);
                NativeResource held = new((nint)opened, static address => NativeMethods.rhino_session_close((rhino_session*)address));
                return status.ToFin(product, held).MapFail(error => Calls.Disposed(Seq(held)).Return(error));
            }).Run().MapFail(static error => error.ToException() is TypeInitializationException { InnerException: { } cause } ? Error.New(cause) : error)
            : Fault.Of(RhinoReason.Unsupported, product);

    extension(NativeResource session) {
        internal Fin<T> Invoke<T>(object subject, SessionEntry<T> entry) where T : unmanaged {
            try {
                return session.Retained(address => {
                    T value = default;
                    return entry((rhino_session*)address, &value).ToFin(subject, value);
                });
            } catch (ObjectDisposedException) when (session.IsClosed) {
                return Fault.Of(RhinoReason.Missing, subject);
            }
        }
    }
}

public static unsafe class Native {

    // --- [HOST_ACCESSORS]

    public static nint ConstPointer(CommonObject value) => value.ConstPointer();
    public static nint ConstPointer(MeshingParameters value) => value.ConstPointer();
    public static nint NonConstPointer(CommonObject value) => value.NonConstPointer();

    public static DisplayPipeline Pipeline(nint pointer) {
        ArgumentOutOfRangeException.ThrowIfZero(pointer);
        return new DisplayPipeline(pointer);
    }

    // --- [AVAILABILITY]

    [SupportedOSPlatformGuard("macos")]
    public static bool Available => OperatingSystem.IsMacOS() && Session.Native.IsSucc;

    public static Error Unavailable => Session.Native.Match(Succ: static _ => Fault.Of(RhinoReason.Unsupported, typeof(Native)), Fail: static error => error);

    // --- [VALUES]

    public static rhino_object Address(RhinoDoc doc, Guid id) => new() { document = doc.RuntimeSerialNumber, id = id };
    public static rhino_color Argb(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };
    public static Color Argb(rhino_color color) => Color.FromArgb(unchecked((int)color.argb));
    public static string Text(rhino_text text) => text.count is 0 ? "" : new((char*)text.units, 0, checked((int)text.count));

    public static T Sent<T>(Option<string> text, Func<rhino_text, T> call) => text.Match(Some: held => Sent(held, call), None: () => call(default));
    public static T Sent<TValue, T>(Option<TValue> value, SentEntry<TValue, T> call) where TValue : unmanaged => value.Match(Some: held => call(&held), None: () => call(value: null));

    public static T Sent<T>(string text, Func<rhino_text, T> call) {
        fixed (char* units = text) return call(new() { units = (ushort*)units, count = (nuint)text.Length });
    }

    public static T Cancelable<T>(Func<rhino_cancellation, T> call, CancellationToken cancellation) {
        int cancelled = 0;
        int* flag = &cancelled;
        using CancellationTokenRegistration registration = cancellation.UnsafeRegister(static state => Volatile.Write(ref *(int*)(nint)state!, 1), (nint)flag);
        return call(new() { context = flag, requested = &Requested });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static byte Requested(void* context) => Convert.ToByte(context is not null && Volatile.Read(ref *(int*)context) is not 0);

    public static T Pinned<TItem, T>(ReadOnlyMemory<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
        using MemoryHandle held = items.Pin();
        return call((TItem*)held.Pointer);
    }

    public static T Pinned<TItem, T>(Seq<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
        fixed (TItem* values = items.AsSpan()) return call(values);
    }

    public static Fin<T> Archived<TObject, T>(Option<TObject> value, Func<rhino_archive, T> call) where TObject : CommonObject
        => value.Match(
            Some: held => RhinoArchive.FromObject(held).Map(archive => Pinned(archive.Data, data =>
                call(new() { data = data, count = (nuint)archive.Data.Length, version = archive.Version, opennurbs = archive.OpenNurbs }))),
            None: () => call(default));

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

    public static Fin<T> Value<T>(object subject, SentEntry<T, rhino_status> entry, params ReadOnlySpan<object?> held) where T : unmanaged {
        T value = default;
        Fin<NativeResource> session = Session.Native;
        try {
            return session.IsFail ? (Error)session : entry(&value).ToFin(subject, value);
        } finally {
            foreach (object? owner in held) GC.KeepAlive(owner);
        }
    }

    public static Fin<T> Refusing<T>(SentEntry<int, Fin<T>> call, int lead = 0) {
        int refused = -1;
        Fin<T> answer = call(&refused);
        Option<int> index = Conversions.Present(refused).Map(at => at + lead);
        return answer.MapFail(error => index.Fold(error, static (held, at) => held.Indexed(at)));
    }

    public static Fin<T> Geometry<T>(object subject, SentEntry<nint, rhino_status> entry, params ReadOnlySpan<object?> held) where T : GeometryBase
        => Value(subject, entry, held).Bind(made => Calls.Checked<T>(AdoptedGeometry(made), subject));

    public static GeometryBase? AdoptedGeometry(nint address) {
        GeometryBase? geometry = address is 0 ? null : Interop.CreateFromNativePointer(address);
        Conversions.Present(address is not 0 && geometry is null, address).Iter(UnsafeNativeMethods.ON_Object_Delete);
        return geometry;
    }

    // --- [ROWS]

    public static Fin<Seq<T>> Rows<TRow, T>(object subject, Func<TRow, T> read, SentEntry<rhino_rows, rhino_status> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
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

    public static Fin<T> Read<TRow, T>(object subject, Func<ReadOnlySpan<TRow>, T> read, SentEntry<rhino_rows, rhino_status> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Received(subject, RowReceiver.Spanned(subject, read), entry, held);

    public static Fin<T> One<TRow, T>(object subject, Func<TRow, Fin<T>> read, SentEntry<rhino_rows, rhino_status> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Read<TRow, Fin<T>>(subject, rows => rows.IsEmpty ? Fault.Of(RhinoReason.Missing, subject) : read(rows[0]), entry, held).Bind(identity);

    public static Fin<Seq<T>> GeometryRows<T>(object subject, Func<Option<GeometryBase>, Fin<T>> read, SentEntry<rhino_rows, rhino_status> entry, params ReadOnlySpan<object?> held)
        => Received(subject, RowReceiver.Geometry(subject, read), entry, held);

    public static Fin<Seq<T>> GeometryRows<TRow, T>(
        object subject, Func<TRow, Option<GeometryBase>, Fin<T>> read, SentEntry<rhino_rows, rhino_status> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Received(subject, RowReceiver.Geometry(subject, read), entry, held);

    private static Fin<T> Received<T>(object subject, RowReceiver<T> receiver, SentEntry<rhino_rows, rhino_status> entry, ReadOnlySpan<object?> held) {
        using RowReceiver<T> rows = receiver;
        return rows.Take(Value<byte>(subject, _ => {
            rhino_rows lent = rows.Rows;
            return entry(&lent);
        }, held));
    }

    // --- [REGISTRATIONS]

    public static IO<T> Call<T>(object subject, SessionEntry<T> entry) where T : unmanaged => IO.lift(() => Session.Native.Bind(session => session.Invoke(subject, entry))).OnMainThread;

    internal static IO<Seq<T>> SessionRows<TRow, T>(object subject, Func<TRow, T> read, RowsEntry<rhino_session> entry) where TRow : unmanaged
        => IO.lift(() => Session.Native.Bind(session => {
            using RowReceiver<Seq<T>> rows = RowReceiver.Of(subject, read);
            return rows.Take(session.Invoke<byte>(subject, (native, _) => entry(native, rows.Rows)));
        })).OnMainThread;

    public static IO<rhino_handle> Acquire(object subject, SessionEntry<rhino_handle> add)
        => IO.lift(static () => Session.Native).Bind(session => Scopes.Acquired(
            IO.lift(() => session.Invoke<rhino_handle>(subject, (native, handle) => {
                Fin<rhino_status> added = Try.lift(() => add(native, handle)).Run();
                Conversions.Present(handle->pool is not 0 && !added.Exists(static status => status is rhino_status.done), *handle)
                    .Iter(refused => NativeMethods.rhino_session_release(native, refused));
                return added.ThrowIfFail();
            })).OnMainThread,
            handle => IO.lift(() => session.Invoke<byte>(subject, (native, _) => NativeMethods.rhino_session_release(native, handle))).Map(unit).OnMainThread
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

    // --- [CALLBACKS]

    public static rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rhino_status>> on, [CallerMemberName] string member = "") where TContext : class
        => Try.lift(() => context is not null && GCHandle<object>.FromIntPtr((nint)context).Target is TContext held
                ? on(held) : Fault.Of(RhinoReason.Mismatched, typeof(TContext))).Run()
            .IfFail(error => Report(error, member).Return(rhino_status.declined));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context)
        => ignore(Try.lift(() => Freed(GCHandle<object>.FromIntPtr((nint)context))).Run().IfFail(static error => Report(error, nameof(Released))));

    private static Unit Report(Error error, string member) => ignore(Try.lift(() => Session.Failed(error, member)).Run());

    private static Unit Freed(GCHandle<object> context) {
        using GCHandle<object> held = context;
        return Optional(held.Target as IDisposable).Iter(static target => target.Dispose());
    }
}

public static unsafe class RowReceiver {
    internal delegate rhino_status Delivery(void* rows, nuint count, nint* geometry);

    public static RowReceiver<Seq<T>> Of<TRow, T>(object subject, Func<TRow, T> read) where TRow : unmanaged
        => new(subject, (rows, count, _) => LanguageExt.Seq.generate(count, index => read(((TRow*)rows)[index])).Strict());

    public static RowReceiver<T> Spanned<TRow, T>(object subject, Func<ReadOnlySpan<TRow>, T> read) where TRow : unmanaged
        => new(subject, (rows, count, _) => read(new ReadOnlySpan<TRow>(rows, count)));

    public static RowReceiver<Seq<T>> Geometry<T>(object subject, Func<Option<GeometryBase>, Fin<T>> read)
        => new(subject, (_, count, take) => Each(count, index => take(index).Bind(read)));

    public static RowReceiver<Seq<T>> Geometry<TRow, T>(object subject, Func<TRow, Option<GeometryBase>, Fin<T>> read) where TRow : unmanaged
        => new(subject, (rows, count, take) => Each(count, index => take(index).Bind(made => read(((TRow*)rows)[index], made))));

    private static Fin<Seq<T>> Each<T>(int count, Func<int, Fin<T>> read)
        => toSeq(Enumerable.Range(0, count)).TraverseM(index => read(index).MapFail(error => error.Indexed(index))).As().Map(static values => values.Strict());

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    internal static rhino_status Received(void* context, void* rows, nuint count, ON_Geometry** geometry)
        => context is null ? rhino_status.invalid : Try.lift(() => GCHandle<Delivery>.FromIntPtr((nint)context).Target?.Invoke(rows, count, (nint*)geometry) ?? rhino_status.invalid).Run().IfFail(rhino_status.failed);
}
