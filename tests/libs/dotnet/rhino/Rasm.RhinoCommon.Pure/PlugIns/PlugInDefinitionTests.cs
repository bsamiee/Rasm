using System.Reflection;
using System.Runtime.Loader;
using Rasm.RhinoCommon.PlugIns;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlugInDefinitionTests {

    // --- [PLATFORM_DEPENDENCIES]

    [Fact]
    public void AllPlugInTypesLoadWhenTheMacFrameworkIsAbsent() {
        Assembly plugIn = typeof(PlugInDefinition).Assembly;
        WithoutMacOS isolated = new();
        try {
            Assembly loaded = isolated.LoadFromAssemblyPath(plugIn.Location);
            Assert.Contains(loaded.GetTypes(), static type => type.MetadataToken == typeof(PlugInDefinition).MetadataToken);
        } finally {
            isolated.Unload();
        }
    }

    private sealed class WithoutMacOS() : AssemblyLoadContext(isCollectible: true) {
        protected override Assembly? Load(AssemblyName assemblyName)
            => string.Equals(assemblyName.Name, "Microsoft.macOS", StringComparison.Ordinal)
                ? throw new FileLoadException(assemblyName.FullName)
                : null;
    }
}
