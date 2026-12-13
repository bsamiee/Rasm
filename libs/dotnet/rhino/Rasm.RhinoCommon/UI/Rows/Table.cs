using Eto.Drawing;
using Eto.Forms;
using Rhino.UI.Controls;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RowTable {

    // --- [STATE]

    private readonly Ref<Contents> _state = Ref(new Contents([], [], None));
    private readonly Ref<Option<Owned<Unit>>> _watched = Ref(Option<Owned<Unit>>.None);
    private readonly RowScope _scope;
    private readonly Func<RowTable, Unit, IO<Unit>> _post;
    private readonly Panel _view;

    private RowTable(RowScope scope, Panel view, Func<RowTable, Unit, IO<Unit>> post) => (_scope, _view, _post) = (scope, view, post);

    public Control View => _view;

    // --- [REALIZATION]

    public static IO<RowTable> Realize(ControlRows rows, RowScope scope)
        => from made in Made(scope)
           let shown = rows.Read(scope).Bind(made.Show)
           from post in Mailboxes.Idle<Unit, Unit>(_ => shown)
           from signals in rows.Signals(scope)
           from attached in Subscriptions.Merged(signals).Attach(raised => post(raised, raised))
           from heard in scope.Listen(_ => post(unit, unit))
           from first in shown
           select made;

    public static IO<RowTable> Made(RowScope scope)
        => from shows in Mailboxes.Idle<RowTable, Unit>(static marked => Products.Each(toSeq(marked.Keys).Map(static table => table._state.ValueIO.Bind(held => table.Show(held.Rows)))).Map(unit))
           from made in use(() => new RowTable(scope, new Panel(), shows), static table => table.Released)
           from sized in Subscriptions.On<EventArgs>(h => made._view.SizeChanged += h, h => made._view.SizeChanged -= h).Coalesced(static _ => unit, static _ => unit).Attach(_ => made.Fitted)
           select made;

    // --- [DISPLAY]

    public IO<Unit> Show(Seq<Row> rows)
        => (from shown in rows.TraverseM(row => _scope.Holds(row.Visible).Map(visible => Conversions.Present(visible, row))).As()
            from prior in _state.ValueIO
            from current in Identified(shown.Somes()).TraverseM(entry => Placed(prior.Bodies.Find(entry.Id), entry.Row).Map(body => (entry.Id, Body: body))).As()
            from laid in Arranged(prior.Laid, current.Map(static held => held.Body.Value), prior.Laid.Map(static held => held.Beside).IfNone(noneValue: true))
            from rules in Watching(rows)
            let next = new Contents(rows, toHashMap(current), Some(laid))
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
           from faced in IO.lift(() => {
               body.Value.Caption.Iter(label => (label.Text, label.Font, label.Enabled) = (LocalText.Of(row.Label).Local, row.Modified ? SystemFonts.Bold(SystemFonts.Label().Size) : SystemFonts.Label(), enabled));
               (body.Value.Control.Enabled, body.Value.Control.ToolTip) = (enabled, row.Help.Map(static help => LocalText.Of(help).Local).ValueUnsafe());
           })
           select body;

    private IO<RowBody> Realized(Row row)
        => from made in row.Realize(LocalText.Of(row.Label), _scope)
           from main in made.Cells.Pick.Match(Some: pick => Lined([new TableCell(made.Cells.Value, scaleWidth: true), new TableCell(pick)]), None: () => IO.pure(made.Cells.Value))
           from value in made.Cells.Lines.IsEmpty
               ? IO.pure(main)
               : from lines in made.Cells.Lines.TraverseM(static line => line.Caption.Match(
                     Some: text => Containers.Frame(() => RhinoLayout.LabelTableLayout(RhinoLayout.NewLabel(LocalText.Of(text).Local), line.Value, stretch: true, RhinoLayout.SpacingType.Table)).Map(static table => (Control)table),
                     None: () => IO.pure(line.Value))).As()
                 from stack in Containers.Frame(static () => new StackLayout {
                     Spacing = RhinoLayout.StackedSpacing(Orientation.Vertical, RhinoLayout.SpacingType.Table),
                     HorizontalContentAlignment = HorizontalAlignment.Stretch,
                 })
                 from filled in IO.lift(() => main.Cons(lines).Iter(line => stack.Items.Add(new StackLayoutItem(line, expand: row.Shape.Fills))))
                 select (Control)stack
           from menu in unless(made.Cells.Menu.IsEmpty, CommandRows.Menu(made.Cells.Menu, _scope).Bind(held => IO.lift(() => { value.ContextMenu = held; }))).As()
           from caption in row.Shape.Labeled ? use(static () => new Label()).Map(Some) : IO.pure(Option<Label>.None)
           select new RowBody(row.Shape, caption, value, made.Restate);

    private IO<Unit> Watching(Seq<Row> rows)
        => from cleared in Products.Clear(_watched)
           let changes = rows.Bind(static row => row.Visible.ToSeq() + row.Enabled.ToSeq()).Bind(rule => rule.Changes(_scope))
           from attached in unless(changes.IsEmpty, Products.Replace(_watched, Subscriptions.Merged(changes).Attach(raised => _post(this, raised)))).As()
           select unit;

    private IO<Unit> Released
        => from prior in _state.Exchange(static _ => new Contents([], [], None))
           from unwatched in Products.Clear(_watched)
           from cleared in prior.Laid.Traverse(Cleared).As()
           from released in Products.Each(prior.Bodies.Values.ToSeq().Map(static body => body.Release))
           from disposed in IO.lift(_view.Dispose)
           select unit;

    // --- [ARRANGEMENT]

    private IO<Unit> Fitted
        => from prior in _state.ValueIO
           from laid in prior.Laid.Traverse(held => IO.lift(() => _view.Width >= Needed(held.Rows)).Bind(beside => Arranged(prior.Laid, held.Rows, beside))).As()
           from stored in atomicIO(() => _state.Value = _state.Value with { Laid = laid })
           select unit;

    private IO<Arrangement> Arranged(Option<Arrangement> current, Seq<RowBody> rows, bool beside)
        => current.Filter(held => held.Rows == rows && held.Beside == beside).Match(
            Some: static held => IO.pure(held),
            None: () =>
                from cleared in current.Traverse(Cleared).As()
                from arrangement in IO.lift(() => Table(rows, beside))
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

    private static Arrangement Table(Seq<RowBody> rows, bool beside) {
        Size spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Table);
        Seq<(Seq<TableRow> Rows, Option<TableLayout> Run)> segments = toSeq(rows.Segment(static (current, previous, _) => current.Shape.Spans || previous.Shape.Spans)).Map(static run => toSeq(run)).Map(run => beside && !run.Exists(static row => row.Shape.Spans)
            ? Paired(run, spacing) switch { var paired => (Seq(new TableRow(paired)), Some(paired)) }
            : (run.Bind(Stacked), Option<TableLayout>.None)).Strict();
        Seq<TableRow> filler = rows.Exists(static row => row.Shape.Fills) ? [] : [new TableRow { ScaleHeight = true }];
        return new Arrangement(rows, beside, new TableLayout(segments.Bind(static segment => segment.Rows) + filler) { Padding = 0, Spacing = spacing }, segments.Choose(static segment => segment.Run));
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

    private static int Needed(Seq<RowBody> rows)
        => rows.Filter(static row => !row.Shape.Spans) switch {
            var inline => Widest(inline.Choose(static row => row.Caption.Map(static caption => (Control)caption))) + RhinoLayout.Spacing(RhinoLayout.SpacingType.Table).Width + Widest(inline.Map(static row => row.Control)),
        };

    private static int Widest(Seq<Control> controls) => controls.Fold(0, static (widest, control) => int.Max(widest, (int)MathF.Ceiling(control.GetPreferredSize().Width)));

    // --- [BODIES]

    public static IO<Control> Lined(Seq<TableCell> cells)
        => Containers.Frame(() => new TableLayout(new TableRow(cells)) { Padding = 0, Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Table) }).Map(static table => (Control)table);

    // --- [CONTENTS]

    private sealed record RowId(Type Kind, RowShape Shape, string Label, int Ordinal);

    private sealed record RowBody(RowShape Shape, Option<Label> Caption, Control Control, Func<Row, IO<Unit>> Restate);

    private sealed record Arrangement(Seq<RowBody> Rows, bool Beside, TableLayout Table, Seq<TableLayout> Runs);

    private sealed record Contents(Seq<Row> Rows, HashMap<RowId, Owned<RowBody>> Bodies, Option<Arrangement> Laid);
}
