using System.Reflection;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.PlugIns.Licenses;
using Rasm.Rhino.Render.Content;
using Rasm.Rhino.Render.Effects;
using Rasm.Rhino.Render.Sessions;
using Rasm.Rhino.UI;
using Rasm.Telemetry;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.PostEffects;
using Rhino.Runtime;
using Rhino.UI;
using PlugInMembers = (
    string? LocalPlugInName,
    Rhino.PlugIns.PlugInLoadTime LoadTime,
    System.Func<(Rhino.PlugIns.LoadReturnCode Code, string Message)> OnLoad,
    System.Action CreateCommands,
    System.Action OnShutdown,
    System.Action ResetMessageBoxes,
    object? GetPlugInObject,
    bool AddToHelpMenu,
    System.Func<bool> DisplayHelp,
    System.Action<System.Collections.Generic.List<Rhino.UI.OptionsDialogPage>> OptionsDialogPages,
    System.Action<Rhino.RhinoDoc, System.Collections.Generic.List<Rhino.UI.OptionsDialogPage>> DocumentPropertiesDialogPages,
    System.Action<Rhino.UI.ObjectPropertiesPageCollection> ObjectPropertiesPages,
    System.Func<Rhino.FileIO.FileWriteOptions, bool> ShouldCallWriteDocument,
    System.Action<Rhino.RhinoDoc, Rhino.FileIO.BinaryArchiveWriter, Rhino.FileIO.FileWriteOptions> WriteDocument,
    System.Action<Rhino.RhinoDoc, Rhino.FileIO.BinaryArchiveReader, Rhino.FileIO.FileReadOptions> ReadDocument);
using RenderMembers = (
    System.Func<Rhino.RhinoDoc, Rhino.UI.OptionsDialogPage?> RenderOptionsDialogPage,
    System.Func<Rhino.RhinoDoc, Rhino.Commands.RunMode, bool, Rhino.Commands.Result> Render,
    System.Func<Rhino.RhinoDoc, Rhino.Commands.RunMode, bool, Rhino.Display.RhinoView, System.Drawing.Rectangle, bool, Rhino.Commands.Result> RenderWindow,
    System.Func<Rhino.PlugIns.RenderPlugIn.RenderFeature, bool> SupportsFeature,
    System.Action<bool> OnSetCurrent,
    System.Func<System.Collections.Generic.List<Rhino.FileIO.FileType>, System.Collections.Generic.List<Rhino.FileIO.FileType>> SupportedOutputTypes,
    System.Func<System.Collections.Generic.IEnumerable<Rhino.Render.RenderContentSerializer>> RenderContentSerializers,
    System.Guid[] SupportedChannels,
    System.Guid? InitialChannelToDisplay,
    System.Func<System.Guid, string> CustomChannelName,
    bool SupportsEditProperties,
    System.Func<System.Collections.Generic.List<Rhino.Render.NamedValue>, bool> ShowDecalProperties,
    System.Action<System.Collections.Generic.List<Rhino.Render.NamedValue>> InitializeDecalProperties,
    bool EnableAssignMaterialButton,
    System.Func<Rhino.RhinoDoc, Rhino.DocObjects.Material, (bool Pressed, Rhino.DocObjects.Material Material)> OnAssignMaterial,
    bool EnableEditMaterialButton,
    System.Func<Rhino.RhinoDoc, Rhino.DocObjects.Material, (bool Pressed, Rhino.DocObjects.Material Material)> OnEditMaterial,
    bool EnableCreateMaterialButton,
    System.Func<Rhino.RhinoDoc, Rhino.DocObjects.Material, (bool Pressed, Rhino.DocObjects.Material Material)> OnCreateMaterial,
    System.Func<Rhino.Render.RenderContent, bool> AllowChooseContent,
    System.Action<Rhino.Render.RenderPanels> RegisterRenderPanels,
    System.Action<Rhino.Render.RenderTabs> RegisterRenderTabs,
    System.Action<System.Collections.Generic.List<Rhino.UI.Controls.ICollapsibleSection>> RenderSettingsCustomSections,
    System.Action<System.Collections.Generic.List<Rhino.UI.Controls.ICollapsibleSection>> SunCustomSections,
    System.Action<Rhino.PlugIns.CustomRenderSaveFileTypes> RegisterCustomRenderSaveFileTypes,
    System.Func<System.Collections.Generic.List<System.Guid>, System.Collections.Generic.List<System.Guid>> UiContentTypes,
    Rhino.PlugIns.RenderPlugIn.PreviewRenderTypes? PreviewRenderType,
    System.Action<Rhino.Render.CreatePreviewEventArgs> CreatePreview,
    System.Action<Rhino.Render.CreateTexture2dPreviewEventArgs> CreateTexture2dPreview);

namespace Rasm.Rhino.PlugIns;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PlugInBody {

    // --- [STATE]

    private readonly PlugIn _host;
    private readonly Assembly _assembly;
    private readonly PlugInDefinition _definition;
    private readonly ViewCatalog _catalog;
    private readonly Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> _license;
    private readonly Func<Command, bool> _register;

    public PlugInBody(PlugIn host, Type defined, PlugInDefinition definition, Seq<View> kindViews, Func<Command, bool> register, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> license) {
        (_host, _assembly, _definition, _register, _license) = (host, defined.Assembly, definition, register, license);
        _catalog = new ViewCatalog(definition, definition.Views.Concat(in kindViews));
        Session.RunSafe(Session.Bind(host, defined), CancellationToken.None).ThrowIfFail();
    }

    // --- [MEMBERS]

    public PlugInMembers Members =>
        (_definition.LocalName.Map(static english => LocalText.Of(english).Local).ValueUnsafe(), LoadTime, Load, () => Commands(), static () => Session.Run(Session.Close), static () => Session.Run(HostDialogs.ResetMessageBoxes(ViewCatalog.Current)),
            _definition.Published.ValueUnsafe(), _definition.Help.IsSome, DisplayHelp,
            static pages => Session.Run(ViewRegistration.Pages(PageDialog.Options, None, pages)),
            static (doc, pages) => Session.Run(ViewRegistration.Pages(PageDialog.DocumentProperties, Some(doc), pages)),
            static collection => Session.Run(ViewRegistration.ObjectPropertiesPages(collection)),
            options => Session.Run(
                from saved in IO.lift(() => Optional(options.RhinoDoc).Filter(_ => !options.WriteGeometryOnly && options.WriteUserData && !options.WriteSelectedObjectsOnly))
                from filled in saved.Traverse(doc => Products.Each(_definition.Frames.Map(frame => frame.Filled(doc, options)))).As()
                select filled.Exists(static held => held.Exists(identity)),
                failed: false),
            (doc, archive, options) => Session.Operation($"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Write)}", _definition.Frames.TraverseM(frame => frame.Write(doc, archive, options)).As().Map(unit), unit),
            (doc, archive, options) => Session.Operation(
                $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Read)}",
                IO.lift(() => options.OpenMode || options.NewMode).Bind(opened => when(opened, _definition.Frames.TraverseM(frame => frame.Read(doc, archive)).As().Map(unit)).As()),
                unit));

    private PlugInLoadTime LoadTime =>
        _definition.LoadTime.IfNone(() =>
            _definition.Modes.IsSome || !_definition.Themes.IsEmpty ? PlugInLoadTime.AtStartup
            : _catalog.Rows.Exists(static view => view is View.Panel) ? PlugInLoadTime.WhenNeededOrTabbedDockBar
            : _catalog.Rows.Exists(static view => view is View.Page) ? PlugInLoadTime.WhenNeededOrOptionsDialog
            : PlugInLoadTime.WhenNeeded);

    // --- [LIFECYCLE]

    private (LoadReturnCode Code, string Message) Load() =>
        Session.RunSafe(
                Session.Activities.Span($"{nameof(PlugIn)}.{nameof(Load)}", Loading.Scoped().Map(static _ => (LoadReturnCode.Success, ""))
                    .Catch(static error => IO.lift(() => Session.Failed(error)) >> Session.Close
                        >> IO.pure(error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages())))
                    .As()),
                CancellationToken.None)
            .IfFail(static error => (LoadReturnCode.ErrorShowDialog, error.Messages()));

    private IO<Unit> Loading =>
        from composed in IO.lift(static () => Session.Logger)
        from licensed in _definition.License.TraverseM(held => Licensing.Request(held, _license)).As()
        from dependencies in PlugInRegistry.LoadPlugIns(_definition.Dependencies)
        from views in ViewCatalog.Load(_catalog)
        from rewrites in Documents.Saving
            .Choose(static save => Conversions.Present(!save.Automatic && !save.Selected
                && (save.Destination is SaveDestination.Document
                    || (!OperatingSystem.IsMacOSVersionAtLeast(27) && save.Destination is SaveDestination.Reported reported
                        && string.Equals(Path.GetExtension(reported.Path), ".3dm", StringComparison.OrdinalIgnoreCase)
                        && string.Equals(reported.Path, save.Document.Path, StringComparison.OrdinalIgnoreCase))), save.Document))
            .Attach(ArchivableDictionaries.Rewrite)
        from following in EffectList.Following
        from endpoints in IO.lift(() => _definition.Endpoints.Iter(static endpoint => HostUtils.RegisterComputeEndpoint(endpoint.Path, endpoint.Type)))
        from modes in _definition.Modes.Traverse(DisplayModes.Declared).As()
        from themes in when(!_definition.Themes.IsEmpty, RhinoTheme.Following(_definition.Themes)).As()
        from rendering in Rendering
        from objects in CustomObjectRegistration
        from loaded in _definition.Load.TraverseM(identity).As()
        select unit;

    private IO<Unit> Rendering =>
        IO.lift(() => new ScannedAssembly(_assembly)).Bind(scanned => Products.Each(Seq(
            IO.lift(() => RenderContent.RegisterContent(scanned, _host.Id)).Map(unit),
            IO.lift(() => PostEffect.RegisterPostEffect(scanned, _host.Id)).Map(unit),
            IO.lift(() => RenderMeshProvider.RegisterProviders(scanned, _host)),
            IO.lift(() => RealtimeDisplayMode.RegisterDisplayModes(scanned, _host.Id)).Map(unit),
            IO.lift(() => LightManagerSupport.RegisterProviders(scanned, _host.Id))))).Map(unit);

    private static readonly Seq<Type> s_customObjectBases = [typeof(CustomCurveObject), typeof(CustomMeshObject), typeof(CustomBrepObject), typeof(CustomPointObject)];

    private IO<Unit> CustomObjectRegistration =>
        Products.Each(PlugInRegistry.Types(_assembly)
                .Filter(static type => type is { IsAbstract: false, ContainsGenericParameters: false } && s_customObjectBases.Exists(type.IsSubclassOf))
                .Map(static type => use(IO.lift(() => Conversions.Required(Activator.CreateInstance(type) as RhinoObject, subject: type))).Bracket()))
            .Map(unit);

    private Unit Commands() =>
        Session.Run(Products.Each(_definition.Commands.Map((row, index) =>
            from command in IO.lift(row.Realized)
            from registered in IO.lift(Fault.Unless(_register(command), RhinoReason.Declined, row.EnglishName, index))
            from configured in IO.lift(() => row.Configure(command))
            select configured)));

    private bool DisplayHelp() => Session.Run(_definition.Help.Map(static topic => topic.Show.Map(value: true)).IfNone(IO.pure(value: false)), failed: false);
}

internal sealed class ScannedAssembly(Assembly assembly) : Assembly {
    public override string? FullName => assembly.FullName;

    public override Type[] GetExportedTypes() => [.. PlugInRegistry.Types(assembly)];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FileFormat {

    // --- [MEMBERS]

    public static (Func<TOptions, FileTypeList> AddFileTypes, Func<string, int, RhinoDoc, TOptions, TResult> File, Action<string, string> DisplayOptionsDialog) Members<TOptions, TResult>(
        IterableNE<FileFormat<TOptions>> formats, TResult done, TResult cancelled, TResult failed) where TOptions : class =>
        (_ => AddFileTypes(formats), (path, index, doc, options) => Run(formats, index, path, doc, options, done, cancelled, failed), (description, extension) => DisplayOptionsDialog(formats, description, extension));

    public static Seq<View> Dialogs<TOptions>(IterableNE<FileFormat<TOptions>> formats) where TOptions : class =>
        toSeq(formats).Choose(static format => format.Options.Map<View>(static dialog => dialog));

    // --- [FILES]

    private static FileTypeList AddFileTypes<TOptions>(IterableNE<FileFormat<TOptions>> formats) where TOptions : class =>
        Session.Run(
            from list in IO.lift(static () => new FileTypeList())
            from added in Products.Each(toSeq(formats).Map((format, index) => IO.lift(() => Fault.Unless(
                list.AddFileType(LocalText.Of(format.Description).Local, format.Extensions.Map(static extension => (string)extension), format.Options.IsSome) >= 0,
                RhinoReason.Declined,
                format.Description,
                index))))
            select list,
            new FileTypeList());

    private static T Run<TOptions, T>(IterableNE<FileFormat<TOptions>> formats, int index, string path, RhinoDoc doc, TOptions options, T done, T cancelled, T failed) where TOptions : class =>
        Session.Operation(
            $"{nameof(FileFormat)}.{nameof(Run)}",
            (from format in IO.lift(() => Conversions.Required(toSeq(formats).At(index), index))
             from ran in format.Run(path, doc, options)
             select done)
                | @catch(static error => error.Is(Errors.Cancelled), _ => IO.pure(cancelled)),
            failed);

    private static Unit DisplayOptionsDialog<TOptions>(IterableNE<FileFormat<TOptions>> formats, string description, string extension) where TOptions : class =>
        Session.Run(
            (from dialog in IO.lift(() => FileExtension.Validated($"{FileExtension.Mark}{extension}").Bind(wanted => toSeq(formats)
                 .Find(format =>
                     string.Equals(LocalText.Of(format.Description).Local, description, StringComparison.Ordinal)
                     && format.Extensions.Any(candidate => candidate == wanted))
                 .Bind(static format => format.Options)
                 .ToFin(Fault.Of(RhinoReason.Missing, (description, extension)))))
             from shown in Documents.With(new DocumentSource.Active(), document => Showing.ShowSemiModal(dialog, document))
             select unit)
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(unit)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {

    // --- [PLUG_INS]

    public static PlugInMembers PlugIn<TDefinition>(PlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<PlugInDefinition> =>
        new PlugInBody(host, typeof(TDefinition), TDefinition.Definition, [], registerCommand, getLicense).Members;

    public static (PlugInMembers PlugIn, (Func<FileReadOptions, FileTypeList> AddFileTypes, Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile, Action<string, string> DisplayOptionsDialog) Formats) Import<TDefinition>(
        FileImportPlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<FileDefinition<FileReadOptions>> =>
        (new PlugInBody(host, typeof(TDefinition), TDefinition.Definition.PlugIn, FileFormat.Dialogs(TDefinition.Definition.Formats), registerCommand, getLicense).Members,
            FileFormat.Members(TDefinition.Definition.Formats, done: true, cancelled: false, failed: false));

    public static (PlugInMembers PlugIn, (Func<FileWriteOptions, FileTypeList> AddFileTypes, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile, Action<string, string> DisplayOptionsDialog) Formats, bool ShouldDisplayOptionsDialog) Export<TDefinition>(
        FileExportPlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> =>
        (new PlugInBody(host, typeof(TDefinition), TDefinition.Definition.PlugIn, FileFormat.Dialogs(TDefinition.Definition.Formats), registerCommand, getLicense).Members,
            FileFormat.Members(TDefinition.Definition.Formats, WriteFileResult.Success, WriteFileResult.Cancel, WriteFileResult.Failure),
            TDefinition.Definition.Formats.Exists(static format => format.Options.IsSome));

    // --- [RENDERERS]

    public static (PlugInMembers PlugIn, RenderMembers Render) Render<TDefinition>(
        RenderPlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<RendererDefinition> =>
        (new PlugInBody(host, typeof(TDefinition), TDefinition.Definition.PlugIn,
                [.. TDefinition.Definition.Tabs, .. TDefinition.Definition.Panes, .. TDefinition.Definition.SettingsSections, .. TDefinition.Definition.SunSections], registerCommand, getLicense).Members,
            Rendered(host, TDefinition.Definition));

    private static RenderMembers Rendered(RenderPlugIn host, RendererDefinition definition) =>
        (doc => Session.Run(definition.RenderPage.Map(row => ViewRegistration.Tree(row, Some(doc))).IfNone(IO.pure(Option<OptionsDialogPage>.None)), Option<OptionsDialogPage>.None).ValueUnsafe(),
            (doc, mode, fastPreview) => Session.Run(Batches.Render(doc, mode, definition.Engine, new RenderStart.Full(fastPreview)), Result.Failure),
            (doc, mode, fastPreview, view, rect, inWindow) => Session.Run(Batches.Render(doc, mode, definition.Engine, new RenderStart.Region(fastPreview, view, rect, inWindow)), Result.Failure),
            definition.Features.Contains,
            current => Session.Run(definition.Engine.Current.Traverse(set => set(current)).As()),
            inherited => [.. definition.Engine.OutputTypes(toSeq(inherited))],
            () => definition.Engine.Serializers.Map(static row => (RenderContentSerializer)new DefinedContentSerializer(row)),
            [.. definition.Engine.SupportedChannels],
            definition.Engine.InitialChannel.Map<Guid?>(static channel => channel.Id).ValueUnsafe(),
            id => Conversions.Unset(definition.Engine.RenderChannels.Choose(static channel => Optional(channel as RenderChannel.Custom)).Find(channel => channel.Id == id).Map(static channel => LocalText.Of(channel.Name).Local)),
            definition.Engine.EditDecal.IsSome,
            properties => Session.Run(
                definition.Engine.EditDecal.Map(edit => edit(toSeq(properties)).Map(edited => {
                    properties.Clear();
                    properties.AddRange(edited);
                    return true;
                })).IfNone(IO.pure(value: false)),
                failed: false),
            properties => properties.AddRange(definition.Engine.DecalDefaults),
            definition.Engine.AssignMaterial.IsSome,
            (doc, material) => RenderEngine.Pressed(definition.Engine.AssignMaterial, doc, material),
            definition.Engine.EditMaterial.IsSome,
            (doc, material) => RenderEngine.Pressed(definition.Engine.EditMaterial, doc, material),
            definition.Engine.CreateMaterial.IsSome,
            (doc, material) => RenderEngine.Pressed(definition.Engine.CreateMaterial, doc, material),
            definition.Engine.Choosable,
            static panels => Session.Run(ViewRegistration.RegisterRenderPanels(panels)),
            static tabs => Session.Run(ViewRegistration.RegisterRenderTabs(tabs)),
            sections => Session.Run(ViewRegistration.CustomSections(definition.SettingsSections, sections)),
            sections => Session.Run(ViewRegistration.CustomSections(definition.SunSections, sections)),
            types => Session.Run(IO.lift(() => definition.SaveTypes.Iter(type => types.RegisterFileType(
                Seq(type.Extension),
                LocalText.Of(type.Description).Local,
                (fileName, includeAlpha, window) => Session.Run(type.Write(window, fileName, includeAlpha).Map(value: true), failed: false))))),
            inherited => [.. inherited, .. Session.Run(Products.Acquired(Products.Many(RenderContentType.GetAllAvailableTypes)).Map(types => types.Filter(type => type.PlugInId == host.Id).Map(static type => type.Id).Strict()), Seq<Guid>())],
            definition.Preview.Map<RenderPlugIn.PreviewRenderTypes?>(static row => row.Type).ValueUnsafe(),
            args => Session.Run(definition.Preview.Traverse(row => row.Content(args).Bind(image => IO.lift(() => image.Iter(bitmap => args.PreviewImage = bitmap)))).As()),
            args => Session.Run(definition.Preview.Traverse(row => row.Texture(args).Bind(image => IO.lift(() => image.Iter(bitmap => args.PreviewImage = bitmap)))).As()));
}
