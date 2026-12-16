using System.Buffers;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using System.Runtime.Versioning;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate rasm_rhino_status NativeEntry<T>(T* value) where T : unmanaged;

public delegate rasm_rhino_status RowsEntry<TValue>(TValue* value, rasm_rhino_rows rows) where TValue : unmanaged;

public delegate rasm_rhino_status SessionEntry<T>(rasm_rhino_session* session, T* value) where T : unmanaged;

public delegate rasm_rhino_status NativeRegistration(rasm_rhino_session* session, void* context, rasm_rhino_handle* handle);

public delegate T SentEntry<TValue, out T>(TValue* value) where TValue : unmanaged;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record HostArchive([property: JsonPropertyName("archive3dm")] int Version, [property: JsonPropertyName("opennurbs")] uint OpenNurbs, [property: JsonPropertyName("data")] byte[] Data);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class NativeSession() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {

    // --- [LIFECYCLE]

    public static Fin<NativeSession> Open(Guid product)
        => OperatingSystem.IsMacOSVersionAtLeast(27)
            ? use(static () => new NativeSession()).Bind(held => IO.lift(() => Adopted(held, product))).BracketFail().RunSafe()
                .MapFail(error => error.HasException<TypeInitializationException>() ? Fault.Of(RhinoReason.Unavailable, product, inner: error) : error)
            : Fault.Of(RhinoReason.Unavailable, product);

    private static Fin<NativeSession> Adopted(NativeSession held, Guid product) {
        rasm_rhino_session* opened = null;
        rasm_rhino_status status = DocumentNative.rasm_rhino_open(product, &opened);
        held.SetHandle((nint)opened);
        return status.ToFin(product, held);
    }

    protected override bool ReleaseHandle() {
        DocumentNative.rasm_rhino_close((rasm_rhino_session*)handle);
        return true;
    }

    // --- [CALLS]

    public Fin<T> Invoke<T>(object subject, SessionEntry<T> entry) where T : unmanaged {
        T value = default;
        SafeHandleMarshaller<NativeSession>.ManagedToUnmanagedIn held = new();
        try {
            held.FromManaged(this);
            return entry((rasm_rhino_session*)held.ToUnmanaged(), &value).ToFin(subject, value);
        } catch (ObjectDisposedException) when (IsClosed) {
            return Fault.Of(RhinoReason.Missing, subject);
        } finally {
            held.Free();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Native {

    // --- [AVAILABILITY]

    [SupportedOSPlatformGuard("macos")]
    public static bool Available => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    // --- [VALUES]

    public static rasm_rhino_color Argb(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };

    public static Color Argb(rasm_rhino_color color) => Color.FromArgb(unchecked((int)color.argb));

    public static rasm_rhino_mesh_parameters Meshing(MeshingParameters parameters) {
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
            subd_location = (rasm_rhino_subd_location)subd.MeshLocation,
            subd_absolute = subd.DisplayDensityIsAbsolute,
            jagged_seams = parameters.JaggedSeams,
            refine = parameters.RefineGrid,
            simple_planes = parameters.SimplePlanes,
            compute_curvature = parameters.ComputeCurvature,
            closed_object_post_process = parameters.ClosedObjectPostProcess,
            double_precision = parameters.DoublePrecision,
        };
    }

    public static string Text(rasm_rhino_text text) => text.count is 0 ? "" : new((char*)text.units, 0, checked((int)text.count));

    public static T Sent<T>(Option<string> text, Func<rasm_rhino_text, T> call) => text.Match(Some: held => Sent(held, call), None: () => call(default));

    public static T Sent<TValue, T>(Option<TValue> value, SentEntry<TValue, T> call) where TValue : unmanaged
        => value.Match(Some: held => Pinned(new[] { held }, call), None: () => call(null));

    public static T Sent<T>(string text, Func<rasm_rhino_text, T> call) => Pinned(text.AsMemory(), units => call(new() { units = (ushort*)units, count = (nuint)text.Length }));

    public static T Cancelable<T>(Func<rasm_rhino_cancellation, T> call, CancellationToken cancellation) {
        using GCHandle<object> pinned = new(cancellation);
        return call(new() { context = (void*)GCHandle<object>.ToIntPtr(pinned), requested = &Requested });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static bool Requested(void* context) => GCHandle<object>.FromIntPtr((nint)context).Target is CancellationToken { IsCancellationRequested: true };

    public static T Pinned<TItem, T>(ReadOnlyMemory<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
        using MemoryHandle held = items.Pin();
        return call((TItem*)held.Pointer);
    }

    // --- [ARCHIVES]

    public static Fin<T> Archived<TObject, T>(Option<TObject> value, Func<rasm_rhino_archive, T> call) where TObject : CommonObject
        => value.Match(
            Some: held => Optional(held.ToJSON(options: null))
                .Bind(static json => Optional(JsonSerializer.Deserialize(json, HostArchives.Default.HostArchive)))
                .ToFin(Fault.Of(RhinoReason.Unreadable, held.GetType()))
                .Map(archive => Pinned<byte, T>(archive.Data, data => call(new() { data = data, count = (nuint)archive.Data.Length, version = archive.Version, opennurbs = archive.OpenNurbs }))),
            None: () => call(default));

    public static Fin<T> Unarchived<T>(rasm_rhino_archive archive) where T : CommonObject
        => Products.Checked<T>(
            CommonObject.FromBase64String(archive.version, unchecked((int)archive.opennurbs), Convert.ToBase64String(new ReadOnlySpan<byte>(archive.data, checked((int)archive.count)))), typeof(T));

    // --- [STATUS]

    extension(rasm_rhino_status status) {
        public Fin<T> ToFin<T>(object subject, T value, Option<int> index = default)
            => Conversions.Known(status).Bind(known => known switch {
                rasm_rhino_status.done => Fin.Succ(value),
                rasm_rhino_status.declined => Fault.Of(RhinoReason.Declined, subject, index),
                rasm_rhino_status.missing => Fault.Of(RhinoReason.Missing, subject, index),
                rasm_rhino_status.invalid => Fault.Of(RhinoReason.Invalid, subject, index),
                rasm_rhino_status.out_of_range => Fault.Of(RhinoReason.OutOfRange, subject, index),
                rasm_rhino_status.mismatched => Fault.Of(RhinoReason.Mismatched, subject, index),
                rasm_rhino_status.circular => Fault.Of(RhinoReason.Circular, subject, index),
                rasm_rhino_status.unsupported => Fault.Of(RhinoReason.Unsupported, subject, index),
                rasm_rhino_status.out_of_memory => Fault.Of(RhinoReason.OutOfMemory, subject, index),
                rasm_rhino_status.failed => Fault.Of(RhinoReason.Failed, subject, index),
            });
    }

    extension<T>(Fin<T> outcome) {
        public Fin<Option<T>> Found => outcome.Map(static value => Some(value)).BindFail(static error => Holds(error, RhinoReason.Declined) ? Option<T>.None : error);
    }

    private static bool Holds(Error error, RhinoReason reason)
        => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(held => held == reason);

    // --- [CALLS]

    public static Fin<T> Value<T>(object subject, NativeEntry<T> entry, params ReadOnlySpan<object?> held) where T : unmanaged => Called(subject, entry, default, held);

    public static Fin<T> Geometry<T>(object subject, NativeEntry<nint> entry, params ReadOnlySpan<object?> held) where T : GeometryBase
        => Called(subject, entry, default, held).Bind(made => Products.Checked<T>(Interop.CreateFromNativePointer(made), subject));

    public static Fin<Seq<T>> Rows<TRow, T>(object subject, Func<TRow, T> read, NativeEntry<rasm_rhino_rows> entry, params ReadOnlySpan<object?> held) where TRow : unmanaged
        => Rows<byte, TRow, T>(subject, read, (_, rows) => entry(&rows), held).Map(static found => found.Rows);

    public static Fin<(TValue Value, Seq<T> Rows)> Rows<TValue, TRow, T>(object subject, Func<TRow, T> read, RowsEntry<TValue> entry, params ReadOnlySpan<object?> held)
        where TValue : unmanaged where TRow : unmanaged {
        Atom<Fin<Seq<T>>> result = Atom<Fin<Seq<T>>>(Fault.Of(RhinoReason.Missing, subject));
        using GCHandle<Action<nint, nuint>> retained = new((rows, count) =>
            result.Swap(_ => Try.lift(() => toSeq(new ReadOnlySpan<TRow>((void*)rows, checked((int)count)).ToArray()).Map(read).Strict()).Run()));
        rasm_rhino_rows receiver = new() { context = (void*)GCHandle<Action<nint, nuint>>.ToIntPtr(retained), receive = &Delivered };
        return Called<TValue>(subject, value => entry(value, receiver), default, held).Bind(value => result.Value.Map(rows => (value, rows)));
    }

    public static IO<T> Call<T>(object subject, SessionEntry<T> entry) where T : unmanaged
        => IO.lift(() => Session.Native.Bind(session => session.Invoke(subject, entry))).OnMainThread;

    public static IO<rasm_rhino_handle> Acquire(object subject, SessionEntry<rasm_rhino_handle> add)
        => IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            IO.lift(() => session.Invoke<rasm_rhino_handle>(subject, (native, handle) => Added(native, handle, add))).OnMainThread,
            handle => IO.lift(() => session.Invoke<byte>(subject, (native, _) => DocumentNative.rasm_rhino_release(native, handle))).Map(unit).OnMainThread
                | @catch(static error => Holds(error, RhinoReason.Missing), static _ => IO.pure(unit))));

    public static IO<rasm_rhino_handle> Register<TContext>(object subject, TContext context, NativeRegistration register) where TContext : class
        => Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            try {
                return register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
            } finally {
                Conversions.Present(handle->pool is 0, held).Iter(static unused => Freed(unused));
            }
        });

    private static Fin<T> Called<T>(object subject, NativeEntry<T> entry, T value, ReadOnlySpan<object?> held) where T : unmanaged {
        Fin<T> answer = Available ? entry(&value).ToFin(subject, value) : Fault.Of(RhinoReason.Unavailable, subject);
        GC.KeepAlive(held.ToArray());
        return answer;
    }

    private static rasm_rhino_status Added(rasm_rhino_session* session, rasm_rhino_handle* handle, SessionEntry<rasm_rhino_handle> add) {
        Fin<rasm_rhino_status> added = Try.lift(() => add(session, handle)).Run();
        Conversions.Present(handle->pool is not 0 && !added.Exists(static status => status is rasm_rhino_status.done), *handle)
            .Iter(refused => DocumentNative.rasm_rhino_release(session, refused));
        return added.ThrowIfFail();
    }

    // --- [CALLBACKS]

    public static rasm_rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rasm_rhino_status>> on, [CallerMemberName] string member = "") where TContext : class
        => Try.lift(() => GCHandle<object>.FromIntPtr((nint)context).Target is TContext held ? on(held) : Fault.Of(RhinoReason.Mismatched, typeof(TContext))).Run()
            .IfFail(error => Session.Failed(error, member).Return(rasm_rhino_status.declined));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context)
        => ignore(Try.lift(() => Freed(GCHandle<object>.FromIntPtr((nint)context))).Run().IfFail(static error => Session.Failed(error, nameof(Released))));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Delivered(void* context, void* rows, nuint count) => GCHandle<Action<nint, nuint>>.FromIntPtr((nint)context).Target((nint)rows, count);

    private static Unit Freed(GCHandle<object> context) {
        using GCHandle<object> held = context;
        return Optional(held.Target as IDisposable).Iter(static target => target.Dispose());
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[JsonSourceGenerationOptions(RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(HostArchive))]
internal sealed partial class HostArchives : JsonSerializerContext;
