using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Controls;
using Rhino.UI.Forms;
using SuperLinq;
using Wacton.Unicolour;
using static Rhino.UI.Dialogs;
using static Rhino.UI.EtoExtensions;

namespace Rasm.RhinoCommon.UI;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Picked<T>(T Value, string Name) where T : notnull {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StockDialog {

    // --- [MESSAGES]

    public static IO<Rhino.UI.ShowMessageResult> Message(
        string title, string text, Option<RhinoDoc> owner = default,
        Rhino.UI.ShowMessageButton buttons = Rhino.UI.ShowMessageButton.OK, Rhino.UI.ShowMessageIcon icon = Rhino.UI.ShowMessageIcon.None,
        Rhino.UI.ShowMessageDefaultButton start = Rhino.UI.ShowMessageDefaultButton.Button1, Rhino.UI.ShowMessageOptions options = default,
        Rhino.UI.ShowMessageMode mode = Rhino.UI.ShowMessageMode.ApplicationModal)
        => Asked(IO.lift(() => ShowMessage(Parent(owner), Local(text), Local(title), buttons, icon, start, options, mode)));

    public static IO<Unit> TextWindow(string title, string text) => Asked(IO.lift(() => ShowTextDialog(text, Local(title))));

    public static IO<Unit> About(bool forced = false) => Asked(IO.lift(() => ShowAboutDialog(forced)));

    public static IO<Unit> Sun(Rhino.Render.Sun sun) => Asked(Answered(() => Conversions.Present(ShowSunDialog(sun), unit)));

    public static IO<Unit> Menu(Seq<Seq<CommandItem<IO<Unit>>>> items, System.Drawing.Point at, Option<RhinoDoc> doc = default)
        => Asked(
            from rows in toSeq(SuperEnumerable.TraverseDepthFirst(new MenuEntry<IO<Unit>>(default, default, None, MenuEntry.Projected(Guid.Empty, items)), static entry => entry.Children))
                .Tail.Filter(static entry => entry.Children.IsEmpty).MapM(entry => entry.Item.Match(
                    Some: item => item.Read(doc).Map(state => (
                        item.Presentation.Text,
                        Mode: (state.Marked.IfNone(noneValue: false) ? 2 : 0) + (state.Enabled ? 0 : 1),
                        Run: item.Action.Filter(_ => state.Enabled))),
                    None: static () => IO.pure((Text: "", Mode: 0, Run: Option<IO<Unit>>.None))))
            from chosen in Answered(() => rows.At(ShowContextMenu(rows.Map(static row => row.Text), at, rows.Map(static row => row.Mode))).Bind(static row => row.Run))
            from ran in chosen
            select unit);

    // --- [FILES]

    public static IO<FilePath> File(
        string title, FileRules rules, Option<RhinoDoc> owner = default, Option<FilePath> initial = default, Option<FolderPath> folder = default)
        => Asked(Browsed(title, rules, owner, initial, folder, several: false)).Bind(static paths => IO.lift(paths.Head.ToFin(Errors.Cancelled)));

    public static IO<Seq<FilePath>> Files(string title, FileRules rules, Option<RhinoDoc> owner = default, Option<FolderPath> folder = default)
        => Asked(Browsed(title, rules, owner, None, folder, several: true));

    public static IO<FolderPath> Folder(string title, Option<RhinoDoc> owner = default, Option<FolderPath> initial = default)
        => File(title, new FileRules(FileChoice.Folder), owner, folder: initial).Bind(static path => IO.lift(FolderPath.From(path.To())));

    private static IO<Seq<FilePath>> Browsed(
        string title, FileRules rules, Option<RhinoDoc> owner, Option<FilePath> initial, Option<FolderPath> folder, bool several)
        => (from kinds in IO.lift(() => rules.Kinds.Traverse(static kind => kind.Extensions.Traverse(FileExtension.From).As()
                .Map(extensions => new FileTypeRow(None, kind.Name, extensions))).As())
            from dialog in use(() => rules.Choice.Switch(
                (Title: Local(title), MultiSelect: several, Initial: Conversions.Unset(initial.Map(static path => path.To())), Folder: folder),
                open: static CommonDialog (state) => new OpenFileDialog { Title = state.Title, MultiSelect = state.MultiSelect, FileName = state.Initial },
                save: static CommonDialog (state) => new SaveFileDialog { Title = state.Title, FileName = state.Initial },
                folder: static CommonDialog (state) => new SelectFolderDialog { Title = state.Title, Directory = state.Folder.Map(static path => path.To()).IfNone(state.Initial) }))
            from configured in IO.lift(() => Optional(dialog as FileDialog).Iter(picker => {
                folder.Iter(path => picker.Directory = new Uri(path.To()));
                kinds.Iter(kind => picker.Filters.Add(new FileFilter(kind.Description, [.. kind.Extensions.Map(static extension => extension.To())])));
            }))
            from chosen in Answered(() => dialog.ShowDialog(Parent(owner)) is DialogResult.Ok ? dialog switch {
                OpenFileDialog open => Some(toSeq(open.Filenames).Strict()),
                SaveFileDialog save => Optional(save.FileName).Map(static path => Seq(path)),
                SelectFolderDialog picked => Optional(picked.Directory).Map(static path => Seq(path)),
                _ => None,
            } : None)
            from paths in IO.lift(() => chosen.Traverse(FilePath.From).As())
            from accepted in IO.lift(() => paths.Traverse(path => Fault.Unless(
                rules.Choice == FileChoice.Folder || kinds.IsEmpty || kinds.Exists(kind => kind.Accepts(path)), RhinoReason.Mismatched, path.To()).Map(_ => path)).As())
            select accepted).Bracket();

    // --- [VALUES]

    public static IO<Unicolour> Color(
        string title, Option<RhinoDoc> owner = default, Option<Unicolour> initial = default, bool alpha = false, bool buttonColors = false,
        Option<Rhino.UI.NamedColorList> palette = default, Func<Unicolour, IO<Unit>>? preview = null)
        => Asked(Answered(() => {
            Color4f held = initial.Map(static color => color.ToColor4f()).IfNone(Color4f.White);
            System.Drawing.Color plain = held.AsSystemColor();
            return alpha || preview is not null
                ? Conversions.Present(ShowColorDialog(Parent(owner), ref held, alpha, palette.ValueUnsafe(),
                    Optional(preview).Map(write => new OnColorChangedEvent(shown => ignore(Session.Run(write(shown.ToUnicolour()))))).ValueUnsafe()), held)
                : Conversions.Present(ShowColorDialog(ref plain, buttonColors, Local(title), palette.ValueUnsafe()), new Color4f(plain));
        })).Map(static color => color.ToUnicolour());

    public static IO<(double Min, double Max)> Range(string title, RhinoDoc doc, Option<(double Min, double Max)> initial = default, bool minimum = true, bool maximum = true)
        => Asked(
            from units in DocumentUnits.Read(doc)
            let start = initial.IfNone((Min: 0d, Max: 1d))
            from chosen in use(() => new RangeDialog(start.Min, start.Max, units.Precision, units.Precision, minimum, maximum) { Title = Local(title) })
                .Bind(dialog => Presented(dialog, Some(doc)).Bind(ok => IO.lift(Conversions.Present(ok, (dialog.Min, dialog.Max)).ToFin(Errors.Cancelled))))
                .Bracket()
            select chosen);

    public static IO<string> Text(string title, TextRules rules, Option<RhinoDoc> owner = default, string initial = "", Option<string> message = default)
        => Asked(
            from valid in IO.lift(() => Fault.Unless(!rules.Secret || rules.Lines is 1, RhinoReason.Unsupported, rules.Lines))
            from typed in rules.Secret
                ? Password(title, rules.Length, owner, initial, message)
                : Answered(() => ShowEditBox(Local(title), Said(message), initial, rules.Lines > 1, out string value) ? Optional(value) : None)
            from length in IO.lift(() => Fault.Unless(rules.Length.ForAll(limit => typed.Length <= limit), RhinoReason.Mismatched, rules.Length))
            select typed);

    private static IO<string> Password(string title, Option<int> length, Option<RhinoDoc> owner, string initial, Option<string> message)
        => (from field in use(() => new PasswordBox { Text = initial })
            from caption in use(() => new Label { Text = Said(message), Visible = message.IsSome })
            from content in use(() => new StackLayout { Items = { caption, field } })
            from accepted in Views.Windows.Commanded(owner, Local(title), IO.pure(new Mounted(content)), configure: dialog => IO.lift(() => {
                length.Iter(maximum => field.MaxLength = maximum);
                dialog.FocusDefaultButtonOnLoad = false;
            }))
            select field.Text).Bracket();

    public static IO<T> Number<T>(string title, Scale scale, Option<RhinoDoc> owner = default, Option<T> initial = default, Option<string> message = default) where T : notnull
        => Asked(
            from length in IO.lift(() => owner.Map(static doc => Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).IfNone(LengthUnit.Meters))
            from accepted in Answered(() => {
                Notation notation = scale.Notation;
                double start = notation.Shown(initial.Bind(Domain.Number).IfNone(() => double.Clamp(0d, scale.Low, scale.High)), length);
                string caption = notation.Symbol(length).Fold(Said(message), static (said, label) => $"{said} ({label})");
                return ShowNumberBox(Local(title), caption, ref start, notation.Shown(scale.Low, length), notation.Shown(scale.High, length))
                    ? Some(notation.Based(start, length))
                    : None;
            })
            from value in IO.lift(() => Domain.Numbered(initial, accepted).IfNone(() => Fault.Of(RhinoReason.Mismatched, typeof(T))))
            select value);

    public static IO<T> Choice<T>(
        string title, Seq<T> items, Option<RhinoDoc> owner = default, Option<T> initial = default, Option<string> message = default, bool menu = false) where T : notnull
        => Asked(Answered(() => {
            Seq<Picked<T>> rows = Named(items);
            return menu && toSeq(rows.DistinctBy(static row => row.Name, StringComparer.Ordinal)).Count == rows.Count
                ? Optional(ShowComboListBox(Local(title), Said(message), rows.Map(static row => row.Name).ToArray()))
                    .Bind(name => rows.Find(row => StringComparer.Ordinal.Equals(row.Name, name))).Map(static row => row.Value)
                : ShowListBox(Local(title), Said(message), rows.ToArray(), initial.Bind(value => rows.Find(row => System.Collections.Generic.EqualityComparer<T>.Default.Equals(row.Value, value)))
                    .ValueUnsafe()) is Picked<T> selected ? Some(selected.Value) : None;
        }));

    public static IO<Seq<T>> Several<T>(
        string title, Seq<T> items, Option<RhinoDoc> owner = default, Seq<T> initial = default, Option<string> message = default, bool checkBoxes = false) where T : notnull
        => Asked(IO.lift(() => Named(items)).Bind(rows => {
            Seq<bool> held = rows.Map(row => initial.Exists(value => System.Collections.Generic.EqualityComparer<T>.Default.Equals(row.Value, value))).Strict();
            string[] names = [.. rows.Map(static row => row.Name)];
            IO<Seq<bool>> picks = checkBoxes || names.Distinct(StringComparer.Ordinal).Count() != names.Length
                ? Answered(() => Optional(ShowCheckListBox(Local(title), Said(message), names, [.. held]))).Map(static states => toSeq(states))
                : Answered(() => Optional(ShowMultiListBox(Local(title), Said(message), names, [.. rows.Zip(held).Filter(static pair => pair.Second).Map(static pair => pair.First.Name)])))
                    .Map(picked => rows.Map(row => picked.Contains(row.Name, StringComparer.Ordinal)));
            return picks.Map(chosen => rows.Zip(chosen).Filter(static pair => pair.Second).Map(static pair => pair.First.Value).Strict());
        }));

    public static IO<T> Fields<T>(string title, Seq<Property<T, string>> fields, T initial, Option<RhinoDoc> owner = default, Option<string> message = default) where T : notnull
        => Asked(
            from values in Modal(owner, () => new PropertyListBoxDialog(Local(title), Said(message),
                fields.Map(static field => field.Name).ToArray(), [.. fields.Map(field => Conversions.Unset(field.Read(initial)))]), static dialog => dialog.Values)
            from valid in IO.lift(() => Fault.Unless(values.Length == fields.Count, RhinoReason.Mismatched, (values.Length, fields.Count)))
            from written in fields.Zip(toSeq(values)).FoldM(initial, static IO<T> (T state, (Property<T, string> First, string Second) pair) =>
                IO.lift(() => pair.First.Written(state, pair.Second)))
            select written);

    public static IO<T> Form<T>(
        string title, T initial, TimeProvider clock, Seq<Group<T>> groups = default, Option<RhinoDoc> owner = default,
        Option<Preference<bool>> suppression = default, Func<T, IO<Unit>>? preview = null) where T : notnull
        => Asked(Suppressing(suppression, initial, box =>
            from source in IO.lift(() => StateSource.Held(initial))
            let scope = new RowScope(typeof(T), owner, new CommitMode.Immediate())
            let previewing = Optional(preview).Traverse(show =>
                HostEvent.Of(source.Changed).Within(_ => source.Read.Bind(held => held.Head.Traverse(show).As()).Map(static _ => unit))).As().Map(static _ => unit)
            from accepted in Views.Windows.Commanded(owner, Local(title), HostedView.Stacked([groups.In(clock, _ => source)], scope)
                .Map(mounted => mounted with { Listen = mounted.Listen >> previewing }), box)
            from held in source.Read
            from result in IO.lift(held.Head.ToFin(Errors.Cancelled))
            select result));

    public static IO<T> Value<T>(
        string title, Domain<T> domain, TimeProvider clock, Option<RhinoDoc> owner = default, Option<T> initial = default, Option<string> message = default) where T : notnull
        => domain switch {
            Domain<T>.Offered { Items: var items } => Choice(title, items, owner, initial, message),
            Domain<T>.Measured { Scale: var scale } => Number(title, scale, owner, initial, message),
            Domain<T>.File { Rules: var rules } when File(title, rules, owner, Cast<T, FilePath>(initial)) is IO<T> file => file,
            Domain<T>.File { Rules: var rules } when Files(title, rules, owner) is IO<T> files => files,
            Domain<T>.File { Rules: var rules } when File(title, rules, owner, Cast<T, string>(initial).Bind(static text => FilePath.From(text).ToOption()))
                .Map(static path => path.To()) is IO<T> path => path,
            Domain<T>.Text { Rules: var rules } when Text(title, rules, owner, Conversions.Unset(Cast<T, string>(initial)), message) is IO<T> text => text,
            Domain<T>.File or Domain<T>.Text or Domain<T>.Any => Shaped(title, clock, owner, initial, message),
        };

    private static IO<T> Shaped<T>(string title, TimeProvider clock, Option<RhinoDoc> owner, Option<T> initial, Option<string> message) where T : notnull {
        IO<T> start = IO.lift(() => initial.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))));
        IO<T> form = start.Bind(held => Form(title, held, clock, owner: owner));
        return StateShape.Of<T>() switch {
            StateShape.Choice { Items: var items } => Choice(title, toSeq(items.Map(static item => item.Item).OfType<T>()), owner, initial, message),
            StateShape.Sequence { Element: StateShape.Choice { Items: var items } element, Set: true }
                => element.Read(new Listing<T>(items.Map(static item => item.Item), form, (title, owner, initial, message))),
            StateShape.Record { Members: var members } when members.ForAll(static member => member.Shape.Type == typeof(string))
                => start.Bind(held => Fields(title, toSeq(Property.Derived<T>().OfType<Property<T, string>>()), held, owner, message)),
            StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => form,
        };
    }

    private sealed record Listing<T>(Seq<object> Items, IO<T> Form, (string Title, Option<RhinoDoc> Owner, Option<T> Initial, Option<string> Message) Shown)
        : IShapeReader<IO<T>> where T : notnull {
        public IO<T> Read<TItem>() where TItem : notnull
            => Several(Shown.Title, toSeq(Items.OfType<TItem>()), Shown.Owner, Cast<T, HashSet<TItem>>(Shown.Initial).Map(static held => toSeq(held)).IfNone([]), Shown.Message)
                .Map(static picked => toHashSet(picked)) is IO<T> typed ? typed : Form;
    }

    private static Option<TOut> Cast<T, TOut>(Option<T> value) where TOut : notnull => value.Bind(static held => held is TOut typed ? Some(typed) : None);

    private static Seq<Picked<T>> Named<T>(Seq<T> items) where T : notnull => items.Map(static item => new Picked<T>(item, Item.Named(unit, item).Name)).Strict();

    // --- [TABLES]

    public static IO<(ComponentRef<Layer> Layer, bool MadeCurrent)> Layer(
        string title, RhinoDoc doc, Option<ComponentRef<Layer>> initial = default, bool offersNew = true, Option<bool> setsCurrent = default)
        => Asked(initial.Match(
                Some: layer => Layers.Table.Find(doc, layer).Map(static found => found.Index),
                None: () => IO.lift(() => doc.Layers.CurrentLayerIndex))
            .Bind(start => Answered(() => {
                int index = start;
                bool current = setsCurrent.IfNone(noneValue: false);
                return ShowSelectLayerDialog(ref index, Local(title), offersNew, setsCurrent.IsSome, ref current)
                    ? Some((Layer: new ComponentRef<Layer>(index), MadeCurrent: current))
                    : None;
            })));

    public static IO<Seq<ComponentRef<Layer>>> SeveralLayers(string title, RhinoDoc doc, Seq<ComponentRef<Layer>> initial = default, bool offersNew = true)
        => Asked(initial.MapM(layer => Layers.Table.Find(doc, layer).Map(static found => found.Index)).Bind(indices =>
            Answered(() => ShowSelectMultipleLayersDialog(indices, Local(title), offersNew, out int[] selected)
                ? Some(toSeq(selected).Map(static index => new ComponentRef<Layer>(index)).Strict())
                : None)));

    public static IO<Unit> LayerMaterial(RhinoDoc doc, Seq<ComponentRef<Layer>> layers)
        => Asked(layers.MapM(layer => Layers.Table.Find(doc, layer).Map(static found => found.Index))
            .Bind(indices => Answered(() => Conversions.Present(ShowLayerMaterialDialog(doc, indices), unit))));

    public static IO<LinetypeRef> Linetype(
        string title, RhinoDoc doc, Option<LinetypeRef> initial = default, Option<string> message = default, bool offersByLayer = true)
        => Asked(initial.Match(Some: linetype => linetype.Resolve(doc), None: () => IO.lift(() => doc.Linetypes.CurrentLinetypeIndex))
            .Bind(start => message.IsSome
                ? Answered(() => Conversions.Present(ShowLineTypes(
                    Local(title), Said(message), doc, Conversions.Unset(Optional(doc.Linetypes.FindIndex(start)).Map(static row => row.Id)))))
                    .Map(static LinetypeRef (id) => new ComponentRef<Linetype>(id))
                : Answered(() => {
                    int index = start;
                    return ShowSelectLinetypeDialog(ref index, offersByLayer) ? LinetypeRef.FromHost(index) : None;
                })));

    public static IO<PlotWeight> PlotWeight(string title, Option<RhinoDoc> owner = default, Option<PlotWeight> initial = default, Option<string> message = default)
        => Asked(Modal(owner, () => new PrintWidthDialog(Local(title), Said(message), initial.IfNone(Documents.Tables.PlotWeight.Default).ToHost()),
            static dialog => Documents.Tables.PlotWeight.FromHost(dialog.SelectedWidth)));

    public static IO<ColorListEntry> Palette(ColorList palette, Option<RhinoDoc> owner = default, Option<Eto.Drawing.Color> initial = default, bool alpha = false)
        => Asked(use(() => new ColorListDialog { ColorList = palette, Color = initial.IfNone(Eto.Drawing.Colors.White), AllowAlpha = alpha })
            .Bind(dialog => Answered(() => dialog.ShowDialog(Parent(owner)) is DialogResult.Ok ? Optional(dialog.SelectedEntry) : None))
            .Bracket());

    // --- [WINDOWS]

    private static IO<T> Asked<T>(IO<T> dialog) => (Attended >> dialog).OnMainThread;

    private static string Local(string text) => LocalText.Of(text).Local;

    private static string Said(Option<string> message) => Conversions.Unset(message.Map(Local));

    public static IO<Unit> Attended => IO.lift(static () => guard(!RhinoApp.IsRunningUnattended, Errors.Cancelled).ToFin());

    internal static Window Parent(Option<RhinoDoc> owner) => owner.Bind(static doc => Optional(Rhino.UI.RhinoEtoApp.MainWindowForDocument(doc))).IfNone(static () => Rhino.UI.RhinoEtoApp.MainWindow);

    internal static IO<T> Presented<T>(Dialog<T> dialog, Option<RhinoDoc> owner)
        => IO.lift(() => owner.Match(
            Some: doc => dialog.ShowSemiModal(doc, Parent(owner)),
            None: () => dialog.ShowModal(Parent(owner))));

    internal static IO<T> Modal<TDialog, T>(Option<RhinoDoc> owner, Func<TDialog> create, Func<TDialog, T> read) where TDialog : Dialog<bool>
        => use(create).Bind(dialog => Answered(() => dialog.ShowModal(Parent(owner)) ? Some(read(dialog)) : None)).Bracket();

    internal static IO<T> Answered<T>(Func<Option<T>> show) => IO.lift(() => show().ToFin(Errors.Cancelled));

    internal static IO<T> Suppressing<T>(Option<Preference<bool>> suppression, T suppressed, Func<Option<CheckBox>, IO<T>> show) where T : notnull
        => suppression.Match(
            Some: shows => shows.Read.Bind(showing => iff(showing,
                from box in use(static () => new CheckBox { Text = Local("Do not show again") })
                from answer in show(Some(box))
                from kept in when(box.Checked is true, shows.Write(value: false)).As()
                select answer,
                IO.pure(suppressed)).As()),
            None: () => show(None)).Bracket();
}
