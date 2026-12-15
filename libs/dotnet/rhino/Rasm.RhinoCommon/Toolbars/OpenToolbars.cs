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
using UUIDNext;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ToolbarLocator {
    public sealed record Path(FilePath File) : ToolbarLocator;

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
        EventRow<RuiFileEvent>.Of<Opened>(rasm_rhino_event_kind.ui_file_open, static raised => Some(new Opened(raised.Id))),
        EventRow<RuiFileEvent>.Of<Closed>(rasm_rhino_event_kind.ui_file_closed, static raised => Some(new Closed(raised.Id))),
        EventRow<RuiFileEvent>.Of<MacroAdded>(rasm_rhino_event_kind.ui_file_macro_new, static raised => raised.Ids.Head.Map(macro => new MacroAdded(raised.Id, macro))),
        EventRow<RuiFileEvent>.Of<MacroDeleted>(rasm_rhino_event_kind.ui_file_macro_delete, static raised => raised.Ids.Head.Map(macro => new MacroDeleted(raised.Id, macro))),
        EventRow<RuiFileEvent>.Of<MacroModified>(rasm_rhino_event_kind.ui_file_macro_modified, static raised => raised.Ids.Head.Map(macro => new MacroModified(raised.Id, macro))));
}

public sealed record OpenToolbarFile(Guid Id, string Name, FilePath Path) {
    public IO<Seq<OpenContainer>> Containers
        => Host.Map(file => Conversions.Rows(toSeq(Range(0, file.GroupCount)).Map(file.GetGroup)).Map(group => new OpenContainer(
            group.Id, group.Name, Conversions.Present(RuiFile.Identity.ToOption() == Some(Id), Uuid.NewNameBased(group.Id, ToolbarContainer.DockBar)))));

    public IO<Seq<(Guid Id, string Name)>> Toolbars
        => Host.Map(static file => Conversions.Rows(toSeq(Range(0, file.ToolbarCount)).Map(file.GetToolbar)).Map(static toolbar => (toolbar.Id, toolbar.Name)));

    public IO<Option<string>> Icon(Guid macro, bool dark) => Host.Map(file => Conversions.Present(file.GetSvg(macro, dark)));

    public IO<Unit> Save(Option<FilePath> copy = default) => Host.Bind(file => Products.Accepted(() => copy.Match(Some: path => file.SaveAs(path), None: () => file.Save())));

    public IO<Unit> Close(bool prompt) => Host.Bind(file => Products.Accepted(() => file.Close(prompt)));

    internal static Fin<OpenToolbarFile> Of(ToolbarFile file) => FilePath.From(file.Path).Map(path => new OpenToolbarFile(file.Id, file.Name, path));

    private IO<ToolbarFile> Host => IO.lift(() => Conversions.Rows(RhinoApp.ToolbarFiles).Find(file => file.Id == Id).ToFin(Fault.Of(RhinoReason.Missing, Id)));
}

public sealed record OpenContainer(Guid Id, string Name, Option<Guid> DockBar) {
    private static readonly NamedCallback s_active = new($"{OpenToolbars.TabPanels}AtiveContainerItem");
    private static readonly NamedCallback s_activated = new($"{OpenToolbars.TabPanels}SetAtiveContainerItem");

    public Preference<bool> Visible => Preference.Of(Group.Map(static group => group.Visible), shown => Group.Map(group => ignore(group.Visible = shown)));

    public Preference<Guid> Active
        => Preference.Of(
            Bar.Bind(bar => s_active.Call(
                OpenToolbars.Entered(args => args.Set("dockBarId", bar)),
                static args => args.TryGetGuid("selectedId", out Guid selected) ? Some(selected) : None)),
            selected => Bar.Bind(bar => s_activated.Call(
                    OpenToolbars.Entered(args => args.Set("dockBarId", bar), args => args.Set("selectedId", selected)),
                    static args => args.TryGetBool("success", out bool success) ? Some(success) : None))
                .Bind(success => IO.lift(Fault.Unless(success, RhinoReason.Declined, selected))));

    public IO<bool> Docked => Group.Map(static group => group.IsDocked);

    private IO<Guid> Bar => IO.lift(() => DockBar.ToFin(Fault.Of(RhinoReason.Unsupported, Id)));

    private IO<ToolbarGroup> Group
        => IO.lift(() => Conversions.Rows(RhinoApp.ToolbarFiles)
            .Bind(static file => Conversions.Rows(toSeq(Range(0, file.GroupCount)).Map(file.GetGroup)))
            .Find(group => group.Id == Id)
            .ToFin(Fault.Of(RhinoReason.Missing, Id)));
}

public sealed record WindowLayout(string Name) {
    private static readonly NamedCallback s_names = new($"{OpenToolbars.TabPanels}WindowLayoutNames");
    private static readonly NamedCallback s_imported = new($"{OpenToolbars.TabPanels}ImportWindowLayout");
    private static readonly NamedCallback s_restored = new($"{OpenToolbars.TabPanels}RestoreWindowLayout");
    private static readonly NamedCallback s_deleted = new($"{OpenToolbars.TabPanels}DeleteWindowLayout");

    public static IO<Seq<WindowLayout>> Installed(bool defaults)
        => s_names.Call(
            OpenToolbars.Entered(args => args.Set("defaults", defaults)),
            static args => args.TryGetStrings("names", out string[] names) ? Some(Conversions.Rows(names).Map(static name => new WindowLayout(name))) : None);

    public static IO<Unit> Import(RhinoDoc doc, FilePath file) => Answered(s_imported, doc, "filename", file);

    public IO<Unit> Restore(RhinoDoc doc) => Answered(s_restored, doc, "name", Name) | Scripted("WindowLayout").Run(doc);

    public IO<Unit> Save(RhinoDoc doc) => Scripted("SaveWindowLayout").Run(doc);

    public IO<Unit> Delete(RhinoDoc doc) => Answered(s_deleted, doc, "name", Name);

    private Macro Scripted(string command) => new(command, [new MacroStep.Literal(new ScriptValue.Quoted(Name)), new MacroStep.Enter()]) { Entry = MacroEntry.Input, Scripted = true };

    private static IO<Unit> Answered(NamedCallback callback, RhinoDoc doc, string key, string value)
        => callback.Call(
                OpenToolbars.Entered(args => args.Set("rhino_doc_sn", doc.RuntimeSerialNumber), args => args.Set(key, value)),
                static args => args.TryGetBool("result", out bool result) ? Some(result) : None)
            .Bind(result => IO.lift(Fault.Unless(result, RhinoReason.Declined, (callback.Name, value))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class OpenToolbars {
    internal const string TabPanels = "Rhino.UI.Internal.TabPanels.NamedCallbacks.";

    private const string Containing = "$container$";

    private static readonly NamedCallback s_popUp = new("Rhino.UI.Internal.NamedCallbacks.PopUpToolBar");

    public static IO<Seq<OpenToolbarFile>> All => IO.lift(static () => Conversions.Rows(RhinoApp.ToolbarFiles).Traverse(static file => OpenToolbarFile.Of(file)).As());

    public static Preference<bool> Sidebar { get; } =
        Preference.Of(IO.lift(static () => ToolbarFileCollection.SidebarIsVisible), static shown => IO.lift(() => ignore(ToolbarFileCollection.SidebarIsVisible = shown)));

    public static Preference<bool> RecentSidebar { get; } =
        Preference.Of(IO.lift(static () => ToolbarFileCollection.MruSidebarIsVisible), static shown => IO.lift(() => ignore(ToolbarFileCollection.MruSidebarIsVisible = shown)));

    public static Preference<System.Drawing.Size> ButtonSize { get; } =
        Preference.Of(IO.lift(static () => Rhino.UI.Toolbar.BitmapSize), static size => IO.lift(() => ignore(Rhino.UI.Toolbar.BitmapSize = size)));

    public static Preference<System.Drawing.Size> TabSize { get; } =
        Preference.Of(IO.lift(static () => Rhino.UI.Toolbar.TabSize), static size => IO.lift(() => ignore(Rhino.UI.Toolbar.TabSize = size)));

    public static Preference<MiddleMouseAction> MiddleMouse { get; } = Preference.Of(
        IO.lift(static () => GeneralSettings.MiddleMouseMode switch {
            MiddleMouseMode.PopupMenu => Fin.Succ<MiddleMouseAction>(new MiddleMouseAction.Menu()),
            MiddleMouseMode.PopupToolbar => Fin.Succ<MiddleMouseAction>(new MiddleMouseAction.Toolbar(GeneralSettings.MiddleMousePopupToolbar)),
            MiddleMouseMode.RunMacro => Fin.Succ<MiddleMouseAction>(new MiddleMouseAction.Script(GeneralSettings.MiddleMouseMacro)),
            var other => Fault.Of(RhinoReason.Unsupported, other),
        }),
        static action => IO.lift(() => action switch {
            MiddleMouseAction.Menu => ignore(GeneralSettings.MiddleMouseMode = MiddleMouseMode.PopupMenu),
            MiddleMouseAction.Toolbar { Name: var name } => ignore((GeneralSettings.MiddleMousePopupToolbar, GeneralSettings.MiddleMouseMode) = (name, MiddleMouseMode.PopupToolbar)),
            MiddleMouseAction.Script { Text: var text } => ignore((GeneralSettings.MiddleMouseMacro, GeneralSettings.MiddleMouseMode) = (text, MiddleMouseMode.RunMacro)),
        }));

    public static HostEvent<RuiFileEvent> Changed { get; } = RuiFileEvent.Events.Of<RuiFileEvent>();

    public static IO<OpenToolbarFile> Find(ToolbarLocator file)
        => file switch {
            ToolbarLocator.Path { File: var path } => Located(() => Optional(RhinoApp.ToolbarFiles.FindByPath(path)), path),
            ToolbarLocator.Name { Text: var text, IgnoringCase: var ignoring } => Products.Of(() => RhinoApp.ToolbarFiles.FindByName(text, ignoring)).Bind(static found => IO.lift(OpenToolbarFile.Of(found))),
            ToolbarLocator.Own =>
                from id in IO.lift(static () => RuiFile.Identity)
                from path in IO.lift(() => FilePath.From(System.IO.Path.ChangeExtension(PlugIn.PathFromId(id), ".rui")))
                from found in Located(() => Conversions.Rows(RhinoApp.ToolbarFiles).Find(held => held.Id == id), path)
                select found,
        };

    public static IO<Unit> PopUp(RhinoDoc doc, PopUpTarget target, Option<System.Drawing.Point> at = default)
        => s_popUp.Call(
            Entered(
                args => args.Set("toolBarName", target switch {
                    PopUpTarget.Toolbar { Name: var name } => name,
                    PopUpTarget.Container { Name: var name } => $"{Containing}{name}",
                }),
                args => args.Set("docSN", doc.RuntimeSerialNumber),
                args => at.Iter(point => args.Set("location", point))),
            NamedCallback.Handled);

    internal static Action<NamedParametersEventArgs> Entered(params Seq<Action<NamedParametersEventArgs>> entries) => args => entries.Iter(entry => entry(args));

    private static IO<OpenToolbarFile> Located(Func<Option<ToolbarFile>> find, FilePath path)
        => IO.lift(find)
            .Bind(found => found.Map(static held => IO.pure(held)).IfNone(() => Products.Of(() => RhinoApp.ToolbarFiles.Open(path))))
            .Bind(static open => IO.lift(OpenToolbarFile.Of(open)));
}
