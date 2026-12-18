using Rasm.Data.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ToolbarLocator {
    public sealed record Path(FilePath File) : ToolbarLocator;

    public sealed record Id(Guid File) : ToolbarLocator;

    public sealed record Name(string Text, bool IgnoringCase = true) : ToolbarLocator;

    public sealed record Own : ToolbarLocator;
}

public closed record PopUpTarget {
    public sealed record Toolbar(string Name) : PopUpTarget;

    public sealed record Container(string Name) : PopUpTarget;
}

public closed record MiddleMouseAction {
    public sealed record Menu : MiddleMouseAction;

    public sealed record Toolbar(string Name) : MiddleMouseAction;

    public sealed record Script(string Text) : MiddleMouseAction;
}

public closed record RuiFileEvent {
    public sealed record Opened(Guid File) : RuiFileEvent;

    public sealed record Closed(Guid File) : RuiFileEvent;

    public sealed record MacroAdded(Guid File, Guid Macro) : RuiFileEvent;

    public sealed record MacroDeleted(Guid File, Guid Macro) : RuiFileEvent;

    public sealed record MacroModified(Guid File, Guid Macro) : RuiFileEvent;

    public static EventFamily<RuiFileEvent> Events { get; } = new(nameof(RuiFileEvent), static _ => Option<uint>.None,
        EventRow.Of<RuiFileEvent, Opened>(rhino_event_kind.ui_file_open, static raised => Some(new Opened(raised.Id))),
        EventRow.Of<RuiFileEvent, Closed>(rhino_event_kind.ui_file_closed, static raised => Some(new Closed(raised.Id))),
        EventRow.Of<RuiFileEvent, MacroAdded>(rhino_event_kind.ui_file_macro_new, static raised => raised.Ids.Head.Map(macro => new MacroAdded(raised.Id, macro))),
        EventRow.Of<RuiFileEvent, MacroDeleted>(rhino_event_kind.ui_file_macro_delete, static raised => raised.Ids.Head.Map(macro => new MacroDeleted(raised.Id, macro))),
        EventRow.Of<RuiFileEvent, MacroModified>(rhino_event_kind.ui_file_macro_modified, static raised => raised.Ids.Head.Map(macro => new MacroModified(raised.Id, macro))));
}

public sealed record OpenToolbarFile(Guid Id, string Name, FilePath Path) {
    public IO<Seq<OpenContainer>> Containers
        => Host.Map(file => OpenToolbars.Groups(file).Map(group => new OpenContainer(
                group.Id, group.Name, Session.Product.ToOption().Filter(product => product == Id)
                    .Map(_ => ToolbarContainer.DockBarOf(group.Id)).Filter(Panels.DockBarIdInUse)) { File = Some(this) })
            .Strict()).OnMainThread;

    public IO<Seq<(Guid Id, string Name)>> Toolbars
        => Host.Map(static file => Conversions.Rows(toSeq(Range(0, file.ToolbarCount)).Map(file.GetToolbar))
            .Map(static toolbar => (toolbar.Id, toolbar.Name)).Strict()).OnMainThread;

    public IO<Option<string>> Icon(Guid imageId, bool darkMode) => Host.Map(file => Conversions.Present(file.GetSvg(imageId, darkMode))).OnMainThread;

    public IO<Unit> Save(Option<FilePath> copy = default) => Host.Bind(file => Calls.Accepted(() => copy.Match(Some: path => file.SaveAs(path.To()), None: file.Save))).OnMainThread;

    public IO<Unit> Close(bool prompt) => Host.Bind(file => Calls.Accepted(() => file.Close(prompt))).OnMainThread;

    internal static Fin<OpenToolbarFile> Of(ToolbarFile file) => FilePath.From(file.Path).Map(path => new OpenToolbarFile(file.Id, file.Name, path));

    internal IO<ToolbarFile> Host
        => IO.lift(() => Conversions.Required(OpenToolbars.Files.Find(file => file.Id == Id && FilePath.From(file.Path).ToOption() == Some(Path)),
            subject: (Id, Path)));
}

public sealed record OpenContainer(Guid Id, string Name, Option<Guid> DockBar) {
    internal Option<OpenToolbarFile> File { get; init; }

    private static readonly NamedCallback s_active = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.AtiveContainerItem");
    private static readonly NamedCallback s_activated = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.SetAtiveContainerItem");

    public Preference<bool> Visible => Preference.Of(Group.Map(static group => group.Visible).OnMainThread,
        shown => Group.Bind(group => when(IO.lift(() => group.Visible != shown), IO.lift(() => {
            group.Visible = shown;
            return Fault.Unless(group.Visible == shown, RhinoReason.Declined, (Id, shown));
        })).As()).OnMainThread);

    public Preference<Guid> Active
        => Preference.Of(
            Bar.Bind(bar => s_active.Call(
                args => args.Set("dockBarId", bar),
                static args => args.TryGetGuid("selectedId", out Guid selected) ? Some(selected) : None)),
            selected => Bar.Bind(bar => s_activated.Call(
                    args => {
                        args.Set("dockBarId", bar);
                        args.Set("selectedId", selected);
                    },
                    static args => args.TryGetBool("success", out bool success) ? Some(success) : None))
                .Bind(success => IO.lift(Fault.Unless(success, RhinoReason.Declined, (Id, selected)))));

    public IO<bool> Docked => Group.Map(static group => group.IsDocked).OnMainThread;

    private IO<Guid> Bar => IO.lift(() => DockBar.Filter(Panels.DockBarIdInUse).ToFin(Fault.Of(RhinoReason.Unavailable, Id))).OnMainThread;

    private IO<ToolbarGroup> Group
        => File.Match(
            Some: file => file.Host.Bind(opened => IO.lift(() => Conversions.Required(OpenToolbars.Groups(opened).Find(group => group.Id == Id), subject: Id))),
            None: () => IO.lift(() => OpenToolbars.Files.Bind(OpenToolbars.Groups).Filter(group => group.Id == Id).Strict() switch {
                [] => Fault.Of(RhinoReason.Missing, Id),
                [var group] => (Fin<ToolbarGroup>)group,
                _ => Fault.Of(RhinoReason.Repeated, Id),
            }));
}

public sealed record WindowLayout(string Name) {
    private static readonly NamedCallback s_names = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.WindowLayoutNames");
    private static readonly NamedCallback s_imported = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.ImportWindowLayout");
    private static readonly NamedCallback s_restored = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.RestoreWindowLayout");
    private static readonly NamedCallback s_deleted = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.DeleteWindowLayout");

    public static IO<Seq<WindowLayout>> Installed(bool defaults)
        => s_names.Call(
            args => args.Set("defaults", defaults),
            static args => args.TryGetStrings("names", out string[] names)
                ? Some(Conversions.Rows(names).Map(static name => new WindowLayout(name)).Strict())
                : None);

    public static IO<Unit> Import(RhinoDoc doc, FilePath file) => Answered(s_imported, doc, args => args.Set("filename", file.To()), file);

    public IO<Unit> Restore(RhinoDoc doc)
        => Answered(s_restored, doc, args => args.Set("name", Name), Name)
            | @catch(static error => !error.Is(Errors.Cancelled), _ => Scripted(nameof(WindowLayout)).Run(doc));

    public IO<Unit> Save(RhinoDoc doc) => Scripted("SaveWindowLayout").Run(doc);

    public IO<Unit> Delete(RhinoDoc doc) => Answered(s_deleted, doc, args => args.Set("name", Name), Name);

    private Macro Scripted(string command) => new(command, [new MacroStep.Literal(new ScriptValue.Quoted(Name)), new MacroStep.Enter()]) { Entry = MacroEntry.Input, Scripted = true };

    private static IO<Unit> Answered(NamedCallback callback, RhinoDoc doc, Action<NamedParametersEventArgs> enter, object subject)
        => callback.Call(
                args => {
                    args.Set("rhino_doc_sn", doc.RuntimeSerialNumber);
                    enter(args);
                },
                static args => args.TryGetBool("result", out bool result) ? Some(result) : None)
            .Bind(result => IO.lift(Fault.Unless(result, RhinoReason.Declined, (callback.Name, subject))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class OpenToolbars {
    private static readonly NamedCallback s_popUp = new("Rhino.UI.Internal.NamedCallbacks.PopUpToolBar");

    public static IO<Seq<OpenToolbarFile>> All => IO.lift(static () => Files.Traverse(OpenToolbarFile.Of).As()).OnMainThread;

    public static Preference<bool> Sidebar { get; } = Hosted(static () => ToolbarFileCollection.SidebarIsVisible, static shown => ToolbarFileCollection.SidebarIsVisible = shown);

    public static Preference<bool> RecentSidebar { get; } =
        Hosted(static () => ToolbarFileCollection.MruSidebarIsVisible, static shown => ToolbarFileCollection.MruSidebarIsVisible = shown);

    public static Preference<MiddleMouseAction> MiddleMouse { get; } = Preference.Of(
        IO.lift(static () => Conversions.Known(GeneralSettings.MiddleMouseMode).Map(static MiddleMouseAction (mode) => mode switch {
            MiddleMouseMode.PopupMenu => new MiddleMouseAction.Menu(),
            MiddleMouseMode.PopupToolbar => new MiddleMouseAction.Toolbar(GeneralSettings.MiddleMousePopupToolbar),
            MiddleMouseMode.RunMacro => new MiddleMouseAction.Script(GeneralSettings.MiddleMouseMacro),
        })).OnMainThread,
        static action => IO.lift(() => action switch {
            MiddleMouseAction.Menu => ignore(GeneralSettings.MiddleMouseMode = MiddleMouseMode.PopupMenu),
            MiddleMouseAction.Toolbar { Name: var name }
                => ignore((GeneralSettings.MiddleMousePopupToolbar, GeneralSettings.MiddleMouseMode) = (name, MiddleMouseMode.PopupToolbar)),
            MiddleMouseAction.Script { Text: var text } => ignore((GeneralSettings.MiddleMouseMacro, GeneralSettings.MiddleMouseMode) = (text, MiddleMouseMode.RunMacro)),
        }).OnMainThread);

    public static HostEvent<RuiFileEvent> Changed { get; } = RuiFileEvent.Events.Of<RuiFileEvent>();

    public static IO<OpenToolbarFile> Find(ToolbarLocator file)
        => IO.lift(() => file switch {
            ToolbarLocator.Path { File: var path } => Conversions.Required(RhinoApp.ToolbarFiles.FindByPath(path.To()) ?? RhinoApp.ToolbarFiles.Open(path.To()), subject: path),
            ToolbarLocator.Id { File: var id } => Conversions.Required(Files.Find(held => held.Id == id), subject: id),
            ToolbarLocator.Name { Text: var text, IgnoringCase: var ignoring } => Conversions.Required(RhinoApp.ToolbarFiles.FindByName(text, ignoring), subject: text),
            ToolbarLocator.Own => Session.Product.Bind(Owned),
        }).Bind(static found => IO.lift(OpenToolbarFile.Of(found))).OnMainThread;

    private static Fin<ToolbarFile> Owned(Guid id)
        => Files.Find(held => held.Id == id).Match(
            Some: static held => held,
            None: () => FilePath.From(Path.ChangeExtension(PlugIn.PathFromId(id), ".rui"))
                .Bind(static path => Conversions.Required(RhinoApp.ToolbarFiles.Open(path.To()), subject: path)));

    public static IO<Unit> RequestPopUp(RhinoDoc doc, PopUpTarget target, Option<System.Drawing.Point> at = default)
        => s_popUp.Call(
            args => {
                args.Set("toolBarName", target switch {
                    PopUpTarget.Toolbar { Name: var name } => name,
                    PopUpTarget.Container { Name: var name } => "$container$" + name,
                });
                args.Set("docSN", doc.RuntimeSerialNumber);
                at.Iter(point => args.Set("location", point));
            },
            NamedCallback.Handled);

    internal static Seq<ToolbarFile> Files => Conversions.Rows(RhinoApp.ToolbarFiles);

    internal static Seq<ToolbarGroup> Groups(ToolbarFile file) => Conversions.Rows(toSeq(Range(0, file.GroupCount)).Map(file.GetGroup));

    private static Preference<T> Hosted<T>(Func<T> read, Action<T> write) where T : notnull => Preference.Of(IO.lift(read).OnMainThread, value => IO.lift(() => write(value)).OnMainThread);
}
