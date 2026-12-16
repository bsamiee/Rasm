namespace Rasm.RhinoCommon.Host;

public static class Grasshopper2BenchPlugIn {
    private static readonly Lazy<Unit> s_loaded = new(static () => RhinoBenchHost.Run(GrasshopperHost.Loaded));

    public static Unit EnsureLoaded() => s_loaded.Value;
}
