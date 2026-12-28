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

public readonly union ToolbarLocator(Guid, FilePath, string);

public enum ToolbarState {
    Open,
    Closed,
    Missing,
}

[SmartEnum]
public sealed partial class WindowLayoutKind {
    public static readonly WindowLayoutKind Default = new();
    public static readonly WindowLayoutKind Saved = new();
}

public enum RuiFileChange {
    Opened,
    Closed,
    MacroAdded,
    MacroDeleted,
    MacroModified,
}

public sealed record RuiFileEvent(Guid File, RuiFileChange Change, Option<Guid> Macro);

public sealed record OpenToolbar(OpenToolbarFile File, Guid Id, string Name) {
    public IO<ToolbarState> State => File.Resource(file => OpenToolbars.ToolbarsOf(file).Exists(toolbar => toolbar.Id == Id));

    public IO<Unit> PopUp(RhinoDoc doc, Option<System.Drawing.Point> at = default) => OpenToolbars.PopUp(doc, $"{File.Name}.{Name}", at: at);
}

public sealed record OpenToolbarFile(Guid Id, string Name, FilePath Path) {
    public IO<ToolbarState> State => Resource(static _ => true);

    internal IO<ToolbarState> Resource(Func<ToolbarFile, bool> exists)
        => IO.lift(() => OpenToolbars.DirectOpen(Path, Id).Match(
            Some: file => exists(file) ? ToolbarState.Open : ToolbarState.Missing,
            None: () => File.Exists(Path.To()) ? ToolbarState.Closed : ToolbarState.Missing)).OnMainThread;

    public HostEvent<RuiFileEvent> Changed(Option<Guid> macro = default)
        => OpenToolbars.Changed.Choose(raised => Conversions.Present(
            raised.File == Id && (macro.IsNone || raised.Macro.IsNone || macro == raised.Macro), raised));

    public IO<Seq<OpenContainer>> Containers => Read(file => Fin.Succ(OpenToolbars.Groups(file).Map(Opened).Strict()));

    public IO<Seq<OpenToolbar>> Toolbars => Read(file => Fin.Succ(OpenToolbars.ToolbarsOf(file).Map(Opened).Strict()));

    public IO<OpenContainer> Container(Guid id)
        => Read(file => Conversions.Required(OpenToolbars.Groups(file).Find(group => group.Id == id), subject: (Id, id)).Map(Opened));

    public IO<OpenContainer> Container(string name, bool ignoreCase = false)
        => Read(file => OpenToolbars.Sole(
            OpenToolbars.Groups(file).Filter(group => OpenToolbars.Comparing(ignoreCase).Equals(group.Name, name)),
            static group => (group.Id, group.Name), (Id, name), () => ignoreCase ? None : Optional(file.GetGroup(name))).Map(Opened));

    public IO<OpenToolbar> Toolbar(Guid id)
        => Read(file => Conversions.Required(OpenToolbars.ToolbarsOf(file).Find(toolbar => toolbar.Id == id), subject: (Id, id)).Map(Opened));

    public IO<OpenToolbar> Toolbar(string name, bool ignoreCase = false)
        => Read(file => OpenToolbars.Sole(
            OpenToolbars.ToolbarsOf(file).Filter(toolbar => OpenToolbars.Comparing(ignoreCase).Equals(toolbar.Name, name)),
            static toolbar => (toolbar.Id, toolbar.Name), (Id, name)).Map(Opened));

    public IO<Option<string>> Icon(Guid imageId, bool darkMode) => Read(file => Fin.Succ(Conversions.Present(file.GetSvg(imageId, darkMode))));

    public IO<Unit> Save(Option<FilePath> copy = default) => Host.Bind(file => Calls.Accepted(() => copy.Match(Some: path => file.SaveAs(path.To()), None: file.Save))).OnMainThread;

    public IO<Unit> Close(bool prompt) => Host.Bind(file => Calls.Accepted(() => file.Close(prompt))).OnMainThread;

    internal static Fin<OpenToolbarFile> Of(ToolbarFile file) => FilePath.From(file.Path).Map(path => new OpenToolbarFile(file.Id, file.Name, path));

    internal IO<T> Read<T>(Func<ToolbarFile, Fin<T>> read) => Host.Bind(file => IO.lift(() => read(file))).OnMainThread;

    private IO<ToolbarFile> Host
        => IO.lift(() => OpenToolbars.DirectOpen(Path, Id).Match(
            Some: Fin.Succ, None: () => Fault.Of(File.Exists(Path.To()) ? RhinoReason.Unavailable : RhinoReason.Missing, (Id, Path)))).OnMainThread;

    private OpenToolbar Opened(Toolbar toolbar) => new(this, toolbar.Id, toolbar.Name);

    private OpenContainer Opened(ToolbarGroup group)
        => new(this, group.Id, group.Name, Session.Product.ToOption().Filter(product => product == Id)
            .Map(_ => ToolbarContainer.DockBarOf(group.Id)).Filter(Panels.DockBarIdInUse));
}

public sealed record OpenContainer(OpenToolbarFile File, Guid Id, string Name, Option<Guid> DockBar) {
    public IO<ToolbarState> State => File.Resource(file => OpenToolbars.Groups(file).Exists(group => group.Id == Id));

    public IO<bool> Docked => Group.Map(static group => group.IsDocked).OnMainThread;

    public IO<Unit> PopUp(RhinoDoc doc, Option<System.Drawing.Point> at = default) => OpenToolbars.PopUp(doc, Name, container: true, at);

    public Preference<bool> Visible(Option<RhinoDoc> doc = default)
        => Preference.Of(Group.Map(static group => group.Visible).OnMainThread, shown => Live(doc).Bind(open => ApplyVisibility(shown, open)));

    public Preference<Guid> ActiveTab(Option<RhinoDoc> doc = default) {
        IO<(Guid Bar, Option<RhinoDoc> Doc)> context = Live(doc).Bind(open => Bar.Map(bar => (bar, open)));
        return Preference.Of(
            context.Bind(static target => ToolbarCallbacks.ActiveTab(target.Bar, target.Doc)),
            selected => context.Bind(target => ToolbarCallbacks.SelectTab(target.Bar, selected, target.Doc)));
    }

    private static IO<Option<RhinoDoc>> Live(Option<RhinoDoc> doc) => doc.Traverse(held => CommandInvocation.OpenDocument(held)).As();

    private static IO<Option<Guid>> ReadTab(Guid bar, Option<RhinoDoc> doc)
        => ToolbarCallbacks.ActiveTab(bar, doc).Map(static tab => Some(tab))
            | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined, RhinoReason.Unsupported), static _ => IO.pure(Option<Guid>.None));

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
        => File.Read(opened => Conversions.Required(OpenToolbars.Groups(opened).Find(group => group.Id == Id), subject: (File.Id, Id)));
}

public sealed record WindowLayout(string Name) {
    public Option<Guid> Id { get; init; }
    public Option<WindowLayoutKind> Kind { get; init; }

    public static IO<Seq<WindowLayout>> Installed(Option<WindowLayoutKind> kind = default)
        => ToolbarCallbacks.Layouts().Map(layouts => layouts.Filter(layout => kind.IsNone || layout.Kind == kind).Strict());

    public static IO<WindowLayout> Find(Guid id)
        => Installed().Bind(layouts => IO.lift(Conversions.Required(layouts.Find(layout => layout.Id == Some(id)), subject: id)));

    public static IO<WindowLayout> Find(string name, Option<WindowLayoutKind> kind = default)
        => Installed().Bind(layouts => IO.lift(MatchByName(layouts, name, kind)));

    public static IO<Unit> Import(RhinoDoc doc, FilePath file)
        => CommandInvocation.OpenDocument(doc).Bind(open => ToolbarCallbacks.ImportLayout(open, file));

    public IO<Unit> Restore(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from layouts in Installed()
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
           from written in new Macro("SaveWindowLayout", [Name, ScriptWord.Enter]) { Entry = MacroEntry.Input, Scripted = true }.Completed(open)
           from saved in Installed(WindowLayoutKind.Saved)
           from completed in IO.lift(Fault.Unless(saved.Exists(layout => string.Equals(layout.Name, Name, StringComparison.OrdinalIgnoreCase)), RhinoReason.Unfinished, Name))
           select unit;

    public IO<Unit> Delete(RhinoDoc doc)
        => from open in CommandInvocation.OpenDocument(doc)
           from writable in IO.lift(Fault.Unless(Kind != Some(WindowLayoutKind.Default), RhinoReason.Declined, Name))
           from layouts in Installed()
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

    public static IO<OpenToolbarFile> Find(ToolbarLocator file, bool ignoreCase = true)
        => IO.lift(Fin<ToolbarFile> () => file switch {
            Guid id => Sole(Files.Filter(held => held.Id == id), static held => held.Path, id),
            FilePath path => Optional(RhinoApp.ToolbarFiles.FindByPath(path.To())).Match(
                Some: Fin.Succ, None: () => Fault.Of(File.Exists(path.To()) ? RhinoReason.Unavailable : RhinoReason.Missing, path)),
            string name => Sole(Files.Filter(held => Comparing(ignoreCase).Equals(held.Name, name)),
                static held => (held.Id, held.Path), name, () => Optional(RhinoApp.ToolbarFiles.FindByName(name, ignoreCase))),
            null => Fault.Of(RhinoReason.Missing, nameof(file)),
        }).Bind(static found => IO.lift(OpenToolbarFile.Of(found))).OnMainThread;

    public static IO<OpenToolbarFile> Own(bool open = false)
        => IO.lift(static () => Session.Product).Bind(id =>
            Find(id) | @catch(static error => error.HasReason(RhinoReason.Missing), error =>
                IO.lift(() => OwnPath(id).MapFail(_ => error)).Bind(path => (File.Exists(path.To()), open) switch {
                    (true, true) => Open(path),
                    (true, false) => IO.fail<OpenToolbarFile>(Fault.Of(RhinoReason.Unavailable, (id, path))),
                    (false, _) => IO.fail<OpenToolbarFile>(error),
                }))).OnMainThread;

    public static IO<OpenToolbarFile> Open(FilePath path)
        => IO.lift(() => Optional(RhinoApp.ToolbarFiles.FindByPath(path.To())).Match(
                Some: static opened => (Fin<ToolbarFile>)opened,
                None: () => Fault.Unless(File.Exists(path.To()), RhinoReason.Missing, path)
                    .Bind(_ => Optional(RhinoApp.ToolbarFiles.Open(path.To())).ToFin(Fault.Of(RhinoReason.Declined, path)))))
            .Bind(static opened => IO.lift(OpenToolbarFile.Of(opened))).OnMainThread;

    public static IO<Unit> PopUp(RhinoDoc doc, string name, bool container = false, Option<System.Drawing.Point> at = default)
        => from open in CommandInvocation.OpenDocument(doc)
           from resolved in ToolbarCallbacks.ResolvePopUp(name, container)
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

    private static Fin<FilePath> OwnPath(Guid id) => FilePath.From(Path.ChangeExtension(PlugIn.PathFromId(id), ".rui"));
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

    internal static IO<string> ResolvePopUp(string name, bool container)
        => Listing(container).Bind(listed => IO.lift(OpenToolbars.Sole(
            listed.Filter(row => row.Names(name) || (!container && row.Ends(name))), static row => row, (name, container))
            .Map(row => container ? "$container$" + row.Local : row.Local)));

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
