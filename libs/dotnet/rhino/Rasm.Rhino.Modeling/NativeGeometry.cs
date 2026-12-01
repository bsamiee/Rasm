using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rhino.Runtime;

namespace Rasm.Rhino.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

internal unsafe delegate RasmRhinoStatus GeometryEntry(void* source, void** made);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class NativeGeometry {
    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Made<T>(GeometryBase source, GeometryEntry entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase =>
        from address in Native.Call<nint>((member, line), (_, made) => {
            RasmRhinoStatus status = entry((void*)Interop.NativeGeometryConstPointer(source), (void**)made);
            GC.KeepAlive(source);
            return status;
        })
        from made in Products.Of(() => Interop.CreateFromNativePointer(address), member, line)
        from typed in IO.lift(Conversions.Cast<T>(made))
        select typed;
}
