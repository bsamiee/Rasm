using System.Globalization;
using Grasshopper2.Framework;
using Rasm.Rhino;
using Rasm.Rhino.PlugIns;
using Rhino.PlugIns;

namespace Rasm.Benchmarks.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

public static class Grasshopper2BenchPlugIn {

    private static readonly Lazy<Unit> s_loaded = new(LoadOnce, LazyThreadSafetyMode.ExecutionAndPublication);

    private static Guid Id => PlugIn.IdFromName("Grasshopper2");

    public static Unit EnsureLoaded() => s_loaded.Value;

    public static IO<Unit> BindNativeSession() =>
        from plugin in IO.lift(static () => Conversions.Required(PlugIn.Find(Id)))
        from session in use(Session.Bind(plugin, typeof(Grasshopper2BenchPlugIn)), static _ => Session.Close)
        select unit;

    private static Unit LoadOnce() =>
        RhinoBenchHost.Run((PlugInRegistry.LoadPlugIns([Id]) >> IO.lift(static () => {
            int failed = PluginServer.LoadAllScopedPlugins().failed;
            if (failed is not 0)
                throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Grasshopper 2 failed to load {failed} scoped plug-ins."));
            toSeq(typeof(Grasshopper2BenchPlugIn).Assembly.GetTypes().Where(static candidate => candidate is { IsAbstract: false, ContainsGenericParameters: false } && candidate.IsAssignableTo(typeof(GrasshopperIO.IStorable))))
                .Iter(static type => {
                    if (!GrasshopperIO.IO.ValidateIStorable(type, out string reason))
                        throw new InvalidOperationException($"{type.FullName} could not be deserialized: {reason}");
                    if (!GrasshopperIO.IO.TryGetIoId(type, out Guid id))
                        throw new InvalidOperationException($"{type.FullName} did not expose a Grasshopper serialization ID.");
                    _ = GrasshopperIO.IO.RegisterRestorableType(type, id);
                    if (GrasshopperIO.IO.ResolveType(id) != type)
                        throw new InvalidOperationException($"{type.FullName} did not resolve back from Grasshopper serialization ID {id}.");
                });
        })).OnUiThread());
}
