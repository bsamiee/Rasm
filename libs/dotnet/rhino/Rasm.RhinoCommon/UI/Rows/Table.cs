using Eto.Drawing;
using Eto.Forms;
using Rhino.UI.Controls;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RowTable {

    // --- [STATE]

    private readonly Ref<Contents> _state = Ref(Contents.Empty);
    private readonly Ref<Option<Owned<Unit>>> _watched = Ref(Option<Owned<Unit>>.None);
    private readonly (Font Plain, Font Modified) _fonts = (SystemFonts.Label(), SystemFonts.Bold(SystemFonts.Label().Size));
    private readonly RowScope _scope;
    private readonly Option<IO<Seq<Row>>> _source;
    private readonly Func<RowTable, Unit, IO<Unit>> _post;
    private readonly Panel _view;

    private RowTable(RowScope scope, Option<IO<Seq<Row>>> source, Panel view, Func<RowTable, Unit, IO<Unit>> post)
        => (_scope, _source, _view, _post) = (scope, source, view, post);

    public Control View => _view;

    private IO<Unit> Posted => _post(this, unit);

    private IO<Unit> Refreshed => _source.IfNone(() => _state.ValueIO.Map(static held => held.Rows)).Bind(Show);

    // --- [REALIZATION]

    public static IO<RowTable> Realize(ControlRows rows, RowScope scope)
        => from made in Made(scope, Some(rows.Read(scope)))
           from signals in rows.Signals(scope)
           from attached in Subscriptions.Merged(signals).Attach(_ => made.Posted)
           from heard in scope.Listen(_ => made.Posted)
           from first in made.Refreshed
           select made;

    public static IO<RowTable> Made(RowScope scope, Option<IO<Seq<Row>>> source = default)
        => from post in Mailboxes.Idle<RowTable, Unit>(static marked => Products.Each(toSeq(marked.Keys).Map(static table => table.Refreshed)).Map(unit))
           from made in use(() => new RowTable(scope, source, new Panel(), post), static table => table.Released)
           from sized in ViewOps.Admitted<EventArgs>(h => made._view.SizeChanged += h, h => made._view.SizeChanged -= h, _ => made.Misfits)
               .Coalesced(static _ => unit, static _ => unit).Attach(_ => made.Fitted)
           select made;

    // --- [DISPLAY]

    public IO<Unit> Show(Seq<Row> rows)
        => (from shown in rows.TraverseM(row => _scope.Holds(row.Visible).Map(visible => Conversions.Present(visible, row))).As()
            from prior in _state.ValueIO
            from current in Identified(shown.Somes()).TraverseM(entry => Placed(prior.Bodies.Find(entry.Id), entry.Row).Map(body => (entry.Id, Body: body))).As()
            let bodies = current.Map(static held => held.Body.Value).Strict()
            from laid in Arranged(prior.Laid, bodies, prior.Laid.Map(static held => held.Beside).IfNone(noneValue: true))
            let rules = rows.Bind(static row => row.Visible.ToSeq() + row.Enabled.ToSeq()).Strict()
            from watched in unless(rules == prior.Rules, Watching(rules)).As()
            let next = new Contents(rows, rules, toHashMap(current), Some(laid), new Lazy<int>(() => Measured(bodies)))
            from stored in atomicIO(() => _state.Value = next)
            select prior.Bodies.Filter((id, body) => next.Bodies.Find(id) != Some(body)).Values.ToSeq())
        .BracketFail().Bind(static retired => Products.Each(retired.Map(static body => body.Release))).Map(unit);

    private static Seq<(RowId Id, Row Row)> Identified(Seq<Row> rows)
        => toSeq(rows.IndexBy(static row => (Kind: row.Kind.GetType(), row.Shape, row.Label)))
            .Map(static entry => (new RowId(entry.item.Kind.GetType(), entry.item.Shape, entry.item.Label, entry.index), entry.item));

    private IO<Owned<RowBody>> Placed(Option<Owned<RowBody>> held, Row row)
        => from body in held.Match(
            Some: existing => existing.Value.Restate(row).Scoped(existing.Scope).Map(_ => existing),
            None: () => Products.Owned(Realized(row)))
           from enabled in _scope.Holds(row.Enabled)
           let face = new RowFace(LocalText.Of(row.Label).Local, row.Modified, row.Help.Map(static help => LocalText.Of(help).Local))
           from prior in body.Value.Face.ValueIO
           from faced in unless(prior == Some(face), Faced(body.Value, face)).As()
           from set in IO.lift(() => {
               body.Value.Caption.Iter(label => label.Enabled = enabled);
               body.Value.Control.Enabled = enabled;
           })
           select body;

    private IO<Unit> Faced(RowBody body, RowFace face)
        => from shown in IO.lift(() => {
            body.Caption.Iter(label => (label.Text, label.Font) = (face.Text, face.Modified ? _fonts.Modified : _fonts.Plain));
            body.Control.ToolTip = face.Help.ValueUnsafe();
        })
           from held in writeIO(body.Face, Some(face))
           select unit;

    private IO<RowBody> Realized(Row row)
        => from made in row.Realize(LocalText.Of(row.Label), _scope)
           from main in made.Cells.Pick.Match(Some: pick => Lined([new TableCell(made.Cells.Value, scaleWidth: true), new TableCell(pick)]), None: () => IO.pure(made.Cells.Value))
           from value in made.Cells.Lines.IsEmpty ? IO.pure(main) : Piled(row.Shape, main, made.Cells.Lines)
           from menu in unless(made.Cells.Menu.IsEmpty, CommandRows.Menu(made.Cells.Menu, _scope).Bind(held => IO.lift(() => { value.ContextMenu = held; }))).As()
           from caption in row.Shape.Labeled ? use(static () => new Label()).Map(Some) : IO.pure(Option<Label>.None)
           select new RowBody(row.Shape, caption, value, made.Restate, Atom(Option<RowFace>.None));

    private static IO<Control> Piled(RowShape shape, Control main, Seq<RowLine> lines)
        => from below in lines.TraverseM(static line => line.Caption.Match(
            Some: text => Containers.Frame(() => RhinoLayout.LabelTableLayout(RhinoLayout.NewLabel(LocalText.Of(text).Local), line.Value, stretch: true, RhinoLayout.SpacingType.Table)).Map(static table => (Control)table),
            None: () => IO.pure(line.Value))).As()
           from stack in Containers.Frame(static () => new StackLayout {
               Spacing = RhinoLayout.StackedSpacing(Orientation.Vertical, RhinoLayout.SpacingType.Table),
               HorizontalContentAlignment = HorizontalAlignment.Stretch,
           })
           from filled in IO.lift(() => main.Cons(below).Iter(line => stack.Items.Add(new StackLayoutItem(line, expand: shape.Fills))))
           select (Control)stack;

    private IO<Unit> Watching(Seq<RowRule> rules)
        => rules.Bind(rule => rule.Changes(_scope)).Strict() switch {
            { IsEmpty: true } => Products.Clear(_watched),
            var changes => Products.Replace(_watched, Subscriptions.Merged(changes).Attach(_ => Posted)),
        };

    private IO<Unit> Released
        => from prior in _state.Exchange(static _ => Contents.Empty)
           from unwatched in Products.Clear(_watched)
           from cleared in prior.Laid.Traverse(Cleared).As()
           from released in Products.Each(prior.Bodies.Values.ToSeq().Map(static body => body.Release))
           from disposed in IO.lift(_view.Dispose)
           select unit;

    // --- [ARRANGEMENT]

    private bool Misfits => _state.Value switch { var held => held.Laid.Exists(laid => laid.Beside != Fits(held)) };

    private bool Fits(Contents held) => _view.Width >= held.Needed.Value;

    private IO<Unit> Fitted
        => from prior in _state.ValueIO
           from laid in prior.Laid.Traverse(held => IO.lift(() => Fits(prior)).Bind(beside => Arranged(prior.Laid, held.Rows, beside))).As()
           from stored in atomicIO(() => _state.Value = _state.Value with { Laid = laid })
           select unit;

    private IO<Arrangement> Arranged(Option<Arrangement> current, Seq<RowBody> rows, bool beside)
        => current.Filter(held => held.Rows == rows && held.Beside == beside).Match(
            Some: static held => IO.pure(held),
            None: () =>
                from cleared in current.Traverse(Cleared).As()
                from arrangement in IO.lift(() => Table(rows, beside, RhinoLayout.Spacing(RhinoLayout.SpacingType.Table)))
                from shown in IO.lift(() => { _view.Content = arrangement.Table; })
                select arrangement);

    private IO<Unit> Cleared(Arrangement held)
        => IO.lift(() => {
            _view.Content = null;
            held.Table.RemoveAll();
            held.Runs.Iter(static run => {
                run.RemoveAll();
                run.Dispose();
            });
            held.Table.Dispose();
        });

    private static Arrangement Table(Seq<RowBody> rows, bool beside, Size spacing) {
        Seq<Either<Seq<TableRow>, TableLayout>> segments = toSeq(rows.Segment(static (current, previous, _) => current.Shape.Spans || previous.Shape.Spans))
            .Map(static run => toSeq(run))
            .Map(run => beside && !run.Exists(static row => row.Shape.Spans) ? Right<Seq<TableRow>, TableLayout>(Paired(run, spacing)) : Left<Seq<TableRow>, TableLayout>(run.Bind(Stacked)))
            .Strict();
        Seq<TableRow> filler = rows.Exists(static row => row.Shape.Fills) ? [] : [new TableRow { ScaleHeight = true }];
        return new(
            rows,
            beside,
            new TableLayout(segments.Bind(static segment => segment.Match(Left: static stacked => stacked, Right: static paired => Seq(new TableRow(paired)))) + filler) { Padding = 0, Spacing = spacing },
            segments.Bind(static segment => segment.ToSeq()).Strict());
    }

    private static TableLayout Paired(Seq<RowBody> run, Size spacing)
        => new(run.Map(static row => row.Caption.Match(
            Some: caption => RhinoLayout.LabelRow(caption, row.Control, stretch: true),
            None: () => new TableRow(new TableCell(), new TableCell(row.Control, scaleWidth: true))))) { Padding = 0, Spacing = spacing };

    private static Seq<TableRow> Stacked(RowBody row)
        => row.Caption.Map(static caption => {
            caption.TextAlignment = TextAlignment.Left;
            return new TableRow(caption);
        }).ToSeq().Add(new TableRow(row.Control) { ScaleHeight = row.Shape.Fills });

    private static int Measured(Seq<RowBody> rows)
        => rows.Filter(static row => !row.Shape.Spans)
            .Fold((Caption: 0, Control: 0), static (widest, row) => (
                int.Max(widest.Caption, row.Caption.Map(Preferred).IfNone(0)),
                int.Max(widest.Control, Preferred(row.Control)))) switch {
                    var (caption, control) => caption + RhinoLayout.Spacing(RhinoLayout.SpacingType.Table).Width + control,
                };

    private static int Preferred(Control control) => (int)MathF.Ceiling(control.GetPreferredSize().Width);

    // --- [BODIES]

    public static IO<Control> Lined(Seq<TableCell> cells)
        => Containers.Frame(() => new TableLayout(new TableRow(cells)) { Padding = 0, Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Table) }).Map(static table => (Control)table);

    // --- [CONTENTS]

    private sealed record RowId(Type Kind, RowShape Shape, string Label, int Ordinal);

    private sealed record RowFace(string Text, bool Modified, Option<string> Help);

    private sealed record RowBody(RowShape Shape, Option<Label> Caption, Control Control, Func<Row, IO<Unit>> Restate, Atom<Option<RowFace>> Face);

    private sealed record Arrangement(Seq<RowBody> Rows, bool Beside, TableLayout Table, Seq<TableLayout> Runs);

    private sealed record Contents(Seq<Row> Rows, Seq<RowRule> Rules, HashMap<RowId, Owned<RowBody>> Bodies, Option<Arrangement> Laid, Lazy<int> Needed) {
        public static Contents Empty { get; } = new([], [], [], None, new Lazy<int>(0));
    }
}
