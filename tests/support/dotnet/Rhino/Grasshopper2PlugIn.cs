using Grasshopper2.Framework;
using Rasm.Rhino;
using Rasm.Rhino.PlugIns;
using Rhino.PlugIns;
using Xunit;

namespace Rasm.Testing.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class Grasshopper2PlugIn : ICollectionFixture<Grasshopper2PlugIn>, IAsyncLifetime {
    public async ValueTask InitializeAsync() =>
        await RhinoHost.RunAsync((PlugInRegistry.LoadPlugIns([PlugIn.IdFromName("Grasshopper2")]) >> IO.lift(static () => {
            Assert.Equal(0, PluginServer.LoadAllScopedPlugins().failed);
            Assert.All(
                typeof(Grasshopper2PlugIn).Assembly.GetTypes().Where(static type => type is { IsAbstract: false, ContainsGenericParameters: false } && type.IsAssignableTo(typeof(GrasshopperIO.IStorable))),
                static type => {
                    Assert.True(GrasshopperIO.IO.ValidateIStorable(type, out string reason), $"{type.FullName} could not be deserialized. {reason}");
                    Assert.True(GrasshopperIO.IO.TryGetIoId(type, out Guid id), $"{type.FullName} did not expose a Grasshopper serialization ID.");
                    _ = GrasshopperIO.IO.RegisterRestorableType(type, id);
                    Assert.Equal(type, GrasshopperIO.IO.ResolveType(id));
                });
        })).OnUiThread());

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
