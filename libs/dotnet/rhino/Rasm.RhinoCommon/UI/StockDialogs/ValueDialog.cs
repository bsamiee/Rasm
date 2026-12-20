using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Pickers;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Interfaces;
using Rhino;
using Rhino.Display;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Forms;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ValueKind<T> where T : notnull {
    public sealed record File(FileRules Rules, Func<T, Option<FilePath>> Current, Func<Seq<FilePath>, Fin<T>> Made) : ValueKind<T> {
        public bool MultiSelect { get; init; }
        public Option<FolderPath> InitialFolder { get; init; }
    }

    public sealed record Range(Func<T, DocumentUnits, (double Min, double Max)> Read, Func<(double Min, double Max), DocumentUnits, T> Made) : ValueKind<T> {
        public (bool Min, bool Max) Ends { get; init; } = (true, true);
    }

    public sealed record Color(Func<T, Color4f> Read, Func<Color4f, T> Made) : ValueKind<T> {
        public Option<NamedColorList> Palette { get; init; }
        public bool AllowAlpha { get; init; } = true;
    }

    public sealed record Text(TextRules Rules, Func<T, string> Read, Func<string, Fin<T>> Made) : ValueKind<T>;

    public sealed record Choice(Seq<T> Items) : ValueKind<T>;

    public sealed record List(Seq<string> Names, Func<T, Seq<bool>> Held, Func<Seq<bool>, T> Made) : ValueKind<T>;

    public sealed record Number(Scale Scale) : ValueKind<T>;

    public sealed record Fields(Seq<Property<T, string>> Properties) : ValueKind<T>;

    public sealed record State(TimeProvider Clock) : ValueKind<T> {
        public Seq<Group<T>> Groups { get; init; }
        public Option<Preference<bool>> Suppression { get; init; }
    }
}

public sealed record ValueDialog<T>(LocalizeStringPair Title, ValueKind<T> Kind) : StockDialog<T> where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<LocalizeStringPair> Message { get; init; }
    public Option<T> Initial { get; init; }
    public Option<Func<T, IO<Unit>>> Preview { get; init; }

    private string Said => Conversions.Unset(Message.Map(static said => said.Local));

    // --- [SHAPES]

    internal override IO<T> Shown(Option<RhinoDoc> owner)
        => Kind switch {
            ValueKind<T>.File file => Browsed(file, owner).Bind(paths => IO.lift(file.Made(paths))),
            ValueKind<T>.Range range => Ranged(range, owner),
            ValueKind<T>.Color color => StockDialog.Answered(() => {
                Color4f held = Initial.Map(color.Read).IfNone(Color4f.White);
                Dialogs.OnColorChangedEvent? preview = Preview.Map(write =>
                    new Dialogs.OnColorChangedEvent(shown => ignore(Session.Run(write(color.Made(shown)))))).ValueUnsafe();
                return Dialogs.ShowColorDialog(StockDialog.Parent(owner), ref held, color.AllowAlpha, color.Palette.ValueUnsafe(), preview)
                    ? Some(color.Made(held))
                    : None;
            }),
            ValueKind<T>.Text text => Edited(text, owner),
            ValueKind<T>.Choice { Items: var items } => Listed(items),
            ValueKind<T>.List list =>
                from held in IO.lift(() => Initial.Map(list.Held).IfNone(() => list.Names.Map(static _ => false)).Strict())
                from valid in IO.lift(() => Fault.Unless(held.Count == list.Names.Count, RhinoReason.Mismatched, (held.Count, list.Names.Count)))
                from picks in Form.Exists(static form => form == ControlForm.Check) || list.Names.Distinct().Count != list.Names.Count
                    ? StockDialog.Answered(() => Optional(Dialogs.ShowCheckListBox(Title.Local, Said, list.Names.ToArray(), [.. held]))).Map(static states => toSeq(states))
                    : StockDialog.Answered(() => Optional(Dialogs.ShowMultiListBox(Title.Local, Said,
                        [.. list.Names], [.. list.Names.Zip(held).Filter(static pair => pair.Second).Map(static pair => pair.First)])))
                        .Map(picked => list.Names.Map(toHashSet(picked).Contains))
                select list.Made(picks),
            ValueKind<T>.Number { Scale: var scale } => Numbered(scale, owner),
            ValueKind<T>.Fields { Properties: var fields } => Properties(fields),
            ValueKind<T>.State state => IO.lift(() => Initial.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
                .Bind(initial => StockDialog.Suppressing(state.Suppression, initial, box => Stated(state, initial, owner, box))),
        };

    private IO<T> Listed(Seq<T> items)
        => StockDialog.Answered(() => {
            Seq<Picked<T>> rows = items.Map(static item => new Picked<T>(item, Item.Named(unit, item).Name)).Strict();
            string[] names = [.. rows.Map(static row => row.Name)];
            return Form.Exists(static form => form == ControlForm.Menu) && names.ToHashSet(StringComparer.Ordinal).Count == names.Length
                ? Optional(Dialogs.ShowComboListBox(Title.Local, Said, names) as string)
                    .Bind(name => rows.Find(row => StringComparer.Ordinal.Equals(row.Name, name)))
                    .Map(static row => row.Value)
                : Optional(Dialogs.ShowListBox(Title.Local, Said, rows.ToArray(),
                    Initial.Bind(value => rows.Find(row => System.Collections.Generic.EqualityComparer<T>.Default.Equals(row.Value, value))).ValueUnsafe()) as Picked<T>)
                    .Map(static row => row.Value);
        });

    private IO<T> Numbered(Scale scale, Option<RhinoDoc> owner)
        => from length in IO.lift(() => owner.Map(static doc => Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).IfNone(LengthUnit.Meters))
           from accepted in StockDialog.Answered(() => {
               Notation notation = scale.Notation;
               double start = notation.Shown(Initial.Bind(Domain.Number).IfNone(() => double.Clamp(0d, scale.Low, scale.High)), length);
               string caption = notation.Symbol(length).Fold(Said, static (message, label) => $"{message} ({label})");
               return Dialogs.ShowNumberBox(Title.Local, caption, ref start, notation.Shown(scale.Low, length), notation.Shown(scale.High, length))
                   ? Some(notation.Based(start, length))
                   : None;
           })
           from value in IO.lift(() => Domain.Numbered(Initial, accepted).IfNone(() => Fault.Of(RhinoReason.Mismatched, typeof(T))))
           select value;

    private IO<T> Ranged(ValueKind<T>.Range range, Option<RhinoDoc> owner)
        => from doc in IO.lift(() => owner.ToFin(Fault.Of(RhinoReason.Missing, typeof(RhinoDoc))))
           from units in DocumentUnits.Read(doc)
           let start = Initial.Map(value => range.Read(value, units)).IfNone((Min: 0d, Max: 1d))
           from chosen in use(() => new RangeDialog(start.Min, start.Max, units.Precision, units.Precision, range.Ends.Min, range.Ends.Max) { Title = Title.Local })
               .Bind(dialog => StockDialog.Answered(() => Conversions.Present(dialog.ShowSemiModal(doc, StockDialog.Parent(owner)), (dialog.Min, dialog.Max))))
               .Bracket()
           select range.Made(chosen, units);

    private IO<T> Properties(Seq<Property<T, string>> fields)
        => from initial in IO.lift(() => Initial.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
           from values in StockDialog.Answered(() => Optional(Dialogs.ShowPropertyListBox(Title.Local, Said,
               [.. fields.Map(field => System.Collections.Generic.KeyValuePair.Create(field.Name, Conversions.Unset(field.Read(initial))))])))
           from valid in IO.lift(() => Fault.Unless(values.Length == fields.Count, RhinoReason.Mismatched, (values.Length, fields.Count)))
           from written in fields.Zip(toSeq(values)).FoldM(initial, static IO<T> (T state, (Property<T, string> First, string Second) pair) =>
               IO.lift(() => pair.First.Written(state, pair.Second)))
           select written;

    private IO<T> Edited(ValueKind<T>.Text text, Option<RhinoDoc> owner)
        => from valid in IO.lift(() => Fault.Unless(!text.Rules.Secret || text.Rules.Lines is 1, RhinoReason.Unsupported, text.Rules.Lines))
           let initial = Conversions.Unset(Initial.Map(text.Read))
           from typed in text.Rules.Secret
               ? Password(initial, text.Rules.Length, owner)
               : StockDialog.Answered(() => Dialogs.ShowEditBox(Title.Local, Said, initial, text.Rules.Lines > 1, out string value) ? Optional(value) : None)
           from length in IO.lift(() => Fault.Unless(text.Rules.Length.ForAll(limit => typed.Length <= limit), RhinoReason.Mismatched, text.Rules.Length))
           from changed in IO.lift(() => text.Made(typed))
           select changed;

    private IO<string> Password(string initial, Option<int> length, Option<RhinoDoc> owner)
        => (from field in use(() => new Eto.Forms.PasswordBox { Text = initial })
            from caption in use(() => new Eto.Forms.Label { Text = Said, Visible = Message.IsSome })
            from content in use(() => new Eto.Forms.StackLayout { Items = { caption, field } })
            from dialog in use(() => new CommandDialog {
                Title = Title.Local, Content = content, SavePosition = false,
                Buttons = CommandDialog.ShowButtons.OKCancel, FocusDefaultButtonOnLoad = false,
            })
            from styled in IO.lift(() => {
                length.Iter(maximum => field.MaxLength = maximum);
                dialog.UseRhinoStyle();
            })
            from accepted in IO.lift(() => owner.Match(
                    Some: doc => dialog.ShowSemiModal(doc, StockDialog.Parent(owner)),
                    None: () => dialog.ShowModal(StockDialog.Parent(owner))).ToFin(Title.Local))
            select field.Text).Bracket();

    private IO<T> Stated(ValueKind<T>.State state, T initial, Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => IO.lift(() => StateSource.Held(initial)).Bind(source =>
            Views.Windows.Commanded(
                owner,
                HostedView.Stacked([state.Groups.In(state.Clock, _ => source)], new RowScope(typeof(T), owner, new CommitMode.Immediate()))
                    .Map(mounted => mounted with { Listen = mounted.Listen >> Previewing(source) }),
                content => new CommandDialog { Title = Title.Local, Content = content, SavePosition = false, Buttons = CommandDialog.ShowButtons.OKCancel },
                shown => IO.lift(() => box.Iter(held => shown.ButtonOptions = held)),
                unitIO,
                unitIO)
            >> source.Read.Bind(static held => IO.lift(() => held.Head.ToFin(Errors.Cancelled))));

    private IO<Unit> Previewing(StateSource<T> source)
        => Preview.Traverse(preview => HostEvent.Of(source.Changed).Within(_ => source.Read.Bind(held => held.Head.Traverse(preview).As()).Map(static _ => unit)))
            .As()
            .Map(static _ => unit);

    // --- [FILES]

    private IO<Seq<FilePath>> Browsed(ValueKind<T>.File file, Option<RhinoDoc> owner)
        => (from kinds in IO.lift(() => file.Rules.Kinds.Traverse(Row).As())
            let parent = StockDialog.Parent(owner)
            let initial = Conversions.Unset(Initial.Bind(file.Current).Map(static path => path.To()))
            from chosen in file.Rules.Choice.Switch(
                (kinds, parent, initial, Title: Title.Local, Many: file.MultiSelect, Folder: file.InitialFolder),
                open: static state => Filtered(state.kinds, () => new Eto.Forms.OpenFileDialog { Title = state.Title, MultiSelect = state.Many, FileName = state.initial }, state.Folder)
                    .Bind(dialog => StockDialog.Answered(() => dialog.ShowDialog(state.parent) is Eto.Forms.DialogResult.Ok ? Some(toSeq(dialog.Filenames).Strict()) : None)),
                save: static state => Filtered(state.kinds, () => new Eto.Forms.SaveFileDialog { Title = state.Title, FileName = state.initial }, state.Folder)
                    .Bind(dialog => StockDialog.Answered(() => dialog.ShowDialog(state.parent) is Eto.Forms.DialogResult.Ok
                        ? Optional(dialog.FileName).Map(static filename => Seq(filename))
                        : None)),
                folder: static state => use(() => new Eto.Forms.SelectFolderDialog { Title = state.Title, Directory = state.Folder.Map(static path => path.To()).IfNone(state.initial) })
                    .Bind(dialog => StockDialog.Answered(() => dialog.ShowDialog(state.parent) is Eto.Forms.DialogResult.Ok
                        ? Optional(dialog.Directory).Map(static filename => Seq(filename))
                        : None)))
            from paths in IO.lift(() => chosen.Traverse(FilePath.From).As())
            from accepted in IO.lift(() => paths.Traverse(path => Fault.Unless(
                file.Rules.Choice == FileChoice.Folder || kinds.IsEmpty || kinds.Exists(kind => kind.Accepts(path)), RhinoReason.Mismatched, path.To()).Map(_ => path)).As())
            select accepted).Bracket();

    private static Fin<FileTypeRow> Row((string Name, Seq<string> Extensions) kind)
        => kind.Extensions.Traverse(FileExtension.From).As().Map(extensions => new FileTypeRow(None, kind.Name, extensions));

    private static IO<TDialog> Filtered<TDialog>(Seq<FileTypeRow> kinds, Func<TDialog> make, Option<FolderPath> folder) where TDialog : Eto.Forms.FileDialog
        => from dialog in use(make)
           from located in IO.lift(() => folder.Iter(path => dialog.Directory = new Uri(path.To())))
           from filtered in IO.lift(() => kinds.Iter(kind =>
               dialog.Filters.Add(new Eto.Forms.FileFilter(kind.Description, [.. kind.Extensions.Map(static extension => extension.To())]))))
           select dialog;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ValueKind {
    public static ValueKind<FilePath> File(FileRules rules) => new ValueKind<FilePath>.File(rules, static path => Some(path), static paths => paths.Head.ToFin(Errors.Cancelled));

    public static ValueKind<Seq<FilePath>> Files(FileRules rules) => new ValueKind<Seq<FilePath>>.File(rules, static paths => paths.Head, static paths => paths) { MultiSelect = true };

    public static ValueKind<string> Path(FileRules rules)
        => new ValueKind<string>.File(rules, static text => FilePath.From(text).ToOption(), static paths => paths.Head.Map(static path => path.To()).ToFin(Errors.Cancelled));

    public static ValueKind<Interval>.Range Interval { get; } = new(static (held, _) => (held.T0, held.T1), static (chosen, _) => new Interval(chosen.Min, chosen.Max));

    public static ValueKind<(double Min, double Max)>.Range Span { get; } = new(static (held, _) => held, static (chosen, _) => chosen);

    public static ValueKind<(UnitsNet.Length Min, UnitsNet.Length Max)>.Range Lengths { get; } = new(
        static (held, units) => (Quantities.As(held.Min, units.Length), Quantities.As(held.Max, units.Length)),
        static (chosen, units) => (Quantities.From(chosen.Min, units.Length), Quantities.From(chosen.Max, units.Length)));

    public static ValueKind<Unicolour>.Color Unicolour { get; } = new(
        static held => new Color4f((float)held.Rgb.R, (float)held.Rgb.G, (float)held.Rgb.B, (float)held.Alpha.A),
        static color => new Unicolour(ColourSpace.Rgb, color.R, color.G, color.B, color.A));

    public static ValueKind<Color4f>.Color Color { get; } = new(static held => held, static color => color);

    public static ValueKind<string> Text(TextRules rules) => new ValueKind<string>.Text(rules, static held => held, static typed => typed);

    public static ValueKind<HashSet<TItem>> Many<TItem>(Seq<(string Name, TItem Item)> items) where TItem : notnull
        => new ValueKind<HashSet<TItem>>.List(
            items.Map(static item => item.Name),
            held => items.Map(item => held.Contains(item.Item)),
            picks => toHashSet(items.Zip(picks).Filter(static pair => pair.Second).Map(static pair => pair.First.Item)));

    public static ValueKind<T> Of<T>(Domain<T> domain, TimeProvider clock) where T : notnull
        => domain switch {
            Domain<T>.Offered { Items: var items } => new ValueKind<T>.Choice(items),
            Domain<T>.Measured { Scale: var scale } => new ValueKind<T>.Number(scale),
            Domain<T>.File { Rules: var rules } => Seq<object>(File(rules), Files(rules), Path(rules)).Choose(static held => held is ValueKind<T> typed ? Some(typed) : None).Head
                .IfNone(() => Shaped<T>(clock)),
            Domain<T>.Text { Rules: var rules } => Text(rules) is ValueKind<T> typed ? typed : Shaped<T>(clock),
            Domain<T>.Any => Shaped<T>(clock),
        };

    private static ValueKind<T> Shaped<T>(TimeProvider clock) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var items } => new ValueKind<T>.Choice(toSeq(items.Map(static item => item.Item).OfType<T>())),
            StateShape.Sequence { Element: StateShape.Choice { Items: var items } element, Set: true } => element.Read(new Listing<T>(items, clock)),
            StateShape.Record { Members: var members } when members.ForAll(static member => member.Shape.Type == typeof(string))
                => new ValueKind<T>.Fields(Property.Derived<T>().Choose(static property => Optional(property as Property<T, string>))),
            StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => new ValueKind<T>.State(clock),
        };

    private sealed record Listing<T>(Seq<(string Name, string Identifier, object Item)> Items, TimeProvider Clock) : IShapeReader<ValueKind<T>> where T : notnull {
        public ValueKind<T> Read<TItem>() where TItem : notnull
            => Many(Items.Choose(static item => item.Item is TItem held ? Some((item.Name, Item: held)) : None)) is ValueKind<T> typed ? typed : new ValueKind<T>.State(Clock);
    }
}
