using Rasm.Data.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ComputeEndpoint(string Path, Type Type) {
    internal static IO<Unit> Register(Seq<ComputeEndpoint> endpoints)
        => unless(endpoints.IsEmpty,
            from installed in IO.lift(static () => HostUtils.GetCustomComputeEndpoints().ToLookup(static row => row.Item1, static row => row.Item2, StringComparer.Ordinal))
            from requested in IO.lift(Conversions.Unique(toSeq(endpoints.Distinct()).Strict(), static endpoint => endpoint.Path, StringComparer.Ordinal))
            from free in IO.lift(requested.Traverse(endpoint => Fault.Unless(
                installed[endpoint.Path].All(type => type == endpoint.Type), RhinoReason.Taken, endpoint)).As())
            from registered in IO.lift(() => requested.Filter(endpoint => !installed.Contains(endpoint.Path))
                .Iter(static endpoint => HostUtils.RegisterComputeEndpoint(endpoint.Path, endpoint.Type)))
            select unit).As();
}

public sealed record PlugInDefinition {

    // --- [CONTENTS]

    public Option<Presentation> Presentation { get; init; }
    public Option<PlugInLoadTime> LoadTime { get; init; }
    public Option<LicenseDefinition> License { get; init; }
    public Seq<PlugInReference> Dependencies { get; init; }
    public Seq<OutputFolder> AssemblyFolders { get; init; }
    public Seq<CommandDefinition> Commands { get; init; }
    public Seq<HostView> Views { get; init; }
    public Option<RuiFile> Toolbars { get; init; }
    public Option<DisplayModeSpec> Modes { get; init; }
    public Seq<RhinoTheme> Themes { get; init; }
    public Func<Scheme, SchemeDefinition> Schemes { get; init; } = static _ => new();
    public Seq<string> Instrumentation { get; init; }
    public Seq<IO<Unit>> Load { get; init; }
    public Seq<ComputeEndpoint> Endpoints { get; init; }
    public Seq<DocumentFrame> Frames { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<nint, IO<Unit>>> HelpWindow { get; init; }
    public Option<object> Published { get; init; }

    // --- [APPLICATION]

    public IO<Unit> Apply(Seq<Registration> registered)
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from body in IO.lift(static () => Session.Assembly)
           from dependencies in toSeq(Dependencies.Distinct()).MapM(static reference => InstalledPlugIns.Load(reference, new LoadOptions()))
           let location = FilePath.From(body.Location).ToOption()
           from folders in IO.lift(AssemblyFolders.Traverse(folder => folder.Of(location)).As())
           from searched in IO.lift(() => toSeq(folders.Distinct()).Iter(static folder => AssemblyResolver.AddSearchFolder(folder.To())))
           from scanned in Registrations.Register(plugIn, body, registered)
           from endpoints in ComputeEndpoint.Register(Endpoints)
           from commands in Calls.Each(Commands.Map((command, index) => command.Register(plugIn, index)))
           from views in ViewCatalog.Load(new ViewCatalog(Views) { Help = Help })
           from toolbars in Toolbars.Filter(static file => !file.Menus.IsEmpty || !file.Extensions.IsEmpty).Traverse(static file => file.Register).As()
           from effects in EffectList.Following
           from modes in Modes.Traverse(DisplayModes.Declared).As()
           from themes in when(!Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
           let scheme = Scheme.Current
           from schemes in Schemes(scheme).Applied(scheme, body)
           from loaded in Load.MapM(identity).Scoped()
           select unit;
}
