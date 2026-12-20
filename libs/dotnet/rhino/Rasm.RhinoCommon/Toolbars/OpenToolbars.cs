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

// --- [MODELS] --------------------------------------------------------------------------

public closed record ToolbarLocator {
    public sealed record Path(FilePath File) : ToolbarLocator;

    public sealed record Id(Guid File) : ToolbarLocator;

    public sealed record Name(string Text, bool IgnoringCase = true) : ToolbarLocator;

    public sealed record Own : ToolbarLocator;
}

public closed record PopUpTarget {
    public sealed record Toolbar(string Name) : PopUpTarget {
        public Option<string> File { get; init; }
    }

    public sealed record Container(string Name) : PopUpTarget;
}

public closed record MiddleMouseAction {
    public sealed record Menu : MiddleMouseAction;

    public sealed record Toolbar(string Name) : MiddleMouseAction;

    public sealed record Script(string Text) : MiddleMouseAction;
}

public closed record ToolbarResourceState {
    public sealed record Open : ToolbarResourceState;

    public sealed record Closed : ToolbarResourceState;

    public sealed record Missing : ToolbarResourceState;
}

public closed record ContainerState {
    public sealed record Visible(Option<Guid> ActiveTab) : ContainerState;

    public sealed record Hidden : ContainerState;

    public sealed record Closed : ContainerState;

    public sealed record Missing : ContainerState;
}

[SmartEnum]
public sealed partial class WindowLayoutKind {
    public static readonly WindowLayoutKind Default = new();
    public static readonly WindowLayoutKind Saved = new();
}

public closed record RuiFileEvent(Guid File) {
    public sealed record Opened(Guid File) : RuiFileEvent(File);

    public sealed record Closed(Guid File) : RuiFileEvent(File);

    public closed record MacroChange(Guid File, Guid Macro) : RuiFileEvent(File);

    public sealed record MacroAdded(Guid File, Guid Macro) : MacroChange(File, Macro);

    public sealed record MacroDeleted(Guid File, Guid Macro) : MacroChange(File, Macro);

    public sealed record MacroModified(Guid File, Guid Macro) : MacroChange(File, Macro);

    public static EventFamily<RuiFileEvent> Events { get; } = new(nameof(RuiFileEvent), static _ => Option<uint>.None,
        EventRow.Of<RuiFileEvent, Opened>(rhino_event_kind.ui_file_open, static raised => Some(new Opened(raised.Id))),
        EventRow.Of<RuiFileEvent, Closed>(rhino_event_kind.ui_file_closed, static raised => Some(new Closed(raised.Id))),
        EventRow.Of<RuiFileEvent, MacroAdded>(rhino_event_kind.ui_file_macro_new, static raised => raised.Ids.Head.Map(macro => new MacroAdded(raised.Id, macro))),
        EventRow.Of<RuiFileEvent, MacroDeleted>(rhino_event_kind.ui_file_macro_delete, static raised => raised.Ids.Head.Map(macro => new MacroDeleted(raised.Id, macro))),
        EventRow.Of<RuiFileEvent, MacroModified>(rhino_event_kind.ui_file_macro_modified, static raised => raised.Ids.Head.Map(macro => new MacroModified(raised.Id, macro))));

    public static HostEvent<RuiFileEvent> For(Guid file)
        => OpenToolbars.Changed.Choose(raised => Conversions.Present(raised.File == file, raised));
}

public sealed record OpenToolbar(OpenToolbarFile File, Guid Id, string Name) {
    public PopUpTarget PopUp => new PopUpTarget.Toolbar(Name) { File = Some(File.Name) };

    public IO<ToolbarResourceState> State => File.Resource(file => OpenToolbars.ToolbarsOf(file).Exists(toolbar => toolbar.Id == Id));
}

public sealed record OpenMacro(OpenToolbarFile File, Guid Id) {
    public HostEvent<RuiFileEvent> Changed => RuiFileEvent.For(File.Id).Choose(raised =>
        Conversions.Present(raised is not RuiFileEvent.MacroChange change || change.Macro == Id, raised));
}

public sealed record OpenToolbarFile(Guid Id, string Name, FilePath Path) {
    public IO<ToolbarResourceState> State => Resource(static _ => true);

    internal IO<ToolbarResourceState> Resource(Func<ToolbarFile, bool> exists)
        => IO.lift(() => OpenToolbars.DirectOpen(Path, Id).Match<ToolbarResourceState>(
            Some: file => exists(file) ? new ToolbarResourceState.Open() : new ToolbarResourceState.Missing(),
            None: () => File.Exists(Path.To()) ? new ToolbarResourceState.Closed() : new ToolbarResourceState.Missing())).OnMainThread;

    public IO<Seq<OpenContainer>> Containers
        => Host.Map(file => OpenToolbars.Groups(file).Map(Container).Strict()).OnMainThread;

    public IO<Seq<OpenToolbar>> Toolbars
        => Host.Map(file => OpenToolbars.ToolbarsOf(file).Map(toolbar => new OpenToolbar(this, toolbar.Id, toolbar.Name)).Strict()).OnMainThread;

    public IO<OpenContainer> Group(Guid id)
        => Host.Bind(file => IO.lift(() => Conversions.Required(OpenToolbars.Groups(file).Find(group => group.Id == id), subject: (Id, id)).Map(Container))).OnMainThread;

    public IO<OpenContainer> FindGroup(string name, bool ignoreCase = false)
        => Host.Bind(file => IO.lift(() => OpenToolbars.Sole(
            OpenToolbars.Groups(file).Filter(group => OpenToolbars.Comparing(ignoreCase).Equals(group.Name, name)),
            static group => (group.Id, group.Name), (Id, name), () => ignoreCase ? None : Optional(file.GetGroup(name))).Map(Container))).OnMainThread;

    public IO<OpenToolbar> Toolbar(Guid id)
        => Host.Bind(file => IO.lift(() => Conversions.Required(OpenToolbars.ToolbarsOf(file).Find(toolbar => toolbar.Id == id), subject: (Id, id))
            .Map(toolbar => new OpenToolbar(this, toolbar.Id, toolbar.Name)))).OnMainThread;

    public IO<OpenToolbar> FindToolbar(string name, bool ignoreCase = false)
        => Host.Bind(file => IO.lift(() => OpenToolbars.Sole(
            OpenToolbars.ToolbarsOf(file).Filter(toolbar => OpenToolbars.Comparing(ignoreCase).Equals(toolbar.Name, name)),
            static toolbar => (toolbar.Id, toolbar.Name), (Id, name)).Map(toolbar => new OpenToolbar(this, toolbar.Id, toolbar.Name)))).OnMainThread;

    public OpenMacro Macro(Guid id) => new(this, id);

    public IO<Option<string>> Icon(Guid imageId, bool darkMode) => Host.Map(file => Conversions.Present(file.GetSvg(imageId, darkMode))).OnMainThread;

    public IO<Unit> Save(Option<FilePath> copy = default) => Host.Bind(file => Calls.Accepted(() => copy.Match(Some: path => file.SaveAs(path.To()), None: file.Save))).OnMainThread;

    public IO<Unit> Close(bool prompt) => Host.Bind(file => Calls.Accepted(() => file.Close(prompt))).OnMainThread;

    internal static Fin<OpenToolbarFile> Of(ToolbarFile file) => FilePath.From(file.Path).Map(path => new OpenToolbarFile(file.Id, file.Name, path));

    internal IO<ToolbarFile> Host
        => IO.lift(() => OpenToolbars.DirectOpen(Path, Id).Match<Fin<ToolbarFile>>(
            Some: Fin.Succ, None: () => Fault.Of(File.Exists(Path.To()) ? RhinoReason.Unavailable : RhinoReason.Missing, (Id, Path)))).OnMainThread;

    private OpenContainer Container(ToolbarGroup group)
        => new(this, group.Id, group.Name, Session.Product.ToOption().Filter(product => product == Id)
            .Map(_ => ToolbarContainer.DockBarOf(group.Id)).Filter(Panels.DockBarIdInUse));
}

public sealed record OpenContainer(OpenToolbarFile File, Guid Id, string Name, Option<Guid> DockBar) {
    public PopUpTarget PopUp => new PopUpTarget.Container(Name);

    public IO<ContainerState> State(Option<RhinoDoc> doc = default) {
        return File.State.Bind(Opened).OnMainThread;

        IO<ContainerState> Opened(ToolbarResourceState fileState) => fileState switch {
            ToolbarResourceState.Closed => IO.pure<ContainerState>(new ContainerState.Closed()),
            ToolbarResourceState.Missing => IO.pure<ContainerState>(new ContainerState.Missing()),
            ToolbarResourceState.Open => File.Host.Bind(file => OpenToolbars.Groups(file).Find(group => group.Id == Id).Match(
                Some: Showing, None: static () => IO.pure<ContainerState>(new ContainerState.Missing()))),
        };

        IO<ContainerState> Showing(ToolbarGroup group)
            => group.Visible ? DockBar.Filter(Panels.DockBarIdInUse)
                .Map(bar => ReadTab(bar, doc)).IfNone(IO.pure(Option<Guid>.None))
                .Map<ContainerState>(static active => new ContainerState.Visible(active))
                : IO.pure<ContainerState>(new ContainerState.Hidden());
    }

    private static IO<Option<Guid>> ReadTab(Guid bar, Option<RhinoDoc> doc)
        => ToolbarCallbacks.ActiveTab(bar, doc).Map(static tab => Some(tab))
            | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined, RhinoReason.Unsupported), static _ => IO.pure(Option<Guid>.None));

    public Preference<bool> Visible => Preference.Of(Group.Map(static group => group.Visible).OnMainThread, shown => ApplyVisibility(shown, None));

    public IO<Unit> Show(bool visible, RhinoDoc doc) => CommandInvocation.OpenDocument(doc).Bind(open => ApplyVisibility(visible, Some(open)));

    public Preference<Guid> Active => Selection(IO.pure(Option<RhinoDoc>.None));

    public Preference<Guid> ActiveFor(RhinoDoc doc) => Selection(CommandInvocation.OpenDocument(doc).Map(Some));

    private Preference<Guid> Selection(IO<Option<RhinoDoc>> document) {
        IO<(Guid Bar, Option<RhinoDoc> Doc)> context = document.Bind(doc => Bar.Map(bar => (bar, doc)));
        return Preference.Of(
            context.Bind(static target => ToolbarCallbacks.ActiveTab(target.Bar, target.Doc)),
            selected => context.Bind(target => ToolbarCallbacks.SelectTab(target.Bar, selected, target.Doc)));
    }

    public IO<bool> Docked => Group.Map(static group => group.IsDocked).OnMainThread;

    private IO<Unit> ApplyVisibility(bool shown, Option<RhinoDoc> doc) {
        return Group.Bind(group => when(group.Visible != shown, Rebuilt(group)).As()).OnMainThread;

        IO<Unit> Rebuilt(ToolbarGroup target)
            => from siblings in File.Containers
               let bars = siblings.Filter(sibling => sibling.Id != Id).Choose(static sibling => sibling.DockBar.Filter(Panels.DockBarIdInUse))
               from tabs in bars.MapM(bar => ReadTab(bar, doc).Map(selected => (Bar: bar, Selected: selected)))
               let restore = tabs.Choose(entry => entry.Selected.Map(tab => ToolbarCallbacks.ActiveTab(entry.Bar, doc)
                   .Bind(current => current == tab ? unitIO : ToolbarCallbacks.SelectTab(entry.Bar, tab, doc))))
               from written in IO.lift(() => {
                   target.Visible = shown;
                   return Fault.Unless(target.Visible == shown, RhinoReason.Declined, (Id, shown));
               }).Ensuring(Calls.Each(restore))
               select unit;
    }

    private IO<Guid> Bar => IO.lift(() => DockBar.Filter(Panels.DockBarIdInUse).ToFin(Fault.Of(RhinoReason.Unavailable, Id))).OnMainThread;

    private IO<ToolbarGroup> Group
        => File.Host.Bind(opened => IO.lift(() => Conversions.Required(OpenToolbars.Groups(opened).Find(group => group.Id == Id), subject: (File.Id, Id)))).OnMainThread;
}

public sealed record WindowLayout(string Name) {
    public Option<Guid> Id { get; init; }
    public Option<WindowLayoutKind> Kind { get; init; }

    public static IO<Seq<WindowLayout>> All => ToolbarCallbacks.Layouts();

    public static IO<Seq<WindowLayout>> Installed(bool defaults)
        => All.Map(layouts => defaults ? layouts : layouts.Filter(static layout => layout.Kind == Some(WindowLayoutKind.Saved)).Strict());

    public static IO<WindowLayout> Find(Guid id)
        => All.Bind(layouts => IO.lift(Conversions.Required(layouts.Find(layout => layout.Id == Some(id)), subject: id)));

    public static IO<WindowLayout> Find(string name, Option<WindowLayoutKind> kind = default)
        => All.Bind(layouts => IO.lift(MatchByName(layouts, name, kind)));

    public static IO<Unit> Import(RhinoDoc doc, FilePath file)
        => CommandInvocation.OpenDocument(doc).Bind(open => ToolbarCallbacks.ImportLayout(open, file));

    public IO<Unit> Restore(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from layouts in All
           from target in IO.lift(Resolve(layouts))
           from restored in target.Kind == Some(WindowLayoutKind.Saved) && target.Shadowed(layouts)
               ? target.Id.Match(
                   Some: id => ToolbarCallbacks.RestoreLayoutById(open, id),
                   None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Repeated, target)))
               : ToolbarCallbacks.RestoreLayout(open, target.Name)
           select unit;

    public IO<Unit> Save(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from writable in IO.lift(Fault.Unless(Kind != Some(WindowLayoutKind.Default), RhinoReason.Declined, Name))
           from valid in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(Name), RhinoReason.Invalid, Name))
           from outcome in new Macro("SaveWindowLayout", [new MacroStep.Literal(new ScriptValue.Quoted(Name)), new MacroStep.Enter()]) {
               Entry = MacroEntry.Input,
               Scripted = true,
           }.Invoke(open)
           from result in IO.lift(outcome.RequireCompleted(Name))
           from succeeded in IO.lift(result.ToFin(Name))
           from saved in Installed(defaults: false)
           from completed in IO.lift(Fault.Unless(saved.Exists(layout => string.Equals(layout.Name, Name, StringComparison.OrdinalIgnoreCase)), RhinoReason.Unfinished, Name))
           select unit;

    public IO<Unit> Delete(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from writable in IO.lift(Fault.Unless(Kind != Some(WindowLayoutKind.Default), RhinoReason.Declined, Name))
           from layouts in All
           from target in IO.lift(Resolve(layouts))
           from removable in IO.lift(Fault.Unless(target.Kind != Some(WindowLayoutKind.Default), RhinoReason.Declined, target))
           from unshadowed in IO.lift(Fault.Unless(!target.Shadowed(layouts), RhinoReason.Unsupported, target))
           from deleted in ToolbarCallbacks.DeleteLayout(open, target.Name)
           select unit;

    private bool Shadowed(Seq<WindowLayout> layouts)
        => layouts.Exists(layout => layout.Kind == Some(WindowLayoutKind.Default) && StringComparer.OrdinalIgnoreCase.Equals(layout.Name, Name));

    private Fin<WindowLayout> Resolve(Seq<WindowLayout> layouts)
        => Id.Match(
            Some: id => Conversions.Required(layouts.Find(layout => layout.Id == Some(id)), subject: (id, Name)),
            None: () => MatchByName(layouts, Name, Kind));

    private static Fin<WindowLayout> MatchByName(Seq<WindowLayout> layouts, string name, Option<WindowLayoutKind> kind)
        => OpenToolbars.Sole(
            layouts.Filter(layout => StringComparer.OrdinalIgnoreCase.Equals(layout.Name, name) && kind.ForAll(wanted => layout.Kind == Some(wanted))),
            static layout => layout, (name, kind));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class OpenToolbars {
    public static IO<Seq<OpenToolbarFile>> All => IO.lift(static () => Files.Traverse(OpenToolbarFile.Of).As()).OnMainThread;

    public static Preference<bool> Sidebar { get; } = AppSettings.Setting(static () => ToolbarFileCollection.SidebarIsVisible, static shown => ToolbarFileCollection.SidebarIsVisible = shown);

    public static Preference<bool> RecentSidebar { get; } =
        AppSettings.Setting(static () => ToolbarFileCollection.MruSidebarIsVisible, static shown => ToolbarFileCollection.MruSidebarIsVisible = shown);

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
            ToolbarLocator.Path { File: var path } => Optional(RhinoApp.ToolbarFiles.FindByPath(path.To())).Match<Fin<ToolbarFile>>(
                Some: Fin.Succ, None: () => Fault.Of(File.Exists(path.To()) ? RhinoReason.Unavailable : RhinoReason.Missing, path)),
            ToolbarLocator.Id { File: var id } => FindById(id),
            ToolbarLocator.Name { Text: var text, IgnoringCase: var ignoring } => FindNamed(text, ignoring),
            ToolbarLocator.Own => Session.Product.Bind(static id => FindById(id).BindFail(error => OwnPath(id).Match(
                Succ: path => File.Exists(path.To()) ? Fault.Of(RhinoReason.Unavailable, (id, path)) : error,
                Fail: _ => error))),
        }).Bind(static found => IO.lift(OpenToolbarFile.Of(found))).OnMainThread;

    public static IO<OpenToolbarFile> Open(FilePath path)
        => IO.lift(() => Optional(RhinoApp.ToolbarFiles.FindByPath(path.To())).Match(
                Some: static opened => (Fin<ToolbarFile>)opened,
                None: () => Fault.Unless(File.Exists(path.To()), RhinoReason.Missing, path)
                    .Bind(_ => Optional(RhinoApp.ToolbarFiles.Open(path.To())).ToFin(Fault.Of(RhinoReason.Declined, path)))))
            .Bind(static opened => IO.lift(OpenToolbarFile.Of(opened))).OnMainThread;

    public static IO<OpenToolbarFile> OpenOwn
        => IO.lift(static () => Session.Product.Bind(OwnPath)).Bind(Open).OnMainThread;

    public static IO<Unit> RequestPopUp(RhinoDoc doc, PopUpTarget target, Option<System.Drawing.Point> at = default)
        => from open in CommandInvocation.OpenDocument(doc)
           from resolved in ToolbarCallbacks.ResolvePopUp(target)
           from shown in ToolbarCallbacks.PopUp(open, resolved, at)
           select unit;

    internal static Option<ToolbarFile> DirectOpen(FilePath path, Guid id)
        => Optional(RhinoApp.ToolbarFiles.FindByPath(path.To())).Filter(file => file.Id == id);

    internal static Seq<ToolbarFile> Files => Conversions.Rows(RhinoApp.ToolbarFiles);

    internal static Seq<ToolbarGroup> Groups(ToolbarFile file) => Conversions.Rows(toSeq(Range(0, file.GroupCount)).Map(file.GetGroup));

    internal static Seq<Toolbar> ToolbarsOf(ToolbarFile file) => Conversions.Rows(toSeq(Range(0, file.ToolbarCount)).Map(file.GetToolbar));

    internal static Fin<T> Sole<T>(Seq<T> matches, Func<T, object> described, object subject, Func<Option<T>>? fallback = null)
        => matches.Strict() switch {
            [] => (fallback?.Invoke() ?? Option<T>.None).ToFin(Fault.Of(RhinoReason.Missing, subject)),
            [var only] => only,
            var many => Fault.Of(RhinoReason.Repeated, (subject, many.Map(described).Strict())),
        };

    internal static StringComparer Comparing(bool ignoreCase) => ignoreCase ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;

    private static Fin<ToolbarFile> FindById(Guid id)
        => Sole(Files.Filter(held => held.Id == id), static file => file.Path, id);

    private static Fin<ToolbarFile> FindNamed(string text, bool ignoringCase)
        => Sole(Files.Filter(file => Comparing(ignoringCase).Equals(file.Name, text)),
            static file => (file.Id, file.Path), text, () => Optional(RhinoApp.ToolbarFiles.FindByName(text, ignoringCase)));

    private static Fin<FilePath> OwnPath(Guid id) => FilePath.From(Path.ChangeExtension(PlugIn.PathFromId(id), ".rui"));
}

// --- [CALLBACKS] -----------------------------------------------------------------------

internal static class ToolbarCallbacks {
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

    private sealed record Listed(Guid Id, string English, string Local) {
        public bool Names(string name) => StringComparer.OrdinalIgnoreCase.Equals(English, name) || StringComparer.OrdinalIgnoreCase.Equals(Local, name);

        public bool Ends(string name)
            => Seq(English, Local).Exists(text => StringComparer.OrdinalIgnoreCase.Equals(text[(text.LastIndexOf('.') + 1)..], name)) || Names(name);
    }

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
                        Kind = Some(index < core ? WindowLayoutKind.Default : WindowLayoutKind.Saved),
                    }).Strict())
                    : None)
            | @catch(static error => !error.Is(Errors.Cancelled) && error.Only(RhinoReason.Declined, RhinoReason.Missing), static _ =>
                from saved in LayoutNames(defaults: false)
                from all in LayoutNames(defaults: true)
                let builtIn = all.Take(int.Max(0, all.Count - saved.Count)).Map(static name => new WindowLayout(name) { Kind = Some(WindowLayoutKind.Default) })
                let stored = saved.Map(static name => new WindowLayout(name) { Kind = Some(WindowLayoutKind.Saved) })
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

    internal static IO<string> ResolvePopUp(PopUpTarget target)
        => Listing(target is PopUpTarget.Container).Bind(listed => IO.lift(OpenToolbars.Sole(
            listed.Filter(row => target switch {
                PopUpTarget.Container { Name: var name } => row.Names(name),
                PopUpTarget.Toolbar { Name: var name, File: var file } => file.Match(Some: alias => row.Names($"{alias}.{name}"), None: () => row.Ends(name)),
            }), static row => row, target).Map(row => target is PopUpTarget.Container ? "$container$" + row.Local : row.Local)));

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
