using System.Globalization;
using Grasshopper2.Framework;
using Rasm.Grasshopper;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.RhinoCommon.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public static class Grasshopper2BenchPlugIn {

    private static readonly Lazy<Unit> s_loaded = new(LoadOnce, LazyThreadSafetyMode.ExecutionAndPublication);

    public static Unit EnsureLoaded() => s_loaded.Value;

    private static Unit LoadOnce()
        => RhinoBenchHost.Run(InstalledPlugIns.Load(new PlugInReference.Named("Grasshopper2"), new LoadOptions()).Bind(static _ => IO.lift(static () =>
            PluginServer.LoadAllScopedPlugins().failed switch {
                0 => PluginShell.Registered(typeof(Grasshopper2BenchPlugIn).Assembly, None).Traverse(static row => row.Bind(Serialized)).As().Map(static _ => unit).ThrowIfFail(),
                var failed => throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Grasshopper 2 failed to load {failed} scoped plug-ins.")),
            })).OnMainThread);

    private static Fin<Type> Serialized(Type type)
        => (GrasshopperIO.IO.ValidateIStorable(type, out string reason), GrasshopperIO.IO.TryGetIoId(type, out Guid id)) switch {
            (false, _) => Error.New($"{type.FullName} could not be deserialized: {reason}"),
            (_, false) => Error.New($"{type.FullName} did not expose a Grasshopper serialization ID."),
            _ when GrasshopperIO.IO.ResolveType(id) != type => Error.New($"{type.FullName} did not resolve back from Grasshopper serialization ID {id}."),
            _ => type,
        };
}
