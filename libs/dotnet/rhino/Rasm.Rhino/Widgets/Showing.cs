using System.Runtime.Versioning;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
internal static unsafe class Hosts {
    public static IO<RasmRhinoHandle> Attached(ShownWidget shown, WidgetHost host) =>
        host.Switch(
            shown,
            overlay: static (list, held) => Native.Acquire(list, (session, attached) => {
                RasmRhinoOverlay row = new() {
                    viewport = held.Viewport.IfNone(Guid.Empty),
                    owner = held.Owner.IfNone(Guid.Empty),
                    document = held.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u),
                };
                return NativeMethods.rasm_rhino_ui_object_add(session, list.Handle, &row, attached);
            }),
            resident: static (list, held) => Resident(list, held.Document, held.Associated, held.Follows, &NativeMethods.rasm_rhino_widgets_object_add),
            phantom: static (list, held) => Resident(list, held.Document, held.Associated, held.Follows, &NativeMethods.rasm_rhino_widgets_phantom_object_add));

    public static IO<RasmRhinoHandle> Grips(ShownWidget shown, RhinoObject owner) =>
        Native.Acquire(shown, (session, attached) =>
            NativeMethods.rasm_rhino_grips_enable(session, shown.Handle, new RasmRhinoObject { document = owner.Document.RuntimeSerialNumber, id = owner.Id }, attached));

    private static IO<RasmRhinoHandle> Resident(
        ShownWidget shown,
        RhinoDoc document,
        Seq<Guid> associated,
        bool follows,
        delegate*<RasmRhinoSession*, RasmRhinoHandle, RasmRhinoResident*, RasmRhinoHandle*, RasmRhinoStatus> add) =>
        Native.Acquire(shown, (session, attached) => {
            fixed (Guid* ids = associated.ToArray()) {
                RasmRhinoResident row = new() { associated = ids, associated_count = (nuint)associated.Count, document = document.RuntimeSerialNumber, follows = Convert.ToByte(follows) };
                return add(session, shown.Handle, &row, attached);
            }
        });
}
