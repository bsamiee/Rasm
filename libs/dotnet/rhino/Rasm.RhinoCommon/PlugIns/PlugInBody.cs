using System.Collections.Generic;
using System.ComponentModel;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PlugInBody {
    private readonly Ref<Option<Func<Fin<Unit>>>> _stop = Ref(Option<Func<Fin<Unit>>>.None);
    private readonly PlugInDefinition _definition;
    private readonly Seq<Registration> _registered;

    internal HostSession Owner { get; }

    public PlugInBody(PlugIn host, Assembly assembly, PlugInDefinition definition, Seq<Registration> registered) {
        (_definition, _registered) = (definition, registered);
        Owner = SessionLogger.Open(host, assembly, definition.Logger(host, assembly), owner =>
            _stop.Exchange(_ => Some<Func<Fin<Unit>>>(() => SessionLogger.Told(owner, "Closing").Return(owner.Shutdown()))).Map(unit)
            >> RhinoProcess.Ending.Subscribe(_ => ignore(Stop()))).ThrowIfFail();
    }

    // --- [KINDS]

    public static PlugInBody Of<TDefinition>(PlugIn host, Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, registered);

    public static (PlugInBody PlugIn, Func<FileReadOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile) Import<TDefinition>(FileImportPlugIn host, Seq<Registration> registered)
        where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
        FileTypes<FileReadOptions> types = FileTypes<FileReadOptions>.Bind<TDefinition>(host, registered);
        return (types.PlugIn, types.AddFileTypes, types.DisplayOptionsDialog,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, name => host.MakeReferenceTableName(doc, name)) is WriteFileResult.Success);
    }

    public static (PlugInBody PlugIn, Func<FileWriteOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        bool ShouldDisplayOptionsDialog, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile) Export<TDefinition>(
        FileExportPlugIn host, Seq<Registration> registered) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
        FileTypes<FileWriteOptions> types = FileTypes<FileWriteOptions>.Bind<TDefinition>(host, registered);
        return (types.PlugIn, types.AddFileTypes, types.DisplayOptionsDialog, types.HasDialogs,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, identity));
    }

    public static (PlugInBody PlugIn, UnitSystem DigitizerUnitSystem, double PointTolerance, Func<bool, bool> EnableDigitizer) Digitizer<TDefinition>(
        DigitizerPlugIn host, Seq<Registration> registered) where TDefinition : IDefined<DigitizerDefinition> {
        DigitizerDefinition definition = TDefinition.Definition;
        PlugInBody plugIn = new(host, typeof(TDefinition).Assembly, definition, registered);
        return (plugIn, definition.Units, definition.PointTolerance, definition.Enabling(host, plugIn.Owner));
    }

    // --- [DEFINITION]

    public string? LocalPlugInName => _definition.Presentation.Map(static presentation => presentation.Text).ValueUnsafe();

    public object? GetPlugInObject() => _definition.Published.ValueUnsafe();

    [Description("Rhino's options load a plug-in only where it states them and nothing beside. A panel in the window loads its plug-in either way, and nothing loads one for a page of object properties")]
    public PlugInLoadTime LoadTime
        => _definition.LoadTime.IfNone(() => _definition switch {
            var host when !host.Startup.IsEmpty || !host.Themes.IsEmpty || !host.Registered.IsEmpty
                || host.Views.Exists(static view => view is HostView.PropertiesPage) => PlugInLoadTime.AtStartup,
            { Views: var views } when views.Exists(static view => view is HostView.Page) => PlugInLoadTime.WhenNeededOrOptionsDialog,
            { Views: var views } when views.Exists(static view => view is HostView.Panel) => PlugInLoadTime.WhenNeededOrTabbedDockBar,
            _ => PlugInLoadTime.WhenNeeded,
        });

    public bool IsTextureSupported(RenderTexture texture) => _definition.IsTextureSupported.ForAll(supported => supported(texture));

    // --- [HELP]

    private Option<string> Topic => _definition.Help.Filter(static topic => !string.IsNullOrWhiteSpace(topic));

    public bool AddToHelpMenu => Topic.IsSome || _definition.HelpWindow.IsSome;

    public bool DisplayHelp(nint windowHandle)
        => Owner.Run(_definition.HelpWindow.Match(
            Some: show => show(windowHandle).Map(static _ => true),
            None: () => Topic.Traverse(static topic => Calls.Accepted(() => RhinoHelp.Show(topic)).OnMainThread).As().Map(static help => help.IsSome))).IfFail(alternative: false);

    // --- [PAGES]

    public void ResetMessageBoxes() => ignore(Owner.Run(ViewCatalog.ResetMessageBoxes));

    public void OptionsDialogPages(ICollection<OptionsDialogPage> pages) => ignore(Owner.Run(ViewCatalog.Pages(OptionsDialogPage.PageType.Options, None, pages)));

    public void DocumentPropertiesDialogPages(RhinoDoc doc, ICollection<OptionsDialogPage> pages) => ignore(Owner.Run(ViewCatalog.Pages(OptionsDialogPage.PageType.DocumentProperties, Some(doc), pages)));

    public void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => ignore(Owner.Run(ViewCatalog.ObjectPages(collection)));

    // --- [DOCUMENTS]

    public bool ShouldCallWriteDocument(FileWriteOptions options)
        => Owner.Run(options.RhinoDoc is { } doc
                ? IO.lift(Owner.Product).Bind(plugInId => DocumentData.ShouldWrite(doc, plugInId, options, _definition.Stored))
                : IO.pure(value: false),
            nameof(ShouldCallWriteDocument)).IfFail(alternative: false);

    public void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options)
        => ignore(Owner.Run(
            IO.lift(Owner.Product).Bind(plugInId => DocumentData.Write(doc, plugInId, archive, options, _definition.Stored)),
            nameof(WriteDocument)));

    public void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options)
        => ignore(Owner.Run(
            IO.lift(Owner.Product).Bind(plugInId => DocumentData.Read(doc, plugInId, archive, options, _definition.Stored)),
            nameof(ReadDocument)));

    // --- [LIFECYCLE]

    public static void CreateCommands() { }

    public (LoadReturnCode Code, string Message) OnLoad()
        => Owner.Run(SessionLogger.Realized, nameof(SessionLogger.Realized)).Bind(_ => Owner.Run(
            from licensed in _definition.License.Traverse(Licensing.Request).As()
            from applied in _definition.Apply(_registered)
            select SessionLogger.Told(Owner, $"Loaded in Rhino {RhinoApp.Version}"),
            $"{nameof(PlugIn)}.{nameof(OnLoad)}", TraceEnvironment.Parent(Some(Owner.Activities.Name)).Map(static parent => new TraceLink(parent)))).Match(
            Succ: static _ => (LoadReturnCode.Success, ""),
            Fail: error => Stop().Match(
                Succ: _ => error.IsCancellation ? (LoadReturnCode.ErrorNoDialog, "") : (LoadReturnCode.ErrorShowDialog, error.Messages()),
                Fail: cleanup => (LoadReturnCode.ErrorShowDialog, (error + cleanup).Messages())));

    public void OnShutdown() => ignore(Stop());

    private Fin<Unit> Stop()
        => atomic(() => (Held: _stop.Value, Next: _stop.Swap(static _ => None)).Held)
            .Match(Some: static stop => stop(), None: static () => unit);
}
