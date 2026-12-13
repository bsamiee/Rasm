#if !WINDOWS
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NativeHost {
    internal static IO<T> With<T>(IO<T> body)
        => (from plugin in IO.lift(static () => Conversions.Required(PlugIn.Find(PlugIn.IdFromName("Grasshopper2"))))
            from session in use(Session.Bind(plugin, typeof(NativeHost)), static _ => Session.Close)
            from result in body
            select result).Bracket().OnUiThread();
}
#endif
