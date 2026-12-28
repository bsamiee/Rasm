using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Events;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class NativeEvents {
    internal static DocumentEvent<T> Of<T>(
        rhino_event_flags kinds, SentEntry<rhino_event, Option<T>> read, Func<T, Option<uint>>? document = null, Option<Guid> subject = default, [CallerMemberName] string label = "")
        => new(label, (headless, wanted, deliver) => Watched(label, kinds, headless, wanted, rhino_event_delivery.main_thread,
            raised => read(raised).Iter(deliver).Return(rhino_status.done), subject), document ?? (static _ => None));

    internal static IO<Unit> Watched(
        string label, rhino_event_flags kinds, HeadlessSources headless, Option<uint> document, rhino_event_delivery delivery, NativeEntry<rhino_event> receive, Option<Guid> subject = default)
        => unitIO.Bind(_ => Native.Available
            ? Registered(label, new() {
                kinds = kinds, subject = Conversions.Unset(subject), document = Conversions.Unset(document), headless = (rhino_headless_flags)headless, delivery = delivery,
            }, receive)
            : IO.fail<Unit>(Native.Unavailable));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Registered(string label, rhino_watch watch, NativeEntry<rhino_event> receive)
        => Native.Register(label, receive, (session, context, handle) => {
            rhino_watch held = watch;
            return DocumentNative.rhino_watch_register(session, &held, new() { on = &Raised, released = &Native.Released, context = context }, handle);
        }).Map(static _ => unit);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status Raised(void* context, rhino_event* raised) => Native.Dispatch<NativeEntry<rhino_event>>(context, receive => receive(raised));

    // --- [FACTS]

    internal static Option<RhinoDoc> Opened(uint serial) => Conversions.Present(serial).Bind(static id => Optional(RhinoDoc.FromRuntimeSerialNumber(id)));

    internal static ObjectRevision Revision(rhino_object_revision held) => new(held.id, held.serial);

    internal static Seq<T> Rows<T>(T* rows, nuint count) where T : unmanaged => [.. new ReadOnlySpan<T>(rows, checked((int)count))];
}
