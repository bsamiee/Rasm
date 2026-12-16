using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal static unsafe class ObjectTracking {
    internal static Fin<Unit> Transferred(ObjectTable objects, RhinoObject made, void** replacement)
        => OwnedPointer(made) is not 0 and var native && *replacement is null && made.Document is null
            ? Conversions.Present(made.RuntimeSerialNumber).ToFin(Fault.Of(RhinoReason.Invalid, made.GetType()))
                .Bind(serial => Try.lift(fun(() => Track(objects, serial, made, native))).Run()
                    .Bind(_ => Fault.Unless(Tracked(objects)?.TryGetValue(serial, out RhinoObject? accepted) is true && ReferenceEquals(accepted, made), RhinoReason.Taken, serial))
                    .BiMap(
                        Succ: _ => {
                            ObjectSerial(made) = serial;
                            OwnedPointer(made) = 0;
                            GC.SuppressFinalize(made);
                            *replacement = (void*)native;
                            return unit;
                        },
                        Fail: error => {
                            Optional(Tracked(objects))
                                .Filter(tracked => tracked.TryGetValue(serial, out RhinoObject? found) && ReferenceEquals(found, made))
                                .Iter(tracked => tracked.Remove(serial));
                            return error;
                        }))
            : Fault.Of(RhinoReason.Invalid, made.GetType());

    // Rhino's grip callbacks return the unattached replacement. RhinoCommon combines
    // wrapper registration and document insertion in its public Add and Replace APIs.
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);

    internal static Unit Released(RhinoObject made) => OwnedPointer(made) is not 0 && made.Document is null ? fun(made.Dispose)() : unit;
}
