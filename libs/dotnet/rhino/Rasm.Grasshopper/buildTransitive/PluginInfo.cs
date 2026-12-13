using System;
using System.IO;
using System.Reflection;
using System.Runtime.Loader;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;

namespace Rasm.Grasshopper.Plugins;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class PluginInfo : Plugin {
    private readonly (Action OnLoaded, IIcon Icon) members;

    public PluginInfo() {
        AssemblyLoadContext.GetLoadContext(Assembly)?.LoadFromAssemblyPath(Path.ChangeExtension(Path.ChangeExtension(Location, extension: null), Path.GetExtension(Location)));
        Delegate attach = GrasshopperShell.Attach;
        members = ((Func<Plugin, (Action OnLoaded, IIcon Icon)>)attach)(this);
        SatelliteAssemblies = [attach.Method.Module.Assembly];
    }

    public override IIcon Icon => members.Icon;

    protected override Assembly[] SatelliteAssemblies { get; }

    public override void OnLoaded() => members.OnLoaded();
}
