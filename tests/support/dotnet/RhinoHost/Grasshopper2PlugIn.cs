using Grasshopper2.Framework;
using Rasm.Grasshopper;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [SERVICES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class Grasshopper2PlugIn : ICollectionFixture<Grasshopper2PlugIn>, IAsyncLifetime {
    public async ValueTask InitializeAsync()
        => await RhinoHost.RunAsync((InstalledPlugIns.Load(new PlugInReference.Named("Grasshopper2"), new LoadOptions()) >> IO.lift(static () => {
            Assert.Equal(0, PluginServer.LoadAllScopedPlugins().failed);
            Assert.All(
                PluginShell.Registered(typeof(Grasshopper2PlugIn).Assembly, None),
                static row => {
                    Type type = row.ThrowIfFail();
                    Assert.True(GrasshopperIO.IO.ValidateIStorable(type, out string reason), $"{type.FullName} could not be deserialized. {reason}");
                    Assert.True(GrasshopperIO.IO.TryGetIoId(type, out Guid id), $"{type.FullName} did not expose a Grasshopper serialization ID.");
                    Assert.Equal(type, GrasshopperIO.IO.ResolveType(id));
                });
        })).OnMainThread);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
