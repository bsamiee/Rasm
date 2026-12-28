using System;
using System.Reflection;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;
#if !RHINO_SHELL
using Rasm.Grasshopper;
using Rasm.RhinoCommon;
#endif

namespace RhinoEntry;

// --- [ENTRY] ---------------------------------------------------------------------------

#if RHINO_SHELL
public sealed class Components : Plugin {
    private readonly Body<Plugin> _body = new();

    public override IIcon Icon => _body.Get(this, GrasshopperEntry.Attach).Icon;
    public override string LicenceDescription => _body.Get(this, GrasshopperEntry.Attach).Licence ?? base.LicenceDescription;
    public override string LicenceAgreement => _body.Get(this, GrasshopperEntry.Attach).Agreement ?? base.LicenceAgreement;
    public override string DocumentationFolder => _body.Get(this, GrasshopperEntry.Attach).Documentation ?? base.DocumentationFolder;
    protected override Assembly[] SatelliteAssemblies => _body.Get(this, GrasshopperEntry.Attach).Satellites();
    public override void OnLoaded() => _body.Get(this, GrasshopperEntry.Attach).Loaded();
}
#else
internal static class Components<TDefinition> where TDefinition : IDefined<GrasshopperPluginDefinition> {
    internal static PluginMembers OpenComponents(Plugin host)
#if RHINO_COMPONENTS
        => PluginShell.Attach<TDefinition>(host, standalone: true);
#else
        => PluginShell.Attach<TDefinition>(host, standalone: false);
#endif
}
#endif

internal static class GrasshopperEntry {
    public static (Action Loaded, IIcon Icon, Func<Assembly[]> Satellites, string? Licence, string? Agreement, string? Documentation) Attach(Plugin host) {
#if RHINO_SHELL
        return Body.Invoke(host, Attach);
#else
        PluginMembers body = OpenComponents(host);
        return (body.OnLoaded, body.Icon, body.SatelliteAssemblies, body.LicenceDescription, body.LicenceAgreement, body.DocumentationFolder);
#endif
    }
}
