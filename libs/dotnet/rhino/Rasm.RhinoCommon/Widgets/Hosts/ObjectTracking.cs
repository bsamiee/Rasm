using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal static unsafe class ObjectTracking {
    internal static Fin<Unit> Transferred(ObjectTable objects, RhinoObject made, void** replacement)
        => (OwnedPointer(made), made.RuntimeSerialNumber) switch {
            (not 0 and var native, > 0u and var serial) => Try.lift(fun(() => Track(objects, serial, made, native))).Run().BiMap(
                Succ: _ => {
                    ObjectSerial(made) = serial;
                    OwnedPointer(made) = 0;
                    *replacement = (void*)native;
                    return unit;
                },
                Fail: error => {
                    Optional(Tracked(objects))
                        .Filter(tracked => tracked.TryGetValue(serial, out RhinoObject? found) && ReferenceEquals(found, made))
                        .Iter(tracked => tracked.Remove(serial));
                    return error;
                }),
            _ => Fault.Of(RhinoReason.Invalid, made.GetType()),
        };

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);

    internal static Unit Released(RhinoObject made) => OwnedPointer(made) is 0 ? unit : fun(made.Dispose)();
}
