using System.Collections.Generic;
using System.Drawing;
using System.Reflection;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.Telemetry;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.PostEffects;
using Rhino.Runtime;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.PlugIns;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PlugInBody {

    // --- [STATE]

    private readonly PlugIn _host;
    private readonly Assembly _assembly;
    private readonly PlugInDefinition _definition;
    private readonly ViewCatalog _catalog;
    private readonly Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> _license;
    private readonly Func<Command, bool> _register;

    internal PlugInBody(PlugIn host, Type defined, PlugInDefinition definition, Seq<View> kindViews, Func<Command, bool> register, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> license) {
        (_host, _assembly, _definition, _register, _license) = (host, defined.Assembly, definition, register, license);
        _catalog = new ViewCatalog(definition, definition.Views.Concat(in kindViews));
        Session.RunSafe(Session.Bind(host, defined), CancellationToken.None).ThrowIfFail();
    }

    // --- [MEMBERS]

    public string? LocalPlugInName => _definition.LocalName.Map(static english => LocalText.Of(english).Local).ValueUnsafe();

    public object? GetPlugInObject() => _definition.Published.ValueUnsafe();

    public bool AddToHelpMenu => _definition.Help.IsSome;

    public static void OnShutdown() => Session.Run(Session.Close);

    public static void ResetMessageBoxes() => Session.Run(HostDialogs.ResetMessageBoxes(ViewCatalog.Current));

    public static void OptionsDialogPages(ICollection<OptionsDialogPage> pages) => Session.Run(ViewRegistration.Pages(PageDialog.Options, None, pages));

    public static void DocumentPropertiesDialogPages(RhinoDoc doc, ICollection<OptionsDialogPage> pages) => Session.Run(ViewRegistration.Pages(PageDialog.DocumentProperties, Some(doc), pages));

    public static void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => Session.Run(ViewRegistration.ObjectPropertiesPages(collection));

    public bool ShouldCallWriteDocument(FileWriteOptions options)
        => Session.Run(
            from saved in IO.lift(() => Optional(options.RhinoDoc).Filter(_ => !options.WriteGeometryOnly && options.WriteUserData && !options.WriteSelectedObjectsOnly))
            from filled in saved.Traverse(doc => _definition.Frames.Fold(IO.pure(value: false), (held, frame) => iff(held, IO.pure(value: true), frame.Filled(doc, options)).As())).As()
            select filled.Exists(identity),
            failed: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => Session.Operation($"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Write)}", _definition.Frames.TraverseM(frame => frame.Write(doc, archive, options)).As().Map(unit), unit);

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => Session.Operation(
            $"{nameof(DocumentFrame)}.{nameof(DocumentFrame.Read)}",
            IO.lift(() => options.OpenMode || options.NewMode).Bind(opened => when(opened, _definition.Frames.TraverseM(frame => frame.Read(doc, archive)).As().Map(unit)).As()),
            unit);

    public PlugInLoadTime LoadTime
        => _definition.LoadTime.IfNone(() =>
            _definition.Modes.IsSome || !_definition.Themes.IsEmpty ? PlugInLoadTime.AtStartup
            : _catalog.Rows.Exists(static view => view is View.Panel) ? PlugInLoadTime.WhenNeededOrTabbedDockBar
            : _catalog.Rows.Exists(static view => view is View.Page) ? PlugInLoadTime.WhenNeededOrOptionsDialog
            : PlugInLoadTime.WhenNeeded);

    // --- [LIFECYCLE]

    public (LoadReturnCode Code, string Message) OnLoad()
        => Session.RunSafe(
                Session.Activities.Span($"{nameof(PlugIn)}.{nameof(OnLoad)}", Loading.Scoped().Map(static _ => (LoadReturnCode.Success, ""))
                    .Catch(static error => IO.lift(() => Session.Failed(error)) >> Session.Close
                        >> IO.pure(error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages())))
                    .As()),
                CancellationToken.None)
            .IfFail(static error => (LoadReturnCode.ErrorShowDialog, error.Messages()));

    private IO<Unit> Loading
        => from composed in IO.lift(static () => Session.Logger)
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
           from scanned in IO.lift(() => new ScannedAssembly(_assembly))
           from rendering in Rendering(scanned)
           from objects in CustomObjects(scanned)
           from loaded in _definition.Load.TraverseM(identity).As()
           select unit;

    private IO<Unit> Rendering(ScannedAssembly scanned)
        => Products.Each(Seq(
            IO.lift(() => RenderContent.RegisterContent(scanned, _host.Id)).Map(unit),
            IO.lift(() => PostEffect.RegisterPostEffect(scanned, _host.Id)).Map(unit),
            IO.lift(() => RenderMeshProvider.RegisterProviders(scanned, _host)),
            IO.lift(() => RealtimeDisplayMode.RegisterDisplayModes(scanned, _host.Id)).Map(unit),
            IO.lift(() => LightManagerSupport.RegisterProviders(scanned, _host.Id)))).Map(unit);

    private static readonly Seq<Type> s_customObjectBases = [typeof(CustomCurveObject), typeof(CustomMeshObject), typeof(CustomBrepObject), typeof(CustomPointObject)];

    private static IO<Unit> CustomObjects(ScannedAssembly scanned)
        => Products.Each(toSeq(scanned.GetExportedTypes())
                .Filter(static type => type is { IsAbstract: false, ContainsGenericParameters: false } && s_customObjectBases.Exists(type.IsSubclassOf))
                .Map(static type => use(IO.lift(() => Conversions.Required(Activator.CreateInstance(type) as RhinoObject, subject: type))).Bracket()))
            .Map(unit);

    public void CreateCommands()
        => Session.Run(Products.Each(_definition.Commands.Map((row, index) =>
            from command in IO.lift(row.Realized)
            from registered in IO.lift(Fault.Unless(_register(command), RhinoReason.Declined, row.EnglishName, index))
            from configured in IO.lift(() => row.Configure(command))
            select configured)));

    public bool DisplayHelp() => Session.Run(_definition.Help.Map(static topic => topic.Show.Map(value: true)).IfNone(IO.pure(value: false)), failed: false);
}

public sealed class RenderBody {

    // --- [STATE]

    private readonly RenderPlugIn _host;
    private readonly RendererDefinition _definition;
    private readonly Guid[] _channels;

    internal RenderBody(RenderPlugIn host, RendererDefinition definition)
        => (_host, _definition, _channels) = (host, definition, [.. definition.Engine.SupportedChannels]);

    // --- [RENDERING]

    public OptionsDialogPage? RenderOptionsDialogPage(RhinoDoc doc)
        => Session.Run(_definition.RenderPage.Map(row => RowScope.Open(Some(doc), new CommitMode.Immediate()).Bind(scope => ViewRegistration.Tree(row, scope))).IfNone(IO.pure(Option<OptionsDialogPage>.None)), Option<OptionsDialogPage>.None).ValueUnsafe();

    public Result Render(RhinoDoc doc, RunMode mode, bool fastPreview)
        => Session.Run(Batches.Render(doc, mode, _definition.Engine, new RenderStart.Full(fastPreview)), Result.Failure);

    public Result RenderWindow(RhinoDoc doc, RunMode mode, bool fastPreview, RhinoView view, Rectangle rect, bool inWindow)
        => Session.Run(Batches.Render(doc, mode, _definition.Engine, new RenderStart.Region(fastPreview, view, rect, inWindow)), Result.Failure);

    public bool SupportsFeature(RenderPlugIn.RenderFeature feature) => _definition.Features.Contains(feature);

    public void OnSetCurrent(bool current) => Session.Run(_definition.Engine.Current.Traverse(set => set(current)).As());

    public Func<IEnumerable<FileType>, List<FileType>> SupportedOutputTypes
        => inherited => [.. _definition.Engine.OutputTypes(toSeq(inherited))];

    // --- [CONTENT]

    public IEnumerable<RenderContentSerializer> RenderContentSerializers()
        => _definition.Engine.Serializers.Map(static row => (RenderContentSerializer)new DefinedContentSerializer(row));

    public Guid[] SupportedChannels() => _channels;

    public Guid? InitialChannelToDisplay => _definition.Engine.InitialChannel.Map<Guid?>(static channel => channel.Id).ValueUnsafe();

    public string CustomChannelName(Guid id)
        => Conversions.Unset(_definition.Engine.RenderChannels.Choose(static channel => Optional(channel as RenderChannel.Custom))
            .Find(channel => channel.Id == id).Map(static channel => LocalText.Of(channel.Name).Local));

    public bool SupportsEditProperties => _definition.Engine.EditDecal.IsSome;

    public bool ShowDecalProperties(ICollection<NamedValue> properties)
        => Session.Run(
            _definition.Engine.EditDecal.Map(edit => edit(toSeq(properties)).Map(edited => {
                properties.Clear();
                edited.Iter(properties.Add);
                return true;
            })).IfNone(IO.pure(value: false)),
            failed: false);

    public void InitializeDecalProperties(ICollection<NamedValue> properties) => _definition.Engine.DecalDefaults.Iter(properties.Add);

    public bool EnableAssignMaterialButton => _definition.Engine.AssignMaterial.IsSome;

    public (bool Pressed, Material Material) OnAssignMaterial(RhinoDoc doc, Material material) => RenderEngine.Pressed(_definition.Engine.AssignMaterial, doc, material);

    public bool EnableEditMaterialButton => _definition.Engine.EditMaterial.IsSome;

    public (bool Pressed, Material Material) OnEditMaterial(RhinoDoc doc, Material material) => RenderEngine.Pressed(_definition.Engine.EditMaterial, doc, material);

    public bool EnableCreateMaterialButton => _definition.Engine.CreateMaterial.IsSome;

    public (bool Pressed, Material Material) OnCreateMaterial(RhinoDoc doc, Material material) => RenderEngine.Pressed(_definition.Engine.CreateMaterial, doc, material);

    public bool AllowChooseContent(RenderContent content) => _definition.Engine.Choosable(content);

    // --- [REGISTRATION]

    public static void RegisterRenderPanels(RenderPanels panels) => Session.Run(ViewRegistration.RegisterRenderPanels(panels));

    public static void RegisterRenderTabs(RenderTabs tabs) => Session.Run(ViewRegistration.RegisterRenderTabs(tabs));

    public void RenderSettingsCustomSections(ICollection<ICollapsibleSection> sections) => Session.Run(ViewRegistration.CustomSections(_definition.SettingsSections, sections));

    public void SunCustomSections(ICollection<ICollapsibleSection> sections) => Session.Run(ViewRegistration.CustomSections(_definition.SunSections, sections));

    public void RegisterCustomRenderSaveFileTypes(CustomRenderSaveFileTypes types)
        => Session.Run(IO.lift(() => _definition.SaveTypes.Iter(type => types.RegisterFileType(
            Seq(type.Extension),
            LocalText.Of(type.Description).Local,
            (fileName, includeAlpha, window) => Session.Run(type.Write(window, fileName, includeAlpha).Map(value: true), failed: false)))));

    public Func<IEnumerable<Guid>, List<Guid>> UiContentTypes
        => inherited => [.. inherited, .. Session.Run(Products.Acquired(Products.Many(RenderContentType.GetAllAvailableTypes))
            .Map(types => types.Filter(type => type.PlugInId == _host.Id).Map(static type => type.Id).Strict()), Seq<Guid>())];

    // --- [PREVIEWS]

    public RenderPlugIn.PreviewRenderTypes? PreviewRenderType => _definition.Preview.Map<RenderPlugIn.PreviewRenderTypes?>(static row => row.Type).ValueUnsafe();

    public void CreatePreview(CreatePreviewEventArgs args)
        => Session.Run(_definition.Preview.Traverse(row => row.Content(args).Bind(image => IO.lift(() => image.Iter(bitmap => args.PreviewImage = bitmap)))).As());

    public void CreateTexture2dPreview(CreateTexture2dPreviewEventArgs args)
        => Session.Run(_definition.Preview.Traverse(row => row.Texture(args).Bind(image => IO.lift(() => image.Iter(bitmap => args.PreviewImage = bitmap)))).As());
}

internal sealed class ScannedAssembly(Assembly assembly) : Assembly {
    private readonly Type[] _types = [.. PlugInRegistry.Types(assembly)];

    public override string? FullName => assembly.FullName;

    public override Type[] GetExportedTypes() => _types;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FileFormat {

    // --- [MEMBERS]

    public static (Func<TOptions, FileTypeList> AddFileTypes, Func<string, int, RhinoDoc, TOptions, TResult> File, Action<string, string> DisplayOptionsDialog) Members<TOptions, TResult>(
        IterableNE<FileFormat<TOptions>> formats, TResult done, TResult cancelled, TResult failed) where TOptions : class
        => (_ => AddFileTypes(formats), (path, index, doc, options) => Run(formats, index, path, doc, options, done, cancelled, failed), (description, extension) => DisplayOptionsDialog(formats, description, extension));

    public static Seq<View> Dialogs<TOptions>(IterableNE<FileFormat<TOptions>> formats) where TOptions : class
        => toSeq(formats).Choose(static format => format.Options.Map<View>(static dialog => dialog));

    // --- [FILES]

    private static FileTypeList AddFileTypes<TOptions>(IterableNE<FileFormat<TOptions>> formats) where TOptions : class
        => Session.Run(
            from list in IO.lift(static () => new FileTypeList())
            from added in Products.Each(toSeq(formats).Map((format, index) => IO.lift(() => Fault.Unless(
                list.AddFileType(LocalText.Of(format.Description).Local, format.Extensions.Map(static extension => (string)extension), format.Options.IsSome) >= 0,
                RhinoReason.Declined,
                format.Description,
                index))))
            select list,
            new FileTypeList());

    private static T Run<TOptions, T>(IterableNE<FileFormat<TOptions>> formats, int index, string path, RhinoDoc doc, TOptions options, T done, T cancelled, T failed) where TOptions : class
        => Session.Operation(
            $"{nameof(FileFormat)}.{nameof(Run)}",
            (from format in IO.lift(() => Conversions.Required(toSeq(formats).At(index), index))
             from ran in format.Run(path, doc, options)
             select done)
                | @catch(static error => error.Is(Errors.Cancelled), _ => IO.pure(cancelled)),
            failed);

    private static Unit DisplayOptionsDialog<TOptions>(IterableNE<FileFormat<TOptions>> formats, string description, string extension) where TOptions : class
        => Session.Run(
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

    public static PlugInBody PlugIn<TDefinition>(PlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition), TDefinition.Definition, [], registerCommand, getLicense);

    public static (PlugInBody PlugIn, (Func<FileReadOptions, FileTypeList> AddFileTypes, Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile, Action<string, string> DisplayOptionsDialog) Formats) Import<TDefinition>(
        FileImportPlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
        FileDefinition<FileReadOptions> definition = TDefinition.Definition;
        return (new(host, typeof(TDefinition), definition.PlugIn, FileFormat.Dialogs(definition.Formats), registerCommand, getLicense),
            FileFormat.Members(definition.Formats, done: true, cancelled: false, failed: false));
    }

    public static (PlugInBody PlugIn, (Func<FileWriteOptions, FileTypeList> AddFileTypes, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile, Action<string, string> DisplayOptionsDialog) Formats, bool ShouldDisplayOptionsDialog) Export<TDefinition>(
        FileExportPlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
        FileDefinition<FileWriteOptions> definition = TDefinition.Definition;
        return (new(host, typeof(TDefinition), definition.PlugIn, FileFormat.Dialogs(definition.Formats), registerCommand, getLicense),
            FileFormat.Members(definition.Formats, WriteFileResult.Success, WriteFileResult.Cancel, WriteFileResult.Failure),
            definition.Formats.Exists(static format => format.Options.IsSome));
    }

    // --- [RENDERERS]

    public static (PlugInBody PlugIn, RenderBody Render) Render<TDefinition>(
        RenderPlugIn host, Func<Command, bool> registerCommand, Func<LicenseCapabilities, string?, ValidateProductKeyDelegate, OnLeaseChangedDelegate, bool> getLicense) where TDefinition : IDefined<RendererDefinition> {
        RendererDefinition definition = TDefinition.Definition;
        return (new(host, typeof(TDefinition), definition.PlugIn,
                [.. definition.Tabs, .. definition.Panes, .. definition.SettingsSections, .. definition.SunSections], registerCommand, getLicense),
            new(host, definition));
    }
}
