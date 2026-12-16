using System;
using System.Collections.Immutable;
using System.IO;
using System.Reflection;
using System.Runtime.Loader;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;

namespace Rasm.Grasshopper.Plugins;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class PluginInfo : Plugin {
    private readonly (Action HarvestCustomTypes, Action OnLoaded, IIcon Icon, ImmutableArray<Assembly> SatelliteAssemblies, string? LicenceDescription, string? LicenceAgreement, string? DocumentationFolder) members;

    public PluginInfo() {
        AssemblyLoadContext.GetLoadContext(Assembly)?.LoadFromAssemblyPath(Path.ChangeExtension(Path.ChangeExtension(Location, extension: null), Path.GetExtension(Location)));
        Delegate attach = GrasshopperShell.Attach;
        members = ((Func<Plugin, (Action, Action, IIcon, ImmutableArray<Assembly>, string?, string?, string?)>)attach)(this);
    }

    public override IIcon Icon => members.Icon;

    public override string LicenceDescription => members.LicenceDescription ?? base.LicenceDescription;

    public override string LicenceAgreement => members.LicenceAgreement ?? base.LicenceAgreement;

    public override string DocumentationFolder => members.DocumentationFolder ?? base.DocumentationFolder;

    protected override Assembly[] SatelliteAssemblies => [.. members.SatelliteAssemblies];

    protected override void HarvestCustomTypes() => members.HarvestCustomTypes();

    public override void OnLoaded() => members.OnLoaded();
}
