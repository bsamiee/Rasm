using System.ComponentModel;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RuiFileChange {
    Opened,
    Closed,
    MacroAdded,
    MacroDeleted,
    MacroModified,
}

public sealed record RuiFileEvent(Guid File, RuiFileChange Change, Option<Guid> Macro);

[Description("Arrangement of Rhino's panels and toolbars, found by its id or else by its name. Where a stored one and one of Rhino's own share the name, BuiltIn says which")]
public sealed record WindowLayout(string Name) {
    public Option<Guid> Id { get; init; }
    public bool BuiltIn { get; init; }

    public static IO<Seq<WindowLayout>> Installed => ToolbarCallbacks.Layouts();

    public static IO<Unit> Import(RhinoDoc doc, FilePath file)
        => CommandInvocation.OpenDocument(doc).Bind(open => ToolbarCallbacks.ImportLayout(open, file));

    public IO<Unit> Restore(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from layouts in Installed
           from target in IO.lift(Resolve(layouts))
           from restored in !target.BuiltIn && target.Shadowed(layouts)
               ? target.Id.Match(
                   Some: id => ToolbarCallbacks.RestoreLayoutById(open, id),
                   None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Repeated, target)))
               : ToolbarCallbacks.RestoreLayout(open, target.Name)
           select unit;

    public IO<Unit> Save(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from writable in IO.lift(Fault.Unless(!BuiltIn, RhinoReason.Declined, Name))
           from valid in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(Name), RhinoReason.Invalid, Name))
           from written in new Macro("SaveWindowLayout", [Name, MacroStep.Enter]) { Entry = MacroEntry.Input, Scripted = true }.Completed(open)
           from layouts in Installed
           from completed in IO.lift(Fault.Unless(layouts.Exists(layout => !layout.BuiltIn && layout.IsNamed(Name)), RhinoReason.Unfinished, Name))
           select unit;

    public IO<Unit> Delete(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from layouts in Installed
           from target in IO.lift(Resolve(layouts))
           from removable in IO.lift(Fault.Unless(!target.BuiltIn, RhinoReason.Declined, target))
           from unshadowed in IO.lift(Fault.Unless(!target.Shadowed(layouts), RhinoReason.Unsupported, target))
           from deleted in ToolbarCallbacks.DeleteLayout(open, target.Name)
           select unit;

    private bool IsNamed(string name) => StringComparer.OrdinalIgnoreCase.Equals(Name, name);

    private bool Shadowed(Seq<WindowLayout> layouts) => layouts.Exists(layout => layout.BuiltIn && layout.IsNamed(Name));

    private Fin<WindowLayout> Resolve(Seq<WindowLayout> layouts)
        => layouts.Filter(layout => Id.Match(Some: id => layout.Id == Some(id), None: () => layout.IsNamed(Name))).Strict() switch {
            [] => Fault.Of(RhinoReason.Missing, (Id, Name)),
            [var only] => only,
            var many => many.Filter(layout => layout.BuiltIn == BuiltIn).Strict() is [var only] ? only : Fault.Of(RhinoReason.Repeated, many),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class OpenToolbars {
    public static Preference<bool> Sidebar { get; } = AppSettings.Setting(static () => ToolbarFileCollection.SidebarIsVisible, static shown => ToolbarFileCollection.SidebarIsVisible = shown);

    public static Preference<bool> RecentSidebar { get; } =
        AppSettings.Setting(static () => ToolbarFileCollection.MruSidebarIsVisible, static shown => ToolbarFileCollection.MruSidebarIsVisible = shown);

    public static Preference<(MiddleMouseMode Mode, Option<string> Target)> MiddleMouse { get; } = AppSettings.Of(
        IO.lift(static () => Conversions.Known(GeneralSettings.MiddleMouseMode).Map(static mode => (Mode: mode, Target: mode switch {
            MiddleMouseMode.PopupMenu => Option<string>.None,
            MiddleMouseMode.PopupToolbar => Optional(GeneralSettings.MiddleMousePopupToolbar),
            MiddleMouseMode.RunMacro => Optional(GeneralSettings.MiddleMouseMacro),
        }))),
        static action => IO.lift(() => Conversions.Known(action.Mode)).Bind(mode => IO.lift(() => {
            action.Target.Iter(target => ignore(mode switch {
                MiddleMouseMode.PopupMenu => target,
                MiddleMouseMode.PopupToolbar => GeneralSettings.MiddleMousePopupToolbar = target,
                MiddleMouseMode.RunMacro => GeneralSettings.MiddleMouseMacro = target,
            }));
            GeneralSettings.MiddleMouseMode = mode;
        })));

    public static WatchedEvent<RuiFileEvent> Changed { get; } = new EventFamily<RuiFileEvent>(
        nameof(ToolbarFile), static _ => None,
        Seq<(rhino_event_flags Kind, RuiFileChange Change)>(
            (rhino_event_flags.ui_file_open, RuiFileChange.Opened),
            (rhino_event_flags.ui_file_closed, RuiFileChange.Closed),
            (rhino_event_flags.ui_file_macro_new, RuiFileChange.MacroAdded),
            (rhino_event_flags.ui_file_macro_delete, RuiFileChange.MacroDeleted),
            (rhino_event_flags.ui_file_macro_modified, RuiFileChange.MacroModified))
            .Map<EventRow<RuiFileEvent>>(static row => EventRow.Of<RuiFileEvent, RaisedEvent.OfToolbar, RuiFileEvent>(
                row.Kind, raised => Some(new RuiFileEvent(raised.File, row.Change, Conversions.Present(raised.Macro)))))).Of<RuiFileEvent>();

    [Description("The plug-in's own toolbar file. Rhino opens it with the plug-in, and `open` opens it again where the person closed it")]
    public static IO<ToolbarFile> Own(bool open = false)
        => IO.lift(static () => Session.Product).Bind(id => IO.lift(() =>
            (Conversions.Rows(RhinoApp.ToolbarFiles).Find(file => file.Id == id)
                || Conversions.Present(open, Path.ChangeExtension(PlugIn.PathFromId(id), ".rui")).Bind(path => Optional(RhinoApp.ToolbarFiles.Open(path))))
            .ToFin(Fault.Of(RhinoReason.Unavailable, id)))).OnMainThread;

    public static IO<Unit> PopUp(RhinoDoc doc, string name, bool container = false, Option<System.Drawing.Point> at = default)
        => from open in CommandInvocation.OpenDocument(doc)
           from resolved in ToolbarCallbacks.ResolvePopUp(name, container)
           from shown in ToolbarCallbacks.PopUp(open, resolved, at)
           select unit;

    extension(ToolbarFile file) {
        public Seq<ToolbarGroup> Containers => Conversions.Rows(toSeq(Range(0, file.GroupCount)).Map(file.GetGroup));

        public Seq<Toolbar> Toolbars => Conversions.Rows(toSeq(Range(0, file.ToolbarCount)).Map(file.GetToolbar));

        [Description("Whether a container shows. Rhino selects other tabs in its neighbors when one appears, so each neighbor keeps the tab it had")]
        public Preference<bool> Visible(ToolbarGroup container, Option<RhinoDoc> doc = default)
            => Preference.Of(IO.lift(() => container.Visible).OnMainThread, shown => Live(doc).Bind(open => file.Showing(container, shown, open)).OnMainThread);

        [Description("Tab a container of the plug-in's own file shows")]
        public Preference<Guid> ActiveTab(ToolbarGroup container, Option<RhinoDoc> doc = default) {
            IO<(Guid Bar, Option<RhinoDoc> Doc)> context = Live(doc).Bind(open =>
                IO.lift(() => file.DockBar(container).ToFin(Fault.Of(RhinoReason.Unavailable, container.Id))).Map(bar => (bar, open)).OnMainThread);
            return Preference.Of(
                context.Bind(static target => ToolbarCallbacks.ActiveTab(target.Bar, target.Doc)),
                selected => context.Bind(target => ToolbarCallbacks.SelectTab(target.Bar, selected, target.Doc)));
        }

        private Option<Guid> DockBar(ToolbarGroup container)
            => Session.Product.ToOption().Filter(product => product == file.Id).Map(_ => ToolbarContainer.DockBarOf(container.Id)).Filter(Panels.DockBarIdInUse);

        private IO<Unit> Showing(ToolbarGroup container, bool shown, Option<RhinoDoc> doc)
            => from tabs in file.Containers.Filter(sibling => sibling.Id != container.Id).Choose(file.DockBar).MapM(bar =>
                   ToolbarCallbacks.ActiveTab(bar, doc).Map(tab => Some((Bar: bar, Tab: tab)))
                       | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined, RhinoReason.Unsupported), static _ => IO.pure(Option<(Guid Bar, Guid Tab)>.None)))
               let restore = tabs.Somes().Map(held => ToolbarCallbacks.ActiveTab(held.Bar, doc)
                   .Bind(current => current == held.Tab ? unitIO : ToolbarCallbacks.SelectTab(held.Bar, held.Tab, doc))).Strict()
               from written in IO.lift(() => {
                   container.Visible = shown;
                   return Fault.Unless(container.Visible == shown, RhinoReason.Declined, (container.Id, shown));
               }).Ensuring(Calls.Each(restore))
               select unit;
    }

    private static IO<Option<RhinoDoc>> Live(Option<RhinoDoc> doc) => doc.Traverse(static held => CommandInvocation.OpenDocument(held)).As();
}

internal static class ToolbarCallbacks {
    private sealed record Listed(Guid Id, string English, string Local) {
        public bool Names(string name) => StringComparer.OrdinalIgnoreCase.Equals(English, name) || StringComparer.OrdinalIgnoreCase.Equals(Local, name);

        public bool Ends(string name) => Seq(English, Local).Exists(text => StringComparer.OrdinalIgnoreCase.Equals(text[(text.LastIndexOf('.') + 1)..], name));
    }

    private static readonly NamedCallback s_activeTab = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.AtiveContainerItem");
    private static readonly NamedCallback s_selectTab = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.SetAtiveContainerItem");
    private static readonly NamedCallback s_layoutItems = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.GetWindowLayoutMenuItems");
    private static readonly NamedCallback s_layoutNames = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.WindowLayoutNames");
    private static readonly NamedCallback s_importLayout = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.ImportWindowLayout");
    private static readonly NamedCallback s_restoreLayout = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.RestoreWindowLayout");
    private static readonly NamedCallback s_layoutCommand = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.WindowLayoutOnCommand");
    private static readonly NamedCallback s_deleteLayout = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.DeleteWindowLayout");
    private static readonly NamedCallback s_listed = new("Rhino.UI.Internal.TabPanels.NamedCallbacks.CNamedCallbacks::GetToolBarOrContainerList");
    private static readonly NamedCallback s_popUp = new("Rhino.UI.Internal.NamedCallbacks.PopUpToolBar");

    internal static IO<Guid> ActiveTab(Guid dockBar, Option<RhinoDoc> doc)
        => s_activeTab.Call(Docked(dockBar, doc, static _ => { }),
            static args => NamedCallback.Handled(args).Bind(_ => args.TryGetGuid("selectedId", out Guid selected) ? Some(selected) : None));

    internal static IO<Unit> SelectTab(Guid dockBar, Guid selected, Option<RhinoDoc> doc)
        => s_selectTab.Call(Docked(dockBar, doc, args => args.Set("selectedId", selected)),
                static args => NamedCallback.Handled(args).Bind(_ => args.TryGetBool("success", out bool success) ? Some(success) : None))
            .Bind(success => IO.lift(Fault.Unless(success, RhinoReason.Declined, (s_selectTab.Name, dockBar, selected))));

    internal static IO<Seq<WindowLayout>> Layouts()
        => s_layoutItems.Call(static _ => { }, static args =>
                args.TryGetStrings("names", out string[] names)
                && args.TryGetGuids("ids", out Guid[] ids)
                && args.TryGetInt("coreCount", out int core)
                && names.Length == ids.Length
                    ? Some(toSeq(names.Zip(ids)).Map((row, index) => new WindowLayout(row.First) {
                        Id = Some(row.Second),
                        BuiltIn = index < core,
                    }).Strict())
                    : None)
            | @catch(static error => !error.Is(Errors.Cancelled) && error.Only(RhinoReason.Declined, RhinoReason.Missing), static _ =>
                from saved in LayoutNames(defaults: false)
                from all in LayoutNames(defaults: true)
                let builtIn = all.Take(int.Max(0, all.Count - saved.Count)).Map(static name => new WindowLayout(name) { BuiltIn = true })
                let stored = saved.Map(static name => new WindowLayout(name))
                select (builtIn + stored).Strict());

    internal static IO<Unit> ImportLayout(RhinoDoc doc, FilePath file) => Answered(s_importLayout, doc, args => args.Set("filename", file.To()), file);

    internal static IO<Unit> RestoreLayout(RhinoDoc doc, string name) => Answered(s_restoreLayout, doc, args => args.Set("name", name), name);

    internal static IO<Unit> RestoreLayoutById(RhinoDoc doc, Guid id)
        => IO.lift(static () => Fault.Unless(!RhinoApp.IsRunningUnattended, RhinoReason.Unavailable, s_layoutCommand.Name))
            >> s_layoutCommand.Call(args => {
                args.Set("documentSerialNumber", doc.RuntimeSerialNumber);
                args.Set("id", id);
            }, static _ => Some(unit));

    internal static IO<Unit> DeleteLayout(RhinoDoc doc, string name) => Answered(s_deleteLayout, doc, args => args.Set("name", name), name);

    internal static IO<string> ResolvePopUp(string name, bool container)
        => Listing(container).Bind(listed => IO.lift(Fin<string> () => listed.Filter(row => row.Names(name) || (!container && row.Ends(name))).Strict() switch {
            [] => Fault.Of(RhinoReason.Missing, (name, container)),
            [var only] => container ? "$container$" + only.Local : only.Local,
            var many => Fault.Of(RhinoReason.Repeated, (name, many)),
        }));

    internal static IO<Unit> PopUp(RhinoDoc doc, string targetName, Option<System.Drawing.Point> at)
        => s_popUp.Call(args => {
            args.Set("toolBarName", targetName);
            args.Set("docSN", doc.RuntimeSerialNumber);
            at.Iter(point => args.Set("location", point));
        },
            NamedCallback.Handled);

    private static IO<Seq<Listed>> Listing(bool containers)
        => s_listed.Call(args => args.Set("getContainers", containers), static args =>
            args.TryGetStrings("englishNames", out string[] english)
            && args.TryGetStrings("localizedNames", out string[] local)
            && args.TryGetGuids("ids", out Guid[] ids)
            && english.Length == ids.Length && local.Length == ids.Length
                ? Some(toSeq(ids).Map((id, index) => new Listed(id, english[index], local[index])).Strict())
                : None);

    private static IO<Seq<string>> LayoutNames(bool defaults)
        => s_layoutNames.Call(args => args.Set("defaults", defaults), static args => args.TryGetStrings("names", out string[] names) ? Some(Conversions.Rows(names)) : None);

    private static IO<Unit> Answered(NamedCallback callback, RhinoDoc doc, Action<NamedParametersEventArgs> enter, object subject)
        => callback.Call(args => {
            args.Set("rhino_doc_sn", doc.RuntimeSerialNumber);
            enter(args);
        }, static args => args.TryGetBool("result", out bool result) ? Some(result) : None)
            .Bind(result => IO.lift(Fault.Unless(result, RhinoReason.Declined, (callback.Name, subject))));

    private static Action<NamedParametersEventArgs> Docked(Guid dockBar, Option<RhinoDoc> doc, Action<NamedParametersEventArgs> enter)
        => args => {
            args.Set("dockBarId", dockBar);
            doc.Iter(open => args.Set("documentSerialNumber", open.RuntimeSerialNumber));
            enter(args);
        };
}
