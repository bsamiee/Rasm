using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WindowLayout(string Name) {
    private static readonly NamedCallback s_layoutCommand = OpenToolbars.TabPanels("WindowLayoutOnCommand");

    public Option<Guid> Id { get; init; }
    public bool BuiltIn { get; init; }

    public static IO<Seq<WindowLayout>> Installed { get; } = OpenToolbars.TabPanels("GetWindowLayoutMenuItems").Call(static _ => { }, static args =>
        args.TryGetStrings("names", out string[] names)
        && args.TryGetGuids("ids", out Guid[] ids)
        && args.TryGetInt("coreCount", out int core)
        && names.Length == ids.Length
            ? Some(toSeq(names.Zip(ids)).Map((row, index) => new WindowLayout(row.First) {
                Id = Some(row.Second),
                BuiltIn = index < core,
            }).Strict())
            : None);

    public static IO<Unit> Import(RhinoDoc doc, FilePath file)
        => RhinoCommands.OpenDocument(doc).Bind(open => Answered(OpenToolbars.TabPanels("ImportWindowLayout"), open, "filename", file.To(), file));

    public IO<Unit> Restore(RhinoDoc doc)
        => Resolved(doc, static (open, target, shadowed) => shadowed
            ? target.Id.Match(Some: id => Restore(open, id), None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Repeated, target)))
            : Answered(OpenToolbars.TabPanels("RestoreWindowLayout"), open, "name", target.Name, target.Name));

    public IO<Unit> Save(RhinoDoc doc)
        => from open in RhinoCommands.OpenDocument(doc)
           from writable in IO.lift(Fault.Unless(!BuiltIn, RhinoReason.Declined, Name))
           from valid in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(Name), RhinoReason.Invalid, Name))
           from written in new Macro("SaveWindowLayout", [Name, MacroStep.Enter]) { Entry = MacroEntry.Input, Scripted = true }.Completed(open)
           from layouts in Installed
           from completed in IO.lift(Fault.Unless(layouts.Exists(layout => !layout.BuiltIn && layout.IsNamed(Name)), RhinoReason.Unfinished, Name))
           select unit;

    public IO<Unit> Delete(RhinoDoc doc)
        => Resolved(doc, static (open, target, shadowed) =>
            from removable in IO.lift(Fault.Unless(!target.BuiltIn, RhinoReason.Declined, target))
            from unshadowed in IO.lift(Fault.Unless(!shadowed, RhinoReason.Unsupported, target))
            from deleted in Answered(OpenToolbars.TabPanels("DeleteWindowLayout"), open, "name", target.Name, target.Name)
            select unit);

    private static IO<Unit> Restore(RhinoDoc doc, Guid id)
        => IO.lift(static () => Fault.Unless(!RhinoApp.IsRunningUnattended, RhinoReason.Unavailable, s_layoutCommand.Name))
            >> s_layoutCommand.Call(args => {
                args.Set("documentSerialNumber", doc.RuntimeSerialNumber);
                args.Set("id", id);
            }, static _ => Some(unit));

    private static IO<Unit> Answered(NamedCallback callback, RhinoDoc doc, string key, string value, object subject)
        => callback.Call(args => {
            args.Set("rhino_doc_sn", doc.RuntimeSerialNumber);
            args.Set(key, value);
        }, static args => args.TryGetBool("result", out bool result) ? Some(result) : None)
            .Bind(result => IO.lift(Fault.Unless(result, RhinoReason.Declined, (callback.Name, subject))));

    private IO<Unit> Resolved(RhinoDoc doc, Func<RhinoDoc, WindowLayout, bool, IO<Unit>> apply)
        => from open in RhinoCommands.OpenDocument(doc)
           from layouts in Installed
           from target in IO.lift(Resolve(layouts))
           from applied in apply(open, target, !target.BuiltIn && layouts.Exists(layout => layout.BuiltIn && layout.IsNamed(target.Name)))
           select unit;

    private bool IsNamed(string name) => StringComparer.OrdinalIgnoreCase.Equals(Name, name);

    private Fin<WindowLayout> Resolve(Seq<WindowLayout> layouts)
        => layouts.Filter(layout => Id.Match(Some: id => layout.Id == Some(id), None: () => layout.IsNamed(Name))).Strict() switch {
            [] => Fault.Of(RhinoReason.Missing, (Id, Name)),
            [var only] => only,
            var many => many.Filter(layout => layout.BuiltIn == BuiltIn).Strict() is [var only] ? only : Fault.Of(RhinoReason.Repeated, many),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class OpenToolbars {
    private sealed record Listed(Guid Id, string English, string Local) {
        public bool Names(string name) => StringComparer.OrdinalIgnoreCase.Equals(English, name) || StringComparer.OrdinalIgnoreCase.Equals(Local, name);
        public bool Ends(string name) => Seq(English, Local).Exists(text => StringComparer.OrdinalIgnoreCase.Equals(text[(text.LastIndexOf('.') + 1)..], name));
    }

    private static readonly NamedCallback s_selectTab = TabPanels("SetAtiveContainerItem");

    public static Preference<bool> Sidebar { get; } = AppSettings.Setting(static () => ToolbarFileCollection.SidebarIsVisible);
    public static Preference<bool> RecentSidebar { get; } = AppSettings.Setting(static () => ToolbarFileCollection.MruSidebarIsVisible);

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

    public static IO<ToolbarFile> Own(bool open = false)
        => IO.lift(static () => Session.Product).Bind(id => IO.lift(() =>
            (Conversions.Rows(RhinoApp.ToolbarFiles).Find(file => file.Id == id)
                || Conversions.Present(open, Path.ChangeExtension(PlugIn.PathFromId(id), ".rui")).Bind(path => Optional(RhinoApp.ToolbarFiles.Open(path))))
            .ToFin(Fault.Of(RhinoReason.Unavailable, id)))).OnMainThread;

    public static IO<Unit> PopUp(RhinoDoc doc, string name, bool container = false, Option<System.Drawing.Point> at = default)
        => from open in RhinoCommands.OpenDocument(doc)
           from listed in TabPanels("CNamedCallbacks::GetToolBarOrContainerList").Call(args => args.Set("getContainers", container), static args =>
               args.TryGetStrings("englishNames", out string[] english)
               && args.TryGetStrings("localizedNames", out string[] local)
               && args.TryGetGuids("ids", out Guid[] ids)
               && english.Length == ids.Length && local.Length == ids.Length
                   ? Some(toSeq(ids).Map((id, index) => new Listed(id, english[index], local[index])).Strict())
                   : None)
           from target in IO.lift(Fin<string> () => listed.Filter(row => row.Names(name) || (!container && row.Ends(name))).Strict() switch {
               [] => Fault.Of(RhinoReason.Missing, (name, container)),
               [var only] => container ? "$container$" + only.Local : only.Local,
               var many => Fault.Of(RhinoReason.Repeated, (name, many)),
           })
           from shown in new NamedCallback("Rhino.UI.Internal.NamedCallbacks.PopUpToolBar").Call(args => {
               args.Set("toolBarName", target);
               args.Set("docSN", open.RuntimeSerialNumber);
               at.Iter(point => args.Set("location", point));
           }, NamedCallback.Handled)
           select unit;

    extension(ToolbarFile file) {
        public Seq<ToolbarGroup> Containers => Conversions.Rows(toSeq(Range(0, file.GroupCount)).Map(file.GetGroup));
        public Seq<Toolbar> Toolbars => Conversions.Rows(toSeq(Range(0, file.ToolbarCount)).Map(file.GetToolbar));

        public Preference<bool> Visible(ToolbarGroup container, Option<RhinoDoc> doc = default)
            => Preference.Of(IO.lift(() => container.Visible).OnMainThread, shown => Live(doc).Bind(open => file.Showing(container, shown, open)).OnMainThread);

        public Preference<Guid> ActiveTab(ToolbarGroup container, Option<RhinoDoc> doc = default) {
            IO<(Guid Bar, Option<RhinoDoc> Doc)> context = Live(doc).Bind(open =>
                IO.lift(() => file.DockBar(container).ToFin(Fault.Of(RhinoReason.Unavailable, container.Id))).Map(bar => (bar, open)).OnMainThread);
            return Preference.Of(
                context.Bind(static target => SelectedTab(target.Bar, target.Doc)),
                selected => context.Bind(target => SelectTab(target.Bar, selected, target.Doc)));
        }

        private Option<Guid> DockBar(ToolbarGroup container)
            => Session.Product.ToOption().Filter(product => product == file.Id).Map(_ => ToolbarContainer.DockBarOf(container.Id)).Filter(Rhino.UI.Panels.DockBarIdInUse);

        private IO<Unit> Showing(ToolbarGroup container, bool shown, Option<RhinoDoc> doc)
            => from tabs in file.Containers.Filter(sibling => sibling.Id != container.Id).Choose(file.DockBar).MapM(bar =>
                   SelectedTab(bar, doc).Map(tab => SelectedTab(bar, doc).Bind(current => current == tab ? unitIO : SelectTab(bar, tab, doc)))
                       | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined, RhinoReason.Unsupported), static _ => IO.pure(unitIO)))
               from written in IO.lift(() => {
                   container.Visible = shown;
                   return Fault.Unless(container.Visible == shown, RhinoReason.Declined, (container.Id, shown));
               }).Ensuring(Calls.Each(tabs))
               select unit;
    }

    private static IO<Option<RhinoDoc>> Live(Option<RhinoDoc> doc) => doc.Traverse(static held => RhinoCommands.OpenDocument(held)).As();

    internal static NamedCallback TabPanels(string action) => new($"Rhino.UI.Internal.TabPanels.NamedCallbacks.{action}");

    private static IO<Guid> SelectedTab(Guid dockBar, Option<RhinoDoc> doc)
        => TabPanels("AtiveContainerItem").Call(Docked(dockBar, doc, static _ => { }),
            static args => NamedCallback.Handled(args).Bind(_ => args.TryGetGuid("selectedId", out Guid selected) ? Some(selected) : None));

    private static IO<Unit> SelectTab(Guid dockBar, Guid selected, Option<RhinoDoc> doc)
        => s_selectTab.Call(Docked(dockBar, doc, args => args.Set("selectedId", selected)),
                static args => NamedCallback.Handled(args).Bind(_ => args.TryGetBool("success", out bool success) ? Some(success) : None))
            .Bind(success => IO.lift(Fault.Unless(success, RhinoReason.Declined, (s_selectTab.Name, dockBar, selected))));

    private static Action<NamedParametersEventArgs> Docked(Guid dockBar, Option<RhinoDoc> doc, Action<NamedParametersEventArgs> enter)
        => args => {
            args.Set("dockBarId", dockBar);
            doc.Iter(open => args.Set("documentSerialNumber", open.RuntimeSerialNumber));
            enter(args);
        };
}
