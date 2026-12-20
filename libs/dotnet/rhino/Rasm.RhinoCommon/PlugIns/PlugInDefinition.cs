using Rasm.Storage.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Render;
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

public sealed record DocumentBinding(HeadlessSources Sources, Func<RhinoDoc, IO<Unit>> Attach);

public sealed record DocumentSlot<T>(Guid Key) where T : notnull {
    private (Type Type, Guid Key) Entry => (typeof(T), Key);

    public IO<Option<T>> Read(RhinoDoc doc)
        => IO.lift(() => doc.RuntimeData.TryGetValue(Entry, out object? held) && held is T typed ? Some(typed) : Option<T>.None).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc, T value) => IO.lift(() => { doc.RuntimeData[Entry] = value; }).OnMainThread;

    public IO<bool> Remove(RhinoDoc doc) => IO.lift(() => doc.RuntimeData.Remove(Entry)).OnMainThread;

    public IO<T> GetOrAdd(RhinoDoc doc, IO<T> create)
        => Read(doc).Bind(found => found.Match(
            Some: IO.pure,
            None: () => create.Bind(created => Write(doc, created).Map(_ => created)))).OnMainThread;

    public IO<T> Hold(RhinoDoc doc, IO<T> create)
        => (from value in create
            from held in Scopes.Acquired(
                IO.lift(() => {
                    doc.RuntimeData[Entry] = value;
                    return new object();
                }),
                _ => IO.lift(() => {
                    if (doc.RuntimeData.TryGetValue(Entry, out object? current) && Equals(current, value))
                        _ = doc.RuntimeData.Remove(Entry);
                }).OnMainThread)
            select value).OnMainThread;
}

public sealed record PlugInDefinition {

    // --- [CONTENTS]

    public Option<CommandPresentation> Presentation { get; init; }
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
    public Seq<IO<Unit>> Started { get; init; }
    public Seq<DocumentBinding> Documents { get; init; }
    public Seq<IO<Unit>> Stopping { get; init; }
    public Option<Func<PlugIn.UnknownUserDataEventArgs, IO<Unit>>> UnknownUserData { get; init; }
    public Option<Func<RenderTexture, bool>> IsTextureSupported { get; init; }
    public Seq<ComputeEndpoint> Endpoints { get; init; }
    public Seq<DocumentFrame> Frames { get; init; }
    public Seq<ChunkFrame> Chunks { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<nint, IO<Unit>>> HelpWindow { get; init; }
    public Option<object> Published { get; init; }

    // --- [APPLICATION]

    public IO<Unit> Apply(Seq<Registration> registered)
        => from valid in IO.lift(() => Fault.Unless(Frames.IsEmpty || Chunks.IsEmpty, RhinoReason.Invalid, nameof(Chunks)))
           from plugIn in IO.lift(static () => Session.PlugIn)
           from body in IO.lift(static () => Session.Assembly)
           from dependencies in toSeq(Dependencies.Distinct()).MapM(static reference => InstalledPlugIns.Load(reference, new LoadOptions()))
           let root = HostLifecycle.PackageFolder().ToOption() || FilePath.From(body.Location).ToOption().Map(static file => file.Folder)
           from folders in AssemblyFolders.MapM(folder => IO.lift<FolderPath>(folder switch {
               OutputFolder.Absolute { Folder: var absolute } => absolute,
               OutputFolder.BesideDocument { Segments: var segments } => root
                   .ToFin(Fault.Of(RhinoReason.Missing, folder))
                   .Bind(baseFolder => FolderPath.From(Path.Join([baseFolder.To(), .. segments.Map(static segment => segment.To())]))),
           }))
           from searched in IO.lift(() => toSeq(folders.Distinct()).Iter(static folder => AssemblyResolver.AddSearchFolder(folder.To())))
           from scanned in Registrations.Register(plugIn, body, registered)
           from endpoints in ComputeEndpoint.Register(Endpoints)
           from commands in Calls.Each(Commands.Map((command, index) => command.Register(plugIn, index)))
           from views in ViewCatalog.Load(new ViewCatalog(Views) { Help = Help })
           from toolbars in Toolbars.Filter(static file => !file.Menus.IsEmpty || !file.Extensions.IsEmpty).Traverse(static file => file.Register).As()
           from effects in when(registered.Exists(static registration => registration is Registration.Scan { Scanner: var scanner } && scanner == Scanner.Effects), EffectList.Following).As()
           from modes in Modes.Traverse(DisplayModes.Declared).As()
           from themes in when(!Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
           from scheme in Scheme.Active
           from schemes in Schemes(scheme).Applied(scheme, body)
           from loaded in Load.IterM(identity).Scoped()
           from documents in Documents.IterM(static binding => DocumentEvents.Each(binding.Attach, binding.Sources)).Scoped()
           from unknown in UnknownUserData.Traverse(static handler => HostLifecycle.UnknownUserData.Within(handler)).As().Scoped()
           from started in unless(Started.IsEmpty, HostLifecycle.WhenInitialized(Started.IterM(identity))).As()
           select unit;
}
