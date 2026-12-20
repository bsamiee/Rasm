using Eto.Forms;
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
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.UI.Controls;
using Rhino.UI.Forms;
using Wacton.Unicolour;
using static Rhino.UI.Dialogs;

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
        public Option<Rhino.UI.NamedColorList> Palette { get; init; }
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

public sealed record ValueDialog<T>(Rhino.UI.LocalizeStringPair Title, ValueKind<T> Kind) : StockDialog<T> where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<Rhino.UI.LocalizeStringPair> Message { get; init; }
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
                OnColorChangedEvent? preview = Preview.Map(write =>
                    new OnColorChangedEvent(shown => ignore(Session.Run(write(color.Made(shown)))))).ValueUnsafe();
                return ShowColorDialog(StockDialog.Parent(owner), ref held, color.AllowAlpha, color.Palette.ValueUnsafe(), preview)
                    ? Some(color.Made(held))
                    : None;
            }),
            ValueKind<T>.Text text => Edited(text, owner),
            ValueKind<T>.Choice { Items: var items } => Listed(items),
            ValueKind<T>.List list =>
                from held in IO.lift(() => Initial.Map(list.Held).IfNone(() => list.Names.Map(static _ => false)).Strict())
                from valid in IO.lift(() => Fault.Unless(held.Count == list.Names.Count, RhinoReason.Mismatched, (held.Count, list.Names.Count)))
                from picks in Form.Exists(static form => form == ControlForm.Check) || list.Names.Distinct().Count != list.Names.Count
                    ? StockDialog.Answered(() => Optional(ShowCheckListBox(Title.Local, Said, list.Names.ToArray(), [.. held]))).Map(static states => toSeq(states))
                    : StockDialog.Answered(() => Optional(ShowMultiListBox(Title.Local, Said,
                        [.. list.Names], [.. list.Names.Zip(held).Filter(static pair => pair.Second).Map(static pair => pair.First)])))
                        .Map(picked => list.Names.Map(toHashSet(picked).Contains))
                select list.Made(picks),
            ValueKind<T>.Number { Scale: var scale } => Numbered(scale, owner),
            ValueKind<T>.Fields { Properties: var fields } => Properties(fields, owner),
            ValueKind<T>.State state => IO.lift(() => Initial.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
                .Bind(initial => StockDialog.Suppressing(state.Suppression, initial, box => Stated(state, initial, owner, box))),
        };

    private IO<T> Listed(Seq<T> items)
        => StockDialog.Answered(() => {
            Seq<Picked<T>> rows = items.Map(static item => new Picked<T>(item, Item.Named(unit, item).Name)).Strict();
            return Form.Exists(static form => form == ControlForm.Menu) && rows.DistinctBy(static row => row.Name, StringComparer.Ordinal).Count() == rows.Count
                ? Optional(ShowComboListBox(Title.Local, Said, rows.Map(static row => row.Name).ToArray()))
                    .Bind(name => rows.Find(row => StringComparer.Ordinal.Equals(row.Name, name))).Map(static row => row.Value)
                : ShowListBox(Title.Local, Said, rows.ToArray(), Initial.Bind(value => rows.Find(row => System.Collections.Generic.EqualityComparer<T>.Default.Equals(row.Value, value)))
                    .ValueUnsafe()) is Picked<T> selected ? Some(selected.Value) : None;
        });

    private IO<T> Numbered(Scale scale, Option<RhinoDoc> owner)
        => from length in IO.lift(() => owner.Map(static doc => Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).IfNone(LengthUnit.Meters))
           from accepted in StockDialog.Answered(() => {
               Notation notation = scale.Notation;
               double start = notation.Shown(Initial.Bind(Domain.Number).IfNone(() => double.Clamp(0d, scale.Low, scale.High)), length);
               string caption = notation.Symbol(length).Fold(Said, static (message, label) => $"{message} ({label})");
               return ShowNumberBox(Title.Local, caption, ref start, notation.Shown(scale.Low, length), notation.Shown(scale.High, length))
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
               .Bind(dialog => StockDialog.Presented(dialog, owner).Bind(ok => IO.lift(Conversions.Present(ok, (dialog.Min, dialog.Max)).ToFin(Errors.Cancelled))))
               .Bracket()
           select range.Made(chosen, units);

    private IO<T> Properties(Seq<Property<T, string>> fields, Option<RhinoDoc> owner)
        => from initial in IO.lift(() => Initial.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
           from values in StockDialog.Modal(owner, () => new PropertyListBoxDialog(Title.Local, Said,
               fields.Map(static field => field.Name).ToArray(), [.. fields.Map(field => Conversions.Unset(field.Read(initial)))]), static dialog => dialog.Values)
           from valid in IO.lift(() => Fault.Unless(values.Length == fields.Count, RhinoReason.Mismatched, (values.Length, fields.Count)))
           from written in fields.Zip(toSeq(values)).FoldM(initial, static IO<T> (T state, (Property<T, string> First, string Second) pair) =>
               IO.lift(() => pair.First.Written(state, pair.Second)))
           select written;

    private IO<T> Edited(ValueKind<T>.Text text, Option<RhinoDoc> owner)
        => from valid in IO.lift(() => Fault.Unless(!text.Rules.Secret || text.Rules.Lines is 1, RhinoReason.Unsupported, text.Rules.Lines))
           let initial = Conversions.Unset(Initial.Map(text.Read))
           from typed in text.Rules.Secret
               ? Password(initial, text.Rules.Length, owner)
               : StockDialog.Answered(() => ShowEditBox(Title.Local, Said, initial, text.Rules.Lines > 1, out string value) ? Optional(value) : None)
           from length in IO.lift(() => Fault.Unless(text.Rules.Length.ForAll(limit => typed.Length <= limit), RhinoReason.Mismatched, text.Rules.Length))
           from changed in IO.lift(() => text.Made(typed))
           select changed;

    private IO<string> Password(string initial, Option<int> length, Option<RhinoDoc> owner)
        => (from field in use(() => new PasswordBox { Text = initial })
            from caption in use(() => new Label { Text = Said, Visible = Message.IsSome })
            from content in use(() => new StackLayout { Items = { caption, field } })
            from accepted in Views.Windows.Commanded(owner, Title.Local, IO.pure(new Mounted(content)), configure: dialog => IO.lift(() => {
                length.Iter(maximum => field.MaxLength = maximum);
                dialog.FocusDefaultButtonOnLoad = false;
            }))
            select field.Text).Bracket();

    private IO<T> Stated(ValueKind<T>.State state, T initial, Option<RhinoDoc> owner, Option<CheckBox> box)
        => from source in IO.lift(() => StateSource.Held(initial))
           let scope = new RowScope(typeof(T), owner, new CommitMode.Immediate())
           let mounting = HostedView.Stacked([state.Groups.In(state.Clock, _ => source)], scope)
               .Map(mounted => mounted with { Listen = mounted.Listen >> Previewing(source) })
           from accepted in Views.Windows.Commanded(owner, Title.Local, mounting, box)
           from held in source.Read
           from result in IO.lift(held.Head.ToFin(Errors.Cancelled))
           select result;

    private IO<Unit> Previewing(StateSource<T> source)
        => Preview.Traverse(preview => HostEvent.Of(source.Changed).Within(_ => source.Read.Bind(held => held.Head.Traverse(preview).As()).Map(static _ => unit)))
            .As()
            .Map(static _ => unit);

    // --- [FILES]

    private IO<Seq<FilePath>> Browsed(ValueKind<T>.File file, Option<RhinoDoc> owner)
        => (from kinds in IO.lift(() => file.Rules.Kinds.Traverse(static kind => kind.Extensions.Traverse(FileExtension.From).As()
                .Map(extensions => new FileTypeRow(None, kind.Name, extensions))).As())
            let initial = Conversions.Unset(Initial.Bind(file.Current).Map(static path => path.To()))
            from dialog in use(() => file.Rules.Choice.Switch(
                open: CommonDialog () => new OpenFileDialog { Title = Title.Local, MultiSelect = file.MultiSelect, FileName = initial },
                save: CommonDialog () => new SaveFileDialog { Title = Title.Local, FileName = initial },
                folder: CommonDialog () => new SelectFolderDialog { Title = Title.Local, Directory = file.InitialFolder.Map(static path => path.To()).IfNone(initial) }))
            from configured in IO.lift(() => Optional(dialog as FileDialog).Iter(picker => {
                file.InitialFolder.Iter(path => picker.Directory = new Uri(path.To()));
                kinds.Iter(kind => picker.Filters.Add(new FileFilter(kind.Description, [.. kind.Extensions.Map(static extension => extension.To())])));
            }))
            from chosen in StockDialog.Answered<Seq<string>>(() => dialog.ShowDialog(StockDialog.Parent(owner)) is DialogResult.Ok ? dialog switch {
                OpenFileDialog open => Some(toSeq(open.Filenames).Strict()),
                SaveFileDialog save => Optional(save.FileName).Map(static path => Seq(path)),
                SelectFolderDialog folder => Optional(folder.Directory).Map(static path => Seq(path)),
                _ => None,
            } : None)
            from paths in IO.lift(() => chosen.Traverse(FilePath.From).As())
            from accepted in IO.lift(() => paths.Traverse(path => Fault.Unless(
                file.Rules.Choice == FileChoice.Folder || kinds.IsEmpty || kinds.Exists(kind => kind.Accepts(path)), RhinoReason.Mismatched, path.To()).Map(_ => path)).As())
            select accepted).Bracket();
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
            Domain<T>.File { Rules: var rules } when File(rules) is ValueKind<T> file => file,
            Domain<T>.File { Rules: var rules } when Files(rules) is ValueKind<T> files => files,
            Domain<T>.File { Rules: var rules } when Path(rules) is ValueKind<T> path => path,
            Domain<T>.Text { Rules: var rules } when Text(rules) is ValueKind<T> text => text,
            Domain<T>.File or Domain<T>.Text or Domain<T>.Any => Shaped<T>(clock),
        };

    private static ValueKind<T> Shaped<T>(TimeProvider clock) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var items } => new ValueKind<T>.Choice(toSeq(items.Map(static item => item.Item).OfType<T>())),
            StateShape.Sequence { Element: StateShape.Choice { Items: var items } element, Set: true } => element.Read(new Listing<T>(items, clock)),
            StateShape.Record { Members: var members } when members.ForAll(static member => member.Shape.Type == typeof(string))
                => new ValueKind<T>.Fields(toSeq(Property.Derived<T>().OfType<Property<T, string>>())),
            StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => new ValueKind<T>.State(clock),
        };

    private sealed record Listing<T>(Seq<(string Name, string Identifier, object Item)> Items, TimeProvider Clock) : IShapeReader<ValueKind<T>> where T : notnull {
        public ValueKind<T> Read<TItem>() where TItem : notnull
            => Many(Items.Choose(static item => item.Item is TItem held ? Some((item.Name, Item: held)) : None)) is ValueKind<T> typed ? typed : new ValueKind<T>.State(Clock);
    }
}
