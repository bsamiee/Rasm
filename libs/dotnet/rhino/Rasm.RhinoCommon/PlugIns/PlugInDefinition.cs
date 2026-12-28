using System.Reflection;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPlugInDefinition {
    public PlugInDefinition PlugIn { get; }
}

public sealed record PlugInDefinition : IPlugInDefinition {
    PlugInDefinition IPlugInDefinition.PlugIn => this;

    public Option<CommandPresentation> Presentation { get; init; }
    public Option<PlugInLoadTime> LoadTime { get; init; }
    public Option<LicenseDefinition> License { get; init; }
    public Seq<PlugInReference> Dependencies { get; init; }
    public Seq<OutputFolder> AssemblyFolders { get; init; }
    public Seq<CommandDefinition> Commands { get; init; }
    public Seq<HostView> Views { get; init; }
    public Seq<Registration> Registered { get; init; }
    public Option<RuiFile> Toolbars { get; init; }
    public Seq<RhinoTheme> Themes { get; init; }
    public Func<Scheme, SchemeDefinition> Schemes { get; init; } = static _ => new();
    public Func<Either<Skin, PlugIn>, Assembly, IO<ILogger>> Logger { get; init; } = static (_, assembly) => CommandWindowLoggerProvider.Logger(assembly);
    public Seq<IO<Unit>> Startup { get; init; }
    public Seq<IO<Unit>> Load { get; init; }
    public Option<Func<RenderTexture, bool>> IsTextureSupported { get; init; }
    public Seq<ComputeEndpoint> Endpoints { get; init; }
    public Seq<DocumentFrame> Frames { get; init; }
    public Seq<ChunkFrame> Chunks { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<nint, IO<Unit>>> HelpWindow { get; init; }
    public Option<object> Published { get; init; }

    public IO<Unit> Apply(Seq<Registration> registered)
        => from valid in IO.lift(() => Fault.Unless(Frames.IsEmpty || Chunks.IsEmpty, RhinoReason.Invalid, nameof(Chunks)))
           from session in IO.lift(static () => Session.Current)
           from plugIn in IO.lift(session.PlugIn)
           let body = session.Assembly
           from dependencies in InstalledPlugIns.Load(Dependencies)
           let root = PlugInFolders.Package().ToOption() || FilePath.From(body.Location).ToOption().Map(static file => file.Folder)
           from folders in AssemblyFolders.MapM(folder => IO.lift(folder switch {
               OutputFolder.Absolute { Folder: var absolute } => absolute,
               OutputFolder.BesideDocument { Segments: var segments } => root
                   .ToFin(Fault.Of(RhinoReason.Missing, folder))
                   .Bind(baseFolder => FolderPath.From(Path.Join([baseFolder.To(), .. segments.Map(static segment => segment.To())]))),
           }))
           from searched in IO.lift(() => toSeq(folders.Distinct()).Iter(static folder => AssemblyResolver.AddSearchFolder(folder.To())))
           from scanned in Registrations.Register(plugIn, registered + Registered)
           from endpoints in ComputeEndpoint.Register(Endpoints)
           from commands in CommandDefinition.Register(session, plugIn, Commands)
           from views in ViewCatalog.Load(new ViewCatalog(Views) { Help = Help })
           from toolbars in Toolbars.Filter(static file => !file.Menus.IsEmpty || !file.Extensions.IsEmpty).Traverse(static file => file.Register).As()
           from startup in Startup.IterM(identity).Scoped()
           from themes in when(!Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
           from scheme in Scheme.Active
           from schemes in Schemes(scheme).Applied(scheme, body)
           from loaded in Load.IterM(identity).Scoped()
           select unit;
}
