using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Traversals;
using Rhino.UI.Controls;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RowTable(IO<Seq<Row>> source, RowScope scope, Func<RowTable, Unit, IO<Unit>> post, Panel view) {

    // --- [STATE]

    private readonly Atom<Contents> _state = Atom(new Contents([], [], [], Beside: true, new Lazy<float>(0f)));
    private readonly Ref<Option<Owned<Unit>>> _watched = Ref(Option<Owned<Unit>>.None);
    private readonly Ref<Option<Owned<Control>>> _laid = Ref(Option<Owned<Control>>.None);

    public Panel View { get; } = view;

    // --- [REALIZATION]

    public static IO<RowTable> Realize(ControlRows rows, RowScope scope)
        => from made in Made(rows.Read(scope), scope)
           from signals in rows.Signals(scope)
           from attached in Subscriptions.Merged(signals).Attach(_ => made.Posted)
           from heard in scope.Listen(_ => made.Posted)
           from first in made.Show
           select made;

    public static IO<RowTable> Made(IO<Seq<Row>> source, RowScope scope)
        => from post in Mailboxes.Idle<RowTable, Unit>(static marked => Products.Each(toSeq(marked.Keys).Map(static table => table.Show)).Map(unit))
           from view in use(static () => new Panel())
           from made in use(() => new RowTable(source, scope, post, view), static table => table.Released)
           from sized in ViewOps.Admitted<EventArgs>(h => made.View.SizeChanged += h, h => made.View.SizeChanged -= h, _ => made.Misfits)
               .Coalesced(static _ => unit, static _ => unit)
               .Attach(_ => when(IO.lift(() => made.Misfits),
                   from held in made._state.ValueIO
                   from laid in made.Laid(held.Rows, !held.Beside)
                   from turned in made._state.SwapIO(static current => current with { Beside = !current.Beside })
                   select unit).As())
           select made;

    private IO<Unit> Posted => post(this, unit);

    private bool Misfits => _state.Value.Misfits(View.Width);

    private IO<Unit> Released
        => from detached in IO.lift(() => { View.Content = null; })
           from cleared in Products.Clear(_laid) >> Products.Clear(_watched)
           from prior in _state.ValueIO
           from released in Products.Each(prior.Bodies.Values.ToSeq().Map(static body => body.Release))
           select unit;

    // --- [DISPLAY]

    public IO<Unit> Show
        => (from rows in source
            from shown in rows.MapM(row => scope.Holds(row.Visible).Map(visible => Conversions.Present(visible, row)))
            from prior in _state.ValueIO
            from current in toSeq(shown.Somes().IndexBy(static row => (row.Kind.GetType(), row.Shape, row.Label)))
                .Map(static entry => (Id: (entry.item.Kind.GetType(), entry.item.Shape, entry.item.Label, entry.index), Row: entry.item))
                .MapM(entry => Placed(prior.Bodies.Find(entry.Id), entry.Row, entry.Id.index).Map(body => (entry.Id, Body: body)))
            let bodies = current.Map(static held => held.Body.Value).Strict()
            let rules = rows.Bind(static row => row.Visible.ToSeq() + row.Enabled.ToSeq()).Strict()
            from watched in unless(rules == prior.Rules, Products.Replace(_watched, Subscriptions.Merged(rules.Bind(rule => rule.Changes(scope))).Attach(_ => Posted))).As()
            from laid in unless(bodies == prior.Rows, Laid(bodies, prior.Beside)).As()
            from next in _state.SwapIO(held => held with { Rules = rules, Bodies = toHashMap(current), Rows = bodies, Needed = new Lazy<float>(() => Measured(bodies)) })
            select prior.Bodies.Filter((id, body) => next.Bodies.Find(id) != Some(body)).Values.ToSeq())
        .BracketFail().Bind(static retired => Products.Each(retired.Map(static body => body.Release))).Map(unit);

    private IO<Owned<RowBody>> Placed(Option<Owned<RowBody>> held, Row row, int index)
        => from body in held.Match(
            Some: existing => existing.Value.Restate(row).Scoped(existing.Scope).Map(_ => existing),
            None: () => Products.Owned(Realized(row, index)))
           from enabled in scope.Holds(row.Enabled)
           let text = LocalText.Of(row.Label).Local
           let font = row.Modified ? SystemFonts.Bold(SystemFonts.Label().Size) : SystemFonts.Label()
           from faced in IO.lift(() => {
               body.Value.Caption.Iter(label => label.Enabled = enabled);
               body.Value.Caption.Filter(label => !string.Equals(label.Text, text, StringComparison.Ordinal) || !label.Font.Equals(font)).Iter(label => (label.Text, label.Font) = (text, font));
               (body.Value.Control.Enabled, body.Value.Control.ToolTip) = (enabled, row.Help.Map(static help => LocalText.Of(help).Local).ValueUnsafe());
           })
           select body;

    private IO<RowBody> Realized(Row row, int index)
        => from made in row.Realize(LocalText.Of(row.Label), scope.Within(LocalText.Of(row.Label).English, index))
           from main in made.Cells.Pick.Match(Some: pick => Containers.Grid(new TableRow(new TableCell(made.Cells.Value, scaleWidth: true), pick)), None: () => IO.pure(made.Cells.Value))
           from lines in made.Cells.Lines.MapM(static line => line.Caption.Match(
               Some: text => Containers.Grid(RhinoLayout.LabelRow(RhinoLayout.NewLabel(LocalText.Of(text).Local), line.Value, stretch: true)),
               None: () => IO.pure(line.Value)))
           from value in lines.IsEmpty ? IO.pure(main) : Containers.Stacked(RhinoLayout.SpacingType.Table, main.Cons(lines).Map(line => new StackLayoutItem(line, row.Shape.Fills)))
           from menu in made.Cells.Menu.Traverse(host => host.Menu.Bind(held => IO.lift(() => { value.ContextMenu = held; }))).As()
           from caption in row.Shape.Labeled ? use(static () => new Label()).Map(Some) : IO.pure(Option<Label>.None)
           select new RowBody(row.Shape, caption, value, made.Restate);

    // --- [ARRANGEMENT]

    private IO<Unit> Laid(Seq<RowBody> rows, bool beside)
        => (from detached in IO.lift(() => { View.Content = null; })
            from cleared in Products.Clear(_laid)
            from table in Products.Replace(_laid,
                toSeq(rows.Segment(static (current, previous, _) => current.Shape.Spans || previous.Shape.Spans)).Map(static run => toSeq(run)).MapM(run => beside && !run.Exists(static row => row.Shape.Spans)
                    ? Containers.Grid(run.Map(Paired)).Map(static grid => Seq(new TableRow(grid)))
                    : IO.lift(() => run.Bind(Stacked).Strict())).Bind(parts => Containers.Grid(parts.Flatten() + (rows.Exists(static row => row.Shape.Fills) ? [] : Seq(new TableRow { ScaleHeight = true })))))
            from placed in IO.lift(() => { View.Content = table; })
            select unit).BracketFail();

    private static TableRow Paired(RowBody row)
        => row.Caption.Match(
            Some: caption => RhinoLayout.LabelRow(caption, row.Control, stretch: true),
            None: () => new TableRow(new TableCell(), new TableCell(row.Control, scaleWidth: true)));

    private static Seq<TableRow> Stacked(RowBody row)
        => row.Caption.Map(static caption => {
            caption.TextAlignment = TextAlignment.Left;
            return new TableRow(caption);
        }).ToSeq().Add(new TableRow(row.Control) { ScaleHeight = row.Shape.Fills });

    private static float Measured(Seq<RowBody> rows)
        => RhinoLayout.Spacing(RhinoLayout.SpacingType.Table).Width + Vector2.Dot(Vector2.One, rows.Filter(static row => !row.Shape.Spans).Fold(Vector2.Zero, static (widest, row) => Vector2.Max(widest, new Vector2(
            row.Caption.Map(static caption => MathF.Ceiling(caption.GetPreferredSize().Width)).IfNone(0f),
            MathF.Ceiling(row.Control.GetPreferredSize().Width)))));

    // --- [CONTENTS]

    private sealed record RowBody(RowShape Shape, Option<Label> Caption, Control Control, Func<Row, IO<Unit>> Restate);

    private sealed record Contents(
        Seq<RowRule> Rules, HashMap<(Type Kind, RowShape Shape, string Label, int Ordinal), Owned<RowBody>> Bodies, Seq<RowBody> Rows, bool Beside, Lazy<float> Needed) {
        public bool Misfits(int width) => Beside != (width >= Needed.Value);
    }
}
