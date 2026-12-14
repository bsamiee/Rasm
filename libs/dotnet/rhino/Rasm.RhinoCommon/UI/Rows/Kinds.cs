using Eto.Forms;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRow<TSelf> where TSelf : IRow<TSelf> {
    public RowShape Shape { get; }

    public static abstract IO<RowCells> Realize(IO<TSelf> latest, LocalizeStringPair label, RowScope scope);
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class RowShape {
    public static readonly RowShape Inline = new(labeled: true, spans: false, fills: false);
    public static readonly RowShape Unlabeled = new(labeled: false, spans: false, fills: false);
    public static readonly RowShape Block = new(labeled: true, spans: true, fills: false);
    public static readonly RowShape Filled = new(labeled: true, spans: true, fills: true);
    public static readonly RowShape Nested = new(labeled: false, spans: true, fills: false);

    public bool Labeled { get; }
    public bool Spans { get; }
    public bool Fills { get; }
}

public sealed record RowLine(Option<string> Caption, Control Value);

public sealed record RowCells(Control Value, IO<Unit> Show) {
    public Option<Control> Pick { get; init; }
    public Seq<RowLine> Lines { get; init; }
    public Option<CommandHost> Menu { get; init; }
}

internal sealed record RealizedRow(RowCells Cells, Func<Row, IO<Unit>> Restate);

public sealed record Row {
    private Row(string label, RowShape shape, object kind, Func<LocalizeStringPair, RowScope, IO<RealizedRow>> realize)
        => (Label, Shape, Kind, Realize) = (label, shape, kind, realize);

    public string Label { get; }
    public RowShape Shape { get; }
    public Option<string> Help { get; init; }
    public Option<RowRule> Visible { get; init; }
    public Option<RowRule> Enabled { get; init; }
    public bool Modified { get; init; }

    internal object Kind { get; }
    internal Func<LocalizeStringPair, RowScope, IO<RealizedRow>> Realize { get; }

    public static Row Of<TKind>(string label, TKind kind) where TKind : IRow<TKind>
        => new(label, kind.Shape, kind, (caption, scope) =>
            from latest in atomIO(kind)
            from cells in TKind.Realize(latest.ValueIO, caption, scope)
            from shown in cells.Show
            select new RealizedRow(cells, row =>
                from next in IO.lift(() => Conversions.Cast<TKind>(row.Kind, label))
                from held in writeIO(latest, next)
                from restated in cells.Show
                select unit));
}

public sealed record GroupRow(Seq<Row> Rows) : IRow<GroupRow> {
    public bool Expanded { get; init; } = true;

    public RowShape Shape { get; init; } = RowShape.Nested;

    static IO<RowCells> IRow<GroupRow>.Realize(IO<GroupRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           let stored = scope.Settings.Map(node => Preference.Setting(node, "Expanded", first.Expanded, hidden: true))
           from expanded in stored.Map(static held => held.Read).IfNone(IO.pure(first.Expanded))
           from table in RowTable.Made(latest.Map(static current => current.Rows), scope)
           from header in use(() => new Label { Text = label.Local, VerticalAlignment = VerticalAlignment.Center })
           from expander in use(
               () => new Expander { Header = header, Content = table.View, Expanded = expanded },
               static held => {
                   (held.Content, held.Header) = (null, null);
                   held.Dispose();
               })
           let filled = when(IO.lift(() => expander.Expanded), table.Show).As()
           from toggled in Subscriptions.On<EventArgs>(h => expander.ExpandedChanged += h, h => expander.ExpandedChanged -= h)
               .Within(_ => filled >> stored.Traverse(held => IO.lift(() => expander.Expanded).Bind(held.Write)).As().Map(unit))
           select new RowCells(expander, filled);
}

public sealed record CommandRow(Seq<Seq<Command<Invoke>>> Groups) : IRow<CommandRow> {
    public CommandRow(Command<Invoke> command) : this([[command]]) { }

    public RowShape Shape { get; init; } = RowShape.Unlabeled;

    static IO<RowCells> IRow<CommandRow>.Realize(IO<CommandRow> latest, LocalizeStringPair label, RowScope scope)
        => from host in CommandHost.Open(latest.Map(static current => current.Groups), scope)
           from buttons in host.Buttons(IconSlot.PanelButton)
           select new RowCells(buttons, host.Refresh);
}
