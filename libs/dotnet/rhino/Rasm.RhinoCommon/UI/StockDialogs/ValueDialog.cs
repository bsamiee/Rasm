using System.Runtime.CompilerServices;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Display;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Forms;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ValueDialog<T>(LocalizeStringPair Title) : StockDialog<T>(Title) where T : notnull {
    public Domain<T> Domain { get; init; } = new Domain<T>.Any();
    public Option<ControlForm> Form { get; init; }
    public Option<LocalizeStringPair> Message { get; init; }
    public Option<T> Initial { get; init; }
    public Option<Func<T, IO<Unit>>> Preview { get; init; }
    public (bool Min, bool Max) Ends { get; init; } = (true, true);
    public Option<NamedColorList> Palette { get; init; }

    private string Said => Message.Map(static said => said.Local).IfNone(string.Empty);

    // --- [SHAPES]

    internal override IO<T> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => (Domain, StateShape.Of<T>(), typeof(T)) switch {
            (Domain<T>.File { Rules: var rules }, _, _) => Browsed(rules, owner),
            (_, _, var type) when type == typeof(FilePath) || type == typeof(Seq<FilePath>) => Browsed(new FileRules(FileChoice.Open), owner),
            (Domain<T>.Offered { Items: var items }, _, _) => Listed(items),
            (_, StateShape.Choice { Items: var items }, _) => Listed(items.Map(static item => (T)item.Item)),
            (_, StateShape.Sequence { Element: StateShape.Choice { Items: var items } element }, { IsConstructedGenericType: true } type)
                when type.GetGenericTypeDefinition() == typeof(HashSet<>) => element.Read(new Checked(this, items)),
            (Domain<T>.Measured { Scale: var scale }, _, _) => Numbered(scale),
            (_, _, var type) when type == typeof(Interval) || type == typeof((double, double)) || type == typeof((UnitsNet.Length, UnitsNet.Length)) => Ranged(owner),
            (_, StateShape.Record { Members: var members }, _) when members.ForAll(static member => member.Shape.Type == typeof(string)) => Properties(),
            (Domain<T>.Text { Rules: var rules }, _, var type) when type == typeof(string) => Edited(rules),
            (_, _, var type) when type == typeof(string) => Edited(new TextRules()),
            (_, _, var type) when type == typeof(Unicolour) || type == typeof(Color4f) => Colored(owner),
            _ => Initial.Map(initial => new StateDialog<T>(new Question<T>(Title.Local, initial, Group<T>.Derived)) { Preview = Preview }.Shown(owner, box))
                .IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Missing, typeof(T)))),
        };

    private IO<T> Browsed(FileRules rules, Option<RhinoDoc> owner)
        => FileBrowse.Asked(Title, rules, Initial.Bind(static value => (object)value switch {
            FilePath path => Some(path),
            Seq<FilePath> paths => paths.Head,
            string text => FilePath.From(text).ToOption(),
            _ => None,
        }), typeof(T) == typeof(Seq<FilePath>), owner)
            .Bind(paths => IO.lift(() => (typeof(T) switch {
                var type when type == typeof(Seq<FilePath>) => FinSucc<object>(paths),
                var type when type == typeof(string) => paths.Head.Map(static path => (object)path.To()).ToFin(Errors.Cancelled),
                _ => paths.Head.Map(static path => (object)path).ToFin(Errors.Cancelled),
            }).Map(static chosen => (T)chosen)));

    private IO<T> Listed(Seq<T> items)
        => from names in IO.lift(() => items.Map(static item => Item<T>.Named(unit, item).Name).Strict())
           from chosen in Answered(() => Optional(Form.Exists(static form => form == ControlForm.Menu)
                   ? Dialogs.ShowComboListBox(Title.Local, Said, names.ToArray())
                   : Initial.Map(static initial => Item<T>.Named(unit, initial).Name).Match(
                       Some: selected => Dialogs.ShowListBox(Title.Local, Said, names.ToArray(), selected),
                       None: () => Dialogs.ShowListBox(Title.Local, Said, names.ToArray())))
               .Bind(picked => names.Zip(items).Find(pair => Equals(pair.First, picked)).Map(static pair => pair.Second)))
           select chosen;

    private IO<T> Numbered(Scale scale)
        => from number in IO.lift(() => new StrongBox<double>(Initial.Bind(Domain<T>.Number).IfNone(() => double.Clamp(0d, scale.Ends.Item1, scale.Ends.Item2))))
           from accepted in Answered(() => Conversions.Present(Dialogs.ShowNumberBox(Title.Local, Said, ref number.Value, scale.Ends.Item1, scale.Ends.Item2), number.Value))
           from value in IO.lift(() => Domain<T>.Numbered(Initial, accepted).IfNone(() => Fault.Of(RhinoReason.Mismatched, typeof(T))))
           select value;

    private IO<T> Ranged(Option<RhinoDoc> owner)
        => from doc in IO.lift(() => owner.ToFin(Fault.Of(RhinoReason.Missing, typeof(RhinoDoc))))
           from unit in IO.lift(() => Space.Model.Read(doc).Length)
           let start = Initial.Map(value => (object)value switch {
               Interval interval => (Min: interval.T0, Max: interval.T1),
               ValueTuple<UnitsNet.Length, UnitsNet.Length> lengths => (Min: Quantities.As(lengths.Item1, unit), Max: Quantities.As(lengths.Item2, unit)),
               ValueTuple<double, double> numbers => (Min: numbers.Item1, Max: numbers.Item2),
               _ => (Min: 0d, Max: 1d),
           }).IfNone((Min: 0d, Max: 1d))
           from chosen in use(() => new RangeDialog(start.Min, start.Max, doc.ModelDistanceDisplayPrecision, doc.ModelDistanceDisplayPrecision, Ends.Min, Ends.Max) { Title = Title.Local })
               .Bind(dialog => Answered(() => Conversions.Present(dialog.ShowSemiModal(doc, Parent(owner)), (dialog.Min, dialog.Max))))
               .Bracket()
           select (T)(typeof(T) switch {
               var type when type == typeof(Interval) => (object)new Interval(chosen.Min, chosen.Max),
               var type when type == typeof((UnitsNet.Length, UnitsNet.Length)) => (Quantities.From(chosen.Min, unit), Quantities.From(chosen.Max, unit)),
               _ => (chosen.Min, chosen.Max),
           });

    private IO<T> Properties()
        => from initial in IO.lift(() => Initial.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
           let fields = Property.Derived<T>().Choose(static property => Optional(property as Property<T, string>))
           from values in Answered(() => Optional(Dialogs.ShowPropertyListBox(
               Title.Local, Said, fields.Map(static field => field.Name).ToArray(), fields.Map(field => field.Read(initial).IfNone(string.Empty)).ToArray())))
           from written in fields.Zip(toSeq(values)).FoldM(initial, static (state, pair) => IO.lift(() =>
               pair.First.Write.ToFin(Fault.Of(RhinoReason.Missing, pair.First.Key)).Bind(write => write(state, pair.Second))))
           select written;

    private IO<T> Edited(TextRules rules)
        => Answered(() => Conversions.Present(
                Dialogs.ShowEditBox(Title.Local, Said, Initial.Map(static value => (string)(object)value).IfNone(string.Empty), rules.Lines > 1, out string text), text))
            .Map(static text => (T)(object)text);

    private IO<T> Colored(Option<RhinoDoc> owner)
        => from color in IO.lift(() => new StrongBox<Color4f>(Initial.Map(static value => (object)value switch {
            Unicolour held => new Color4f((float)held.Rgb.R, (float)held.Rgb.G, (float)held.Rgb.B, (float)held.Alpha.A),
            Color4f held => held,
            _ => Color4f.White,
        }).IfNone(Color4f.White)))
           from chosen in Answered(() => Conversions.Present(
               Dialogs.ShowColorDialog(
                   Parent(owner), ref color.Value, true, Palette.ValueUnsafe(),
                   Preview.Map(static preview => (Dialogs.OnColorChangedEvent)(shown => ignore(Session.Start(preview(Raised(shown)))))).ValueUnsafe()),
               color.Value))
           select Raised(chosen);

    private static T Raised(Color4f color)
        => (T)(typeof(T) == typeof(Unicolour) ? new Unicolour(ColourSpace.Rgb, color.R, color.G, color.B, color.A) : (object)color);

    // --- [READERS]

    private sealed record Checked(ValueDialog<T> Dialog, Seq<(string Name, object Item)> Items) : IShapeReader<IO<T>> {
        public IO<T> Read<TItem>() where TItem : notnull
            => from held in IO.lift(() => Dialog.Initial.Map(static value => (HashSet<TItem>)(object)value).IfNone(HashSet<TItem>()))
               let names = Items.Map(static item => item.Name).Strict()
               from chosen in Dialog.Form.Exists(static form => form == ControlForm.Check)
                   ? Answered(() => Optional(Dialogs.ShowCheckListBox(Dialog.Title.Local, Dialog.Said, names.ToArray(), Items.Map(item => held.Contains((TItem)item.Item)).ToArray())))
                       .Map(states => Items.Zip(toSeq(states)).Filter(static pair => pair.Second).Map(static pair => pair.First))
                   : Answered(() => Optional(Dialogs.ShowMultiListBox(
                           Dialog.Title.Local, Dialog.Said, names.ToArray(), Items.Filter(item => held.Contains((TItem)item.Item)).Map(static item => item.Name).ToArray())))
                       .Map(picked => Items.Filter(item => picked.Contains(item.Name)))
               select (T)(object)toHashSet(chosen.Map(static item => (TItem)item.Item));
    }
}

public sealed record StateDialog<TState>(Question<TState> Question) : StockDialog<TState>(LocalText.Of(Question.Title)) where TState : notnull {
    public Option<Func<TState, IO<Unit>>> Preview { get; init; }

    internal override IO<TState> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => from source in IO.lift(() => StateSource.Held(Question.Initial))
           from shown in Windows.Commanded(
               owner,
               HostedView.Stacked([Question.Groups.In(_ => source)], new RowScope(typeof(TState), owner, new CommitMode.Immediate()))
                   .Map(mounted => mounted with { Listen = mounted.Listen >> Previewing(source) }),
               content => new CommandDialog { Title = Title.Local, Content = content, SavePosition = false, Buttons = CommandDialog.ShowButtons.OKCancel },
               shown => IO.lift(() => box.Iter(held => shown.ButtonOptions = held)),
               unitIO,
               unitIO)
           from answer in source.Read.Bind(static held => IO.lift(() => held.Head.ToFin(Errors.Cancelled)))
           select answer;

    private IO<Unit> Previewing(StateSource<TState> source)
        => Preview.Traverse(preview => HostEvent.Of(source.Changed).Within(_ => source.Read.Bind(held => held.Head.Traverse(preview).As()).Map(static _ => unit))).As().Map(static _ => unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FileBrowse {
    public static IO<Seq<FilePath>> Asked(LocalizeStringPair title, FileRules rules, Option<FilePath> current, bool many, Option<RhinoDoc> owner)
        => (from attended in StockDialog<Unit>.Attended
            from kinds in IO.lift(() => rules.Kinds.Traverse(static kind => kind.Extensions.Traverse(FileExtension.From).As().Map(extensions => new FileTypeRow(Guid.Empty, kind.Name, extensions))).As())
            from chosen in rules.Choice.Switch(
                (Title: title, Kinds: kinds, Current: current, Many: many, Parent: StockDialog<Unit>.Parent(owner)),
                open: static state => Filtered(state.Kinds, () => new Eto.Forms.OpenFileDialog { Title = state.Title.Local, MultiSelect = state.Many, FileName = Conversions.Unset(state.Current.Map(static path => path.To())) })
                    .Bind(dialog => Chosen(dialog.ShowDialog(state.Parent), () => toSeq(dialog.Filenames).Strict())),
                save: static state => Filtered(state.Kinds, () => new Eto.Forms.SaveFileDialog { Title = state.Title.Local, FileName = Conversions.Unset(state.Current.Map(static path => path.To())) })
                    .Bind(dialog => Chosen(dialog.ShowDialog(state.Parent), () => Seq(dialog.FileName))),
                folder: static state => use(() => new Eto.Forms.SelectFolderDialog { Title = state.Title.Local, Directory = Conversions.Unset(state.Current.Map(static path => path.Folder.To())) })
                    .Bind(dialog => Chosen(dialog.ShowDialog(state.Parent), () => Seq(dialog.Directory))))
            from paths in IO.lift(() => chosen.Traverse(FilePath.From).As())
            from accepted in IO.lift(() => paths.Traverse(path => Fault.Unless(kinds.IsEmpty || kinds.Exists(kind => kind.Accepts(path)), RhinoReason.Mismatched, path.To()).Map(_ => path)).As())
            select accepted).Bracket();

    private static IO<TDialog> Filtered<TDialog>(Seq<FileTypeRow> kinds, Func<TDialog> make) where TDialog : Eto.Forms.FileDialog
        => from dialog in use(make)
           from filtered in IO.lift(() => kinds.Iter(kind => dialog.Filters.Add(new Eto.Forms.FileFilter(kind.Description, kind.Extensions.Map(static extension => extension.To()).ToArray()))))
           select dialog;

    private static IO<Seq<string>> Chosen(Eto.Forms.DialogResult result, Func<Seq<string>> read)
        => IO.lift(() => Conversions.Present(result is Eto.Forms.DialogResult.Ok, read()).ToFin(Errors.Cancelled));
}
